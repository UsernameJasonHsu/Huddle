// team-live: while this session runs an agent team, writes who is in it, what each teammate is doing
// right now and the last messages between them to <home>/.claude/team-live/<session id>.json.
// The Huddle office plugin for Obsidian reads that file and seats the teammates in its meeting room.
//
// Local only. It changes nothing a teammate does: every hook passes the event on untouched, and a
// failure here is swallowed. Message text is redacted and clipped before it is written. The file is
// removed when the team is over; `beat` is the time of the last write, so a session that died stops
// showing as live.
import type { EngineInterface, Register } from 'claude-code'

const TICK_MS = 4000
// A file nothing changed in is written again this often, so its `beat` stays fresh.
const BEAT_MS = 15000
const MESSAGES_MAX = 8

export type Doing = { action: string; target: string; since: string }
export type Member = { name: string; role: string; status: 'working' | 'idle'; action: string; target: string; since: string }
export type Message = { at: string; from: string; to: string; text: string }
export type Live = { beat: string; session: string; cwd: string; topic: string; members: Member[]; messages: Message[] }
// What $.agent.list() says of one agent, as far as this module reads it.
export type Listed = { id: string; kind: string; status: string; type: string; name?: string; description: string; startTime: number }

// --- pure helpers (exported for the test) ------------------------------------------------------

export const clip = (s: string, n = 90): string => (s.length > n ? `${s.slice(0, n - 1)}…` : s)

