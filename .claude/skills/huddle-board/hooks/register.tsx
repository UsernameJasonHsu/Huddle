import { atom, read, update } from 'claude-code'
import type { EngineInterface, Register } from 'claude-code'

import type { Background, Board, BoardEvent, Bubble, Role, Seat } from '../types'

const PANE = 'huddle-board'
const LOOP_ROLES = ['intake', 'builder', 'tester', 'security', 'reviewer'] as const
const ROLES: Role[] = [...LOOP_ROLES, 'office']
const NAME: Record<Role, string> = {
  intake: '📥 Intake  ',
  builder: '🔨 Builder ',
  tester: '🧪 Tester  ',
  security: '🛡 Security',
  reviewer: '🔍 Reviewer',
  office: '🗂 Office  ',
}
const FEED_MAX = 40
const POLL_MS = 4000
// How often the vault's overview is told what each agent is doing right now (live.json + vault-live.ps1).
const LIVE_MS = 15000

const emptySeat = (role: Role): Seat => ({
  role, item: null, status: 'idle', action: '', target: '', isDebugging: false, since: '', summary: '', background: null,
})
const initial: Board = {
  focus: null,
  state: null,
  title: null,
  seats: Object.fromEntries(ROLES.map(r => [r, emptySeat(r)])) as Record<Role, Seat>,
  works: {},
  feed: [],
  thread: [],
}
// Change the tag when Board's fields change: an earlier version's value outlives a reload.
const board = atom({ plugin: 'huddle-board', key: 'board' } as const, initial, { shape: 'board-3' })

// --- pure helpers (exported for the test) ------------------------------------------------------