// Strips what could be a secret before anything is written: URL query strings and key=value pairs
// whose key names a token, password or webhook.
export const redact = (s: string): string =>
  s
    .replace(/(https?:\/\/[^\s'"?]+)\?[^\s'"]*/g, '$1?…')
    .replace(/\b([\w-]*(token|secret|password|passwd|webhook|apikey|api_key)[\w-]*)(\s*[=:]\s*)("[^"]*"|'[^']*'|\S+)/gi, '$1$3***')
    .replace(/\bBearer\s+\S+/gi, 'Bearer ***')

// The last two parts of a path: enough to say which file, without the machine's folders.
const shortPath = (p: string): string => p.split('\\').join('/').split('/').filter(Boolean).slice(-2).join('/')

const TEST_RE = /\b(vitest|pytest|Invoke-Pester|jest|npm (run )?test|node --test|tsc|typecheck)\b/i

// What a tool call is, in the words the office view turns into a posture (閱讀, 搜尋, 寫程式, 測試中).
export function classify(tool: string, args: Record<string, unknown>): { action: string; target: string } {
  const str = (k: string) => (typeof args[k] === 'string' ? (args[k] as string) : '')
  switch (tool) {
    case 'Read':
      return { action: '閱讀', target: shortPath(str('file_path')) }
    case 'Grep':
    case 'Glob':
      return { action: '搜尋', target: clip(str('pattern'), 60) }
    case 'Edit':
    case 'Write':
    case 'NotebookEdit':
      return { action: '寫程式', target: shortPath(str('file_path') || str('notebook_path')) }
    case 'Bash':
    case 'PowerShell': {
      const cmd = redact(str('command').replace(/\s+/g, ' ').trim())
      return { action: TEST_RE.test(cmd) ? '測試中' : '執行', target: clip(cmd, 60) }
    }
    case 'SendMessage':
      return { action: '討論', target: `→ ${clip(str('to'), 30)}` }
    case 'TaskCreate':
    case 'TaskUpdate':
    case 'TaskList':
    case 'TaskGet':
      return { action: '任務清單', target: clip(str('subject') || str('taskId') || str('task_id'), 60) }
    default:
      return { action: tool, target: '' }
  }
}

const isOver = (status: string): boolean => status === 'completed' || status === 'failed' || status === 'killed'

// The teammates of the session that are still there, in the order they joined.
export const teammatesOf = (list: readonly Listed[]): Listed[] =>
  list.filter(a => a.kind === 'in_process_teammate' && !isOver(a.status)).sort((a, b) => a.startTime - b.startTime)

// One member line: the engine says whether it works or waits for a message; what it does is the last
// tool call this module saw (nothing while it waits).
export function memberOf(a: Listed, doing: Doing | undefined, nowIso: string): Member {
  const isIdle = a.status === 'idle'
  return {
    name: a.name || a.type,
    role: a.type,
    status: isIdle ? 'idle' : 'working',
    action: isIdle ? '' : doing?.action ?? '',
    target: isIdle ? '' : doing?.target ?? '',
    since: doing?.since ?? new Date(a.startTime || Date.parse(nowIso)).toISOString(),
  }
}

// The text of a SendMessage call: the message when it is plain text, else its summary.
export function messageText(args: Record<string, unknown>): string {
  const text = typeof args.message === 'string' && args.message.trim() ? args.message : typeof args.summary === 'string' ? args.summary : ''
  return clip(redact(text.replace(/\s+/g, ' ').trim()), 140)
}

// What the file says apart from its beat: the file is written again only when this changes.
export const shownOf = (live: Live): string => JSON.stringify({ ...live, beat: '' })

// --- state of this module (starts over at a reload; the roster comes back from $.agent.list()) ----

const doing = new Map<string, Doing>()   // agent id -> its last tool call
const names = new Map<string, string>()  // agent id -> its name in the team
let messages: Message[] = []
let topic = ''
let file = ''
let session = ''
let cwd = ''
let written = ''
let writtenAt = 0
let wasLive = false
let isTicking = false
let ready: Promise<void> | undefined
// For /team-live: why nothing is written, when nothing is.
let lastError = ''
let lastWrite = ''
let seen = 0

const now = (): string => new Date().toISOString()

async function tick($: EngineInterface): Promise<void> {
  if (isTicking || !file) return
  isTicking = true
  try {
    const mates = teammatesOf((await $.agent.list()) as unknown as Listed[])
    seen = mates.length
    for (const a of mates) names.set(a.id, a.name || a.type)
    if (!mates.length) {
      if (wasLive) {
        // The team is over: its file goes, and the next team starts with nothing of this one.
        wasLive = false
        written = ''
        messages = []
        topic = ''
        doing.clear()
        names.clear()
        if (await $.fs.exists(file)) await $.fs.remove(file)
      }
      return
    }
    const beat = now()
    const live: Live = { beat, session, cwd, topic, members: mates.map(a => memberOf(a, doing.get(a.id), beat)), messages }
    const shown = shownOf(live)
    if (shown === written && Date.now() - writtenAt < BEAT_MS) return
    await $.fs.write(file, `${JSON.stringify(live)}\n`)
    written = shown
    writtenAt = Date.now()
    lastWrite = beat
    wasLive = true
  } catch (err) {
    // A nicety: a failed read or write is tried again at the next tick; /team-live shows the reason.
    lastError = `${now()} ${err instanceof Error ? err.message : String(err)}`
  } finally {
    isTicking = false
  }
}

// Finds where the file goes and starts the timer, once. Every hook calls it, not session.start alone:
// a mod that was loaded into a session already running never hears that session's start.
const ensure = ($: EngineInterface): Promise<void> =>
  (ready ??= (async () => {
    try {
      const home = (await $.env.get('USERPROFILE')) || (await $.env.get('HOME')) || ''
      session = await $.session.id()
      cwd = await $.session.cwd()
      // With no home directory there is no place for the file and nothing is written.
      file = home && session ? `${home.split('\\').join('/')}/.claude/team-live/${session}.json` : ''
      if (!file) lastError = `${now()} no home directory or session id`
      else $.clock.every(TICK_MS, () => void tick($))
      await $.command.register({ name: 'team-live', description: 'Show what the team-live mod sees: teammates now, where it writes, and its last error' })
      void tick($)
    } catch (err) {
      lastError = `${now()} start: ${err instanceof Error ? err.message : String(err)}`
    }
  })())

export const register: Register = on => {
  on('session.start', async ($, e, next) => {
    await ensure($)

    return next(e)
  }).catch((_$, e, next) => next(e))

  on('command.run', { command: 'team-live' }, async $ => {
    await ensure($)
    await tick($)
    let all = 0
    let kinds = ''
    try {
      const list = (await $.agent.list()) as unknown as Listed[]
      all = list.length
      kinds = list.map(a => `${a.name || a.type}:${a.kind}:${a.status}`).join(', ')
    } catch (err) {
      kinds = `agent.list failed: ${err instanceof Error ? err.message : String(err)}`
    }

    return {
      text: [
        'team-live',
        `file: ${file || '(none)'}`,
        `teammates now: ${seen}${names.size ? ` (${[...names.values()].join(', ')})` : ''}`,
        `agents the engine lists: ${all}${kinds ? ` (${kinds})` : ''}`,
        `topic: ${topic || '(none)'}`,
        `last write: ${lastWrite || '(never)'}`,
        `messages kept: ${messages.length}`,
        `last error: ${lastError || '(none)'}`,
      ].join('\n'),
    }
  })

  // What the person asked the team to do, when they started it with /team.
  on('prompt.submit', async ($, e, next) => {
    try {
      await ensure($)
      const text = typeof (e as { text?: unknown }).text === 'string' ? (e as { text: string }).text : ''
      const asked = /^\/team\s+([\s\S]+)/.exec(text.trim())
      if (asked?.[1]) topic = clip(redact(asked[1].replace(/\s+/g, ' ').trim()), 80)
    } catch {
      // ignore
    }

    return next(e)
  }).catch((_$, e, next) => next(e))

  on('agent.spawn', async ($, e, next) => {
    const started = await next(e)
    try {
      await ensure($)
      if (e.isTeammate && 'agentId' in started && started.agentId) {
        if (e.name) names.set(started.agentId, e.name)
        doing.set(started.agentId, { action: '接到工作', target: clip(redact(e.description ?? ''), 60), since: now() })
        void tick($)
      }
    } catch {
      // Bookkeeping never stops the spawn.
    }

    return started
  }).catch((_$, e, next) => next(e))

  on('tool.call', async ($, e, next) => {
    try {
      await ensure($)
      const args = e as unknown as Record<string, unknown>
      const from = e.agentId ? names.get(e.agentId) : undefined
      if (e.agentId && from) doing.set(e.agentId, { ...classify(e.tool, args), since: now() })
      // A message of the team: a teammate's to anybody, or the lead's while it has teammates.
      if (e.tool === 'SendMessage' && (from || (!e.agentId && names.size))) {
        const text = messageText(args)
        if (text) messages = [...messages, { at: now(), from: from ?? 'lead', to: clip(String(args.to ?? ''), 40), text }].slice(-MESSAGES_MAX)
      }
      if (from || e.tool === 'SendMessage') void tick($)
    } catch {
      // ignore
    }

    return next(e)
  }).catch((_$, e, next) => next(e))

  on('turn.complete', async ($, e, next) => {
    const done = await next(e)
    // A teammate's turn ended: it waits for a message now, which the next tick reads from the engine.
    if (e.agentId && names.has(e.agentId)) void tick($)

    return done
  })
}