const TEST_RE = /\b(vitest|pytest|Invoke-Pester|jest|npm (run )?test|tsc|typecheck|check-strings)\b/i
// A command that only waits for background work to finish: a sleep, or an until / while loop, with
// or without `timeout N` and `bash -c` in front. Shown as waiting, and its exit code says nothing
// about the code (a timeout is not a failure to debug).
const WAIT_RE = /^(timeout\s+\d+\w?\s+)?((ba)?sh\s+-c\s+['"]?\s*)?(sleep\s+[\d.]+|until\s|while\s)/
export const WAIT = '等待'

// Strips what could be a secret before anything is shown or logged: URL query strings and
// key=value pairs whose key names a token, password or webhook.
export const redact = (s: string): string =>
  s
    .replace(/(https?:\/\/[^\s'"?]+)\?[^\s'"]*/g, '$1?…')
    .replace(/\b([\w-]*(token|secret|password|passwd|webhook|apikey|api_key)[\w-]*)(\s*[=:]\s*)("[^"]*"|'[^']*'|\S+)/gi, '$1$3***')
    .replace(/\bBearer\s+\S+/gi, 'Bearer ***')

const shortPath = (p: string): string =>
  p.split('\\').join('/').replace(/^.*\/(worktrees\/[^/]+|Supervisor-Agent|SupportDesk)\//, '')

const clip = (s: string, n = 90): string => (s.length > n ? `${s.slice(0, n - 1)}…` : s)

export type Classified = { action: string; target: string; isTest: boolean }

export function classify(tool: string, args: Record<string, unknown>): Classified {
  const str = (k: string) => (typeof args[k] === 'string' ? (args[k] as string) : '')
  switch (tool) {
    case 'Read':
      return { action: '閱讀', target: shortPath(str('file_path')), isTest: false }
    case 'Grep':
    case 'Glob':
      return { action: '搜尋', target: str('pattern'), isTest: false }
    case 'Edit':
    case 'Write':
    case 'NotebookEdit':
      return { action: '寫程式', target: shortPath(str('file_path') || str('notebook_path')), isTest: false }
    case 'Bash':
    case 'PowerShell': {
      const cmd = redact(str('command').replace(/\s+/g, ' ').trim())
      if (WAIT_RE.test(cmd)) return { action: WAIT, target: '背景工作的結果', isTest: false }
      // Huddle's own test runner (SPEC §3.12): named by what it runs, not by its command line.
      if (/scripts[\\/]run-tests\.ps1/.test(cmd)) {
        return { action: '測試中', target: /-Baseline\b/.test(cmd) ? '基準測試' : /-Tier\s+['"]?fast/.test(cmd) ? '快速驗證' : '全量測試', isTest: true }
      }
      if (TEST_RE.test(cmd)) return { action: '測試中', target: clip(cmd), isTest: true }
      if (/\bgit\s+(-C\s+\S+\s+)?commit\b/.test(cmd)) return { action: 'commit', target: clip(cmd), isTest: false }
      if (/\bgit\s+(-C\s+\S+\s+)?(diff|log|show|status)\b/.test(cmd)) return { action: '看 diff', target: clip(cmd), isTest: false }
      return { action: '執行', target: clip(cmd), isTest: false }
    }
    case 'Agent':
      return { action: '派工', target: `${str('subagent_type')}: ${str('description')}`, isTest: false }
    default:
      return { action: tool, target: '', isTest: false }
  }
}

// A Huddle script the Office Manager runs, and the work item it names (-Id <id> or -Ref "<project>#<iid>").
export function officeCall(command: string): { script: string; item: string | null } | null {
  const m = /scripts[\\/]([\w-]+)\.ps1/.exec(command)
  if (!m) return null
  const id = /-Id\s+"?([\w.-]+)"?/.exec(command)?.[1]
  if (id) return { script: m[1] ?? '', item: id }
  const ref = /-Ref\s+"?([\w./-]+)#(\d+)"?/.exec(command)
  const item = ref ? `${(ref[1] ?? '').toLowerCase().replace(/[/.]/g, '-')}-${ref[2]}` : null

  return { script: m[1] ?? '', item }
}

export function parseThread(text: string, last = 6): Bubble[] {
  const out: Bubble[] = []
  const re = /^### \[([^\]]+)\] (\S+) → (\S+) · (\S+)\r?\n([\s\S]*?)(?=\r?\n### \[|\s*$)/gm
  for (let m = re.exec(text); m; m = re.exec(text)) {
    const body = (m[5] ?? '').split(/\r?\n/).filter(l => l.trim() && !l.startsWith('refs:'))
    out.push({ at: m[1] ?? '', from: m[2] ?? '', to: m[3] ?? '', kind: m[4] ?? '', text: clip(body[0] ?? '', 120) })
  }

  return out.slice(-last)
}

// The `summary:` line of an agent's YAML block, whether its outcome is blocked, and whether the turn
// is a hand-back at all: a Huddle agent's final reply always carries an `outcome:` line. A turn that
// ends without one is the agent stopping for its own background work (it goes on later).
export function finalOf(answer: string): { summary: string; isBlocked: boolean; isFinal: boolean } {
  const summary = /^summary:\s*"?(.*?)"?\s*$/m.exec(answer)?.[1] ?? ''

  return {
    summary: clip(summary, 120),
    isBlocked: /^outcome:\s*blocked\b/m.test(answer),
    isFinal: /^outcome:\s*\S/m.test(answer),
  }
}

// --- fingerprints for the watchdog (SPEC §3.16) --------------------------------------------------
// The watchdog compares calls and errors by these hashes; no input, output or error text is logged.

// The keys tool.call's input carries beside the tool's own arguments.
const ENVELOPE = new Set(['tool', 'tool_use_id', 'consent', 'agentId', 'requestMeta'])

// JSON with object keys sorted at every level, so the same input always gives the same text.
export function canonical(value: unknown): string {
  if (Array.isArray(value)) return `[${value.map(canonical).join(',')}]`
  if (value && typeof value === 'object') {
    const obj = value as Record<string, unknown>
    const keys = Object.keys(obj).filter(k => obj[k] !== undefined).sort()

    return `{${keys.map(k => `${JSON.stringify(k)}:${canonical(obj[k])}`).join(',')}}`
  }

  return JSON.stringify(value) ?? 'null'
}

export async function sha256(text: string): Promise<string> {
  const bytes = new Uint8Array(await crypto.subtle.digest('SHA-256', new TextEncoder().encode(text)))

  return Array.from(bytes, b => b.toString(16).padStart(2, '0')).join('')
}

// Version of normalizeError's rules: errors are compared only within one version.
export const ERROR_RULES = 1

// What changes from one run of the same error to the next is replaced by a placeholder: times,
// ids, hashes, temp paths and durations. Line numbers, test names and messages stay.
export function normalizeError(text: string): string {
  return text
    .slice(0, 4000)
    .replace(/\d{4}-\d{2}-\d{2}[T ]\d{2}:\d{2}:\d{2}(\.\d+)?(Z|[+-]\d{2}:?\d{2})?/g, '<ts>')
    .replace(/\b\d{1,2}:\d{2}:\d{2}(\.\d+)?\b/g, '<time>')
    .replace(/\b[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\b/gi, '<uuid>')
    .replace(/\b[0-9a-f]{8,}\b/gi, '<hex>')
    .replace(/[A-Za-z]:[\\/][^\s'"]*[\\/](Temp|tmp)[\\/][^\s'"]*/gi, '<tmp>')
    .replace(/\/tmp\/[^\s'"]*/g, '<tmp>')
    .replace(/\b\d+(\.\d+)?\s?(ms|s|sec|seconds)\b/g, '<dur>')
    .replace(/\s+/g, ' ')
    .trim()
}

// The kind of error, so the watchdog can tell a retry worth waiting for from one that will not help.
export function errorClass(text: string, denied: boolean): string {
  if (denied) return 'denied'
  const t = text.toLowerCase()
  if (/\b429\b|rate.?limit|too many requests|retry-after/.test(t)) return 'rate_limit'
  if (/\b401\b|unauthori[sz]ed|authentication|invalid (api )?key|token (expired|invalid)/.test(t)) return 'auth'
  if (/\b403\b|permission denied|access is denied|forbidden|not permitted/.test(t)) return 'permission'
  if (/timed? ?out|timeout/.test(t)) return 'timeout'
  if (/econnreset|econnrefused|enotfound|network|connection (reset|refused)|getaddrinfo/.test(t)) return 'network'
  if (/out of memory|memoryerror|\boom\b|killed/.test(t)) return 'oom'
  if (/syntaxerror|parsererror|unexpected token|parse error/.test(t)) return 'syntax'
  if (/assert|expected .* (to|but)|\bfailed\b.*\btest|tests? failed/.test(t)) return 'assertion'
  if (/no such file|not found|cannot find|does not exist|enoent/.test(t)) return 'not_found'

  return 'unknown'
}

export type Fingerprints = { callId?: string; fpv: number; inHash: string; outHash?: string; errHash?: string; errClass?: string }

export async function fingerprints(
  tool: string,
  args: Record<string, unknown>,
  ran: { deny?: string; isError?: boolean; text?: string },
): Promise<Fingerprints> {
  const input = Object.fromEntries(Object.entries(args).filter(([k]) => !ENVELOPE.has(k)))
  const fp: Fingerprints = { fpv: ERROR_RULES, inHash: await sha256(canonical({ tool, input })) }
  const callId = typeof args.tool_use_id === 'string' ? args.tool_use_id : undefined
  if (callId) fp.callId = callId
  const denied = ran.deny !== undefined
  if (denied || ran.isError) {
    const text = denied ? (ran.deny ?? '') : (ran.text ?? '')
    fp.errHash = await sha256(`${tool}\n${normalizeError(text)}`)
    fp.errClass = errorClass(text, denied)
  } else {
    fp.outHash = await sha256(ran.text ?? '')
  }

  return fp
}

// --- engine side ---------------------------------------------------------------------------------

let isOffice = false
const agents = new Map<string, { role: Role; item: string | null }>()
let chain: Promise<void> = Promise.resolve()

const now = () => new Date().toISOString()

// Appends one event to office/work/<id>/events.jsonl. Writes are queued so parallel tool calls do
// not lose lines; a log too large to read (4 MiB) is left alone rather than overwritten.
function log($: EngineInterface, ev: BoardEvent): void {
  if (!ev.item) return
  const dir = `office/work/${ev.item}`
  const path = `${dir}/events.jsonl`
  chain = chain
    .then(async () => {
      if (!(await $.fs.exists(dir))) return
      let old = ''
      if (await $.fs.exists(path)) old = await $.fs.read(path)
      await $.fs.write(path, `${old}${JSON.stringify(ev)}\n`)
    })
    .catch(() => undefined)
}

async function whoIs($: EngineInterface, agentId: string) {
  const known = agents.get(agentId)
  if (known) return known
  // After a reload the map is empty, but what the agent was doing is still in the session's state.
  const work = (await read($, board)).works[agentId]
  if (work) {
    const kept = { role: work.role, item: work.item }
    agents.set(agentId, kept)

    return kept
  }
  // Not there either (the state's shape changed with the reload): the engine still knows each agent's
  // type, and the seat may still know the item it works on. Without the item nothing of this agent
  // would be logged or shown for the rest of its run.
  const found = (await $.agent.list()).find(a => a.id === agentId)
  const role = LOOP_ROLES.find(r => r === found?.type)
  if (!role) return undefined
  const seat = (await read($, board)).seats[role]
  const who: { role: Role; item: string | null } = { role, item: seat.status === 'idle' ? null : seat.item }
  agents.set(agentId, who)

  return who
}

// The work item a tool call names: a path under office/work/<id>/ or the item's worktree. Used when
// an agent's item is not known (the mod was reloaded and the seat was emptied with it).
export function itemFrom(args: Record<string, unknown>): string | null {
  const text = ['file_path', 'path', 'command', 'notebook_path'].map(k => (typeof args[k] === 'string' ? args[k] : '')).join('\n')

  return /(?:office[\\/]+work|worktrees)[\\/]+([a-z0-9][\w.-]*-\d+)(?=[\\/"'\s]|$)/i.exec(text)?.[1] ?? null
}

// A task id a wait names: the engine keeps a background command's output in tasks/<id>.output.
const TASK_RE = /tasks[\\/]+(\w+)\.output/

const setSeat = ($: EngineInterface, role: Role, patch: Partial<Seat>, item?: string | null) =>
  update($, board, b => ({
    ...b,
    focus: item ?? b.focus,
    seats: { ...b.seats, [role]: { ...b.seats[role], ...patch } },
  }))

// Records what one loop agent does, in `works` and on its role's seat. The seat follows whichever
// agent of the role acted last; with isOwnSeatOnly it is left alone once it shows another item, so
// an agent that hands back or pauses never wipes out what a second agent of its role is doing.
const setWork = ($: EngineInterface, agentId: string, who: { role: Role; item: string | null }, patch: Partial<Seat>, isOwnSeatOnly = false) =>
  update($, board, b => {
    const seat = b.seats[who.role]
    const work: Seat = { ...(b.works[agentId] ?? emptySeat(who.role)), ...patch, role: who.role, item: who.item }
    const isSeatMine = !isOwnSeatOnly || seat.item === who.item

    return {
      ...b,
      focus: isOwnSeatOnly ? b.focus : who.item ?? b.focus,
      works: { ...b.works, [agentId]: work },
      seats: isSeatMine ? { ...b.seats, [who.role]: { ...seat, ...patch, ...(who.item ? { item: who.item } : {}) } } : b.seats,
    }
  })

const isOver = (s: Seat) => s.status === 'done' || s.status === 'blocked'

const pushFeed = ($: EngineInterface, ev: BoardEvent) =>
  update($, board, b => ({ ...b, feed: [...b.feed, ev].slice(-FEED_MAX) }))

// Reads the focused item's state and the last thread entries; writes only when they changed.
async function poll($: EngineInterface): Promise<void> {
  try {
    let b = await read($, board)
    if (!b.focus) {
      const latest = await latestItem($)
      if (!latest) return
      await update($, board, x => ({ ...x, focus: latest }))
      b = await read($, board)
    }
    const dir = `office/work/${b.focus}`
    const status = JSON.parse(await $.fs.read(`${dir}/status.json`)) as { state?: string; title?: string }
    const thread = (await $.fs.exists(`${dir}/thread.md`)) ? parseThread(await $.fs.read(`${dir}/thread.md`)) : []
    const state = status.state ?? null
    const title = status.title ?? null
    if (state !== b.state || title !== b.title || JSON.stringify(thread) !== JSON.stringify(b.thread)) {
      await update($, board, x => ({ ...x, state, title, thread }))
    }
  } catch {
    // A missing or half-written file: the next poll tries again.
  }
}

// The work item whose status.json changed last.
async function latestItem($: EngineInterface): Promise<string | null> {
  let best: { id: string; t: number } | null = null
  for (const d of await $.fs.list('office/work')) {
    if (d.kind !== 'dir') continue
    const s = await $.fs.stat(`office/work/${d.name}/status.json`).catch(() => undefined)
    if (s && (!best || s.mtimeMs > best.t)) best = { id: d.name, t: s.mtimeMs }
  }

  return best?.id ?? null
}

// --- live line in the Obsidian vault (SPEC §3.15) ----------------------------------------------

let wasLive = false
let isDrawing = false
let drawn = ''

// What a seat shows while its agent only waits for a command it left in the background: that command
// and the time it started, not the wait itself (a polling loop is a new tool call every few seconds,
// so its own start time never grows).
export function shownSeat(s: Seat): Seat {
  const isWaiting = s.status === 'waiting' || (s.status === 'working' && s.action === WAIT)
  if (!s.background || !isWaiting) return s

  return { ...s, action: WAIT, target: s.background.target, since: s.background.since }
}

// Writes what each loop agent is doing to office/work/<id>/live.json and has scripts/vault-live.ps1
// redraw the office overview from it. Runs on a timer; does nothing while no agent works, except once
// right after the last one stopped, so its line goes away. It reads `works`, one entry per agent: an
// agent that handed back is written once more (as done) and then forgotten. `beat` is the time of this write: the
// script shows a line only while it is fresh, so a session that ended stops showing as live. The
// script runs only when what a card would say changed (who, doing what, on what, for how many minutes).
export async function liveTick($: EngineInterface): Promise<void> {
  try {
    const b = await read($, board)
    const byItem = new Map<string, Seat>()
    const over = Object.entries(b.works).filter(([, w]) => isOver(w)).map(([id]) => id)
    const forget = () => (over.length ? update($, board, x => ({
      ...x, works: Object.fromEntries(Object.entries(x.works).filter(([id, w]) => !(over.includes(id) && isOver(w)))),
    })) : undefined)
    for (const work of Object.values(b.works)) {
      const s = shownSeat(work)
      if (!s.item) continue
      const old = byItem.get(s.item)
      const isActive = s.status === 'working' || s.status === 'waiting'
      const oldActive = old ? old.status === 'working' || old.status === 'waiting' : false
      // One line per item: whoever works on it now, else whoever touched it last.
      if (!old || (isActive && !oldActive) || (isActive === oldActive && s.since > old.since)) byItem.set(s.item, s)
    }
    const isLive = [...byItem.values()].some(s => s.status === 'working' || s.status === 'waiting')
    if (!isLive && !wasLive) {
      await forget()

      return
    }
    const beat = now()
    const at = Date.parse(beat)
    const shown = [...byItem].map(([item, s]) =>
      [item, s.role, s.status, s.action, s.target, s.isDebugging, Math.floor((at - Date.parse(s.since)) / 60000)].join('|')).join('\n')
    for (const [item, s] of byItem) {
      const dir = `office/work/${item}`
      if (!(await $.fs.exists(dir))) continue
      await $.fs.write(`${dir}/live.json`, `${JSON.stringify({
        role: s.role, status: s.status, action: s.action, target: clip(redact(s.target), 120), isDebugging: s.isDebugging, since: s.since, beat,
        background: s.background ? { action: s.background.action, target: clip(redact(s.background.target), 120), since: s.background.since } : null,
      })}\n`)
    }
    wasLive = isLive
    await forget()
    if (isDrawing || shown === drawn) return
    isDrawing = true
    try {
      await $.process.run(['pwsh', '-NoProfile', '-File', 'scripts/vault-live.ps1'], { timeoutMs: 25000 })
      drawn = shown
    } finally {
      isDrawing = false
    }
  } catch {
    // The vault's live line is a nicety: a failed write or run is tried again on the next tick.
  }
}

// What a finished tool call means for the command a seat has in the background.
// - The engine answered with a background task id (the command ran past the time it may hold the turn,
//   or the agent asked for it): that command is now what the seat waits for. A wait that is itself
//   moved to the background is still only a wait, and changes nothing.
// - A wait that names the task and came back by itself, without an error: the task is over.
// Returns the seat patch: {} when nothing changes.
export function backgroundAfter(
  current: Background | null, c: Classified, command: string, ran: { result?: unknown }, ok: boolean, startedMs: number,
): { background?: Background | null } {
  const res = ran.result && typeof ran.result === 'object' ? (ran.result as Record<string, unknown>) : {}
  const id = typeof res.backgroundTaskId === 'string' ? res.backgroundTaskId : ''
  if (c.action === WAIT) {
    if (current) return !id && ok && command.includes(current.id) ? { background: null } : {}
    // A wait on a task nobody saw start (the mod was reloaded meanwhile): something runs, shown as
    // such from now on rather than not at all. A wait that came back by itself has nothing left to show.
    const task = TASK_RE.exec(command)?.[1]

    return task && (id || !ok) ? { background: { id: task, action: '執行', target: '背景工作', since: new Date(startedMs).toISOString() } } : {}
  }
  if (!id) return {}

  return { background: { id, action: c.action, target: c.target, since: new Date(startedMs).toISOString() } }
}

export const register: Register = on => {
  on('session.start', async ($, e, next) => {
    isOffice = await $.fs.exists('office/work').catch(() => false)
    if (isOffice) {
      await $.command.register({
        name: 'huddle-board',
        description: 'Show the Huddle office board: what each agent is doing, and who talks to whom',
      })
      $.clock.after(1, () => void poll($))
      $.clock.every(POLL_MS, () => void poll($))
      $.clock.every(LIVE_MS, () => void liveTick($))
      // Opened unasked, the pane seats only once the terminal is wide enough; until then it waits.
      void $.ui.open({ id: PANE, title: 'Huddle office' })
    }

    return next(e)
  })

  on('command.run', { command: 'huddle-board' }, async ($, e) => {
    const id = e.args.trim()
    if (id) await update($, board, b => ({ ...b, focus: id, state: null, title: null, thread: [] }))
    await $.ui.open({ id: PANE, title: 'Huddle office' })
    void poll($)

    return { text: id ? `Huddle board opened on ${id}.` : 'Huddle board opened.' }
  })

  on('agent.spawn', async ($, e, next) => {
    const started = await next(e)
    const role = LOOP_ROLES.find(r => r === e.subagentType)
    if (!isOffice || !role || !('agentId' in started) || !started.agentId) return started
    try {
      const item = /"id"\s*:\s*"([\w.-]+)"/.exec(e.prompt)?.[1] ?? null
      agents.set(started.agentId, { role, item })
      const ts = now()
      await setWork($, started.agentId, { role, item }, {
        status: 'working', action: '接到工作', target: clip(e.description ?? ''), isDebugging: false, since: ts, summary: '', background: null,
      })
      const ev: BoardEvent = { ts, item, role, agentId: started.agentId, kind: 'spawn', summary: e.description }
      await pushFeed($, ev)
      log($, ev)
      void poll($)
    } catch {
      // Bookkeeping never stops the spawn.
    }

    return started
  })

  on('turn.complete', async ($, e, next) => {
    const who = e.agentId && isOffice ? await whoIs($, e.agentId).catch(() => undefined) : undefined
    if (who && e.agentId && 'answer' in e) {
      try {
        const { summary, isBlocked, isFinal } = finalOf(e.answer)
        const ts = now()
        let ev: BoardEvent
        if (isFinal) {
          await setWork($, e.agentId, who, { status: isBlocked ? 'blocked' : 'done', action: '', target: '', isDebugging: false, since: ts, summary, background: null }, true)
          ev = { ts, item: who.item, role: who.role, agentId: e.agentId, kind: 'done', ok: !isBlocked, ms: e.durationMs, summary }
        } else {
          // Not handed back: the next tool call sets the seat working again.
          await setWork($, e.agentId, who, { status: 'waiting', action: '等背景工作', target: '', since: ts }, true)
          ev = { ts, item: who.item, role: who.role, agentId: e.agentId, kind: 'pause', ms: e.durationMs }
        }
        await pushFeed($, ev)
        log($, ev)
      } catch {
        // ignore
      }
    }

    return next(e)
  })

  on('tool.call', async ($, e, next) => {
    if (!isOffice) return next(e)
    const args = e as unknown as Record<string, unknown>
    let who: { role: Role; item: string | null } | undefined
    let c: Classified | undefined
    try {
      if (e.agentId) {
        who = await whoIs($, e.agentId)
        if (who && !who.item) who.item = itemFrom(args)
        if (who) c = classify(e.tool, args)
      } else if (e.tool === 'Bash' || e.tool === 'PowerShell') {
        const oc = officeCall(String(args.command ?? ''))
        if (oc) {
          who = { role: 'office', item: oc.item }
          c = { action: 'Huddle 腳本', target: oc.script, isTest: false }
        }
      }
      if (who && c) {
        const patch = { status: 'working' as const, action: c.action, target: c.target, since: now() }
        if (e.agentId) await setWork($, e.agentId, who, patch)
        else await setSeat($, who.role, { ...patch, ...(who.item ? { item: who.item } : {}) }, who.item)
      }
    } catch {
      who = undefined
    }

    const t0 = Date.now()
    const ran = await next(e)
    if (!who || !c) return ran

    try {
      const ok = ran.deny === undefined && !ran.isError
      const b = await read($, board)
      const seat = (e.agentId ? b.works[e.agentId] : undefined) ?? b.seats[who.role]
      const isRun = e.tool === 'Bash' || e.tool === 'PowerShell'
      // A failed command starts debugging; a passing test run ends it.
      const isDebugging = c.action === WAIT ? seat.isDebugging : isRun && !ok ? true : c.isTest && ok ? false : seat.isDebugging
      const after = { isDebugging, ...backgroundAfter(seat.background, c, String(args.command ?? ''), ran, ok, t0) }
      if (who.role === 'office') await setSeat($, 'office', { status: 'idle' })
      else if (e.agentId) await setWork($, e.agentId, who, after, true)
      else await setSeat($, who.role, after)
      const ms = Date.now() - t0
      const fp = await fingerprints(e.tool, args, ran as { deny?: string; isError?: boolean; text?: string }).catch(() => undefined)
      const ev: BoardEvent = {
        ts: now(), item: who.item, role: who.role, agentId: e.agentId, kind: 'tool',
        tool: e.tool, action: c.action, target: c.target, ok, ms, ...fp,
      }
      await pushFeed($, ev)
      log($, ev)
      if (who.role === 'office') void poll($)
    } catch {
      // ignore
    }

    return ran
  })

  on('ui.render', { component: 'Pane', requestId: PANE }, async ($, e) => {
    const { Box, Text } = $.ui.resolve(e)
    const b = await read($, board)
    const local = (iso: string) => {
      if (!iso) return ''
      const d = new Date(iso)

      return Number.isNaN(d.getTime()) ? iso : d.toTimeString().slice(0, 8)
    }

    const seatLine = (s: Seat) => {
      if (s.status === 'working') {
        const label = s.isDebugging ? `🐞 除錯中 · ${s.action}` : `● ${s.action}`

        return (
          <Text wrap="truncate-end">
            {NAME[s.role]} <Text color={s.isDebugging ? 'red' : 'green'}>{label}</Text>
            <Text dimColor> {s.target}</Text>
          </Text>
        )
      }
      if (s.status === 'waiting') {
        return (
          <Text wrap="truncate-end">
            {NAME[s.role]} <Text color="yellow">⏸ {s.action}</Text>
            <Text dimColor> {local(s.since)} 起</Text>
          </Text>
        )
      }
      if (s.status === 'done' || s.status === 'blocked') {
        return (
          <Text wrap="truncate-end">
            {NAME[s.role]}{' '}
            <Text color={s.status === 'blocked' ? 'yellow' : 'cyan'}>{s.status === 'blocked' ? '⛔ blocked' : '✔ 完成'}</Text>
            <Text dimColor> {local(s.since)} {s.summary}</Text>
          </Text>
        )
      }

      return (
        <Text wrap="truncate-end" dimColor>
          {NAME[s.role]} · 閒置
        </Text>
      )
    }

    const room = Math.max(3, (e.viewport?.rows ?? 30) - 22)

    return (
      <Box flexDirection="column">
        <Text bold>
          {b.focus ?? '(no work item yet)'}
          {b.state ? <Text color="magenta"> · {b.state}</Text> : null}
        </Text>
        {b.title ? <Text wrap="truncate-end" dimColor>{b.title}</Text> : null}

        <Box flexDirection="column" marginTop={1}>
          {ROLES.map(r => seatLine(shownSeat(b.seats[r])))}
        </Box>

        <Box flexDirection="column" marginTop={1}>
          <Text bold>💬 對話</Text>
          {b.thread.length === 0 && <Text dimColor>  (no thread yet)</Text>}
          {b.thread.map(t => (
            <Text wrap="truncate-end">
              <Text dimColor>{t.at.slice(11)} </Text>
              <Text color="cyan">{t.from}</Text> → <Text color="cyan">{t.to}</Text>
              <Text dimColor> · {t.kind}</Text> {t.text}
            </Text>
          ))}
        </Box>

        <Box flexDirection="column" marginTop={1}>
          <Text bold>📜 動作</Text>
          {b.feed.length === 0 && <Text dimColor>  (nothing yet: start /huddle-build or /huddle-take)</Text>}
          {b.feed.slice(-room).map(ev => (
            <Text wrap="truncate-end">
              <Text dimColor>{local(ev.ts)} </Text>
              {ev.role.padEnd(8)}{' '}
              {ev.kind === 'spawn' ? '▶ 開工 ' : ev.kind === 'pause' ? '⏸ 等背景工作 ' : ev.kind === 'done' ? (ev.ok ? '✔ 交回 ' : '⛔ 卡住 ') : `${ev.action} `}
              <Text dimColor>{ev.kind === 'tool' ? ev.target : ev.summary ?? ''}</Text>
              {ev.kind === 'tool' && ev.ok === false ? <Text color="red"> ✗</Text> : null}
            </Text>
          ))}
        </Box>
      </Box>
    )
  })
}
