// Huddle office: an Obsidian view that shows the Huddle agents at work (SPEC §3.15).
//
// No dependencies and no build step: Obsidian loads this file as it is. It only reads: the Huddle
// office folder (office/work/<id>/status.json, live.json, thread.md, events.jsonl; office/boss-notes.json, office/assigned.json), the watchdog's summary.json and, for the meeting room, the
// notes of the vault's team/ folder and the files of ~/.claude/team-live (an agent team at work now,
// written by the team-live mod); it writes nothing there and nothing into the vault. The drawing
// (Scene) and the reading (readOffice, readTeam) know nothing of Obsidian, so `node --test` and
// dev/preview.html can run them without it.
//
// The flat and the tilted view are drawn here (Scene). The free-camera view is three-view.js, drawn
// with three.js (three.lib.js); both files are read only when that view is chosen.
'use strict'

let obsidian
try { obsidian = require('obsidian') } catch { obsidian = null }
const fs = require('fs')
const path = require('path')

const VIEW = 'huddle-office'
const POLL_MS = 2000
const LIVE_MAX_AGE_MS = 90000
// An item whose events stopped this recently is between two agents: the Office Manager has it.
const HANDOVER_MAX_AGE_MS = 180000
const STAGE = { w: 1280, h: 720 }
// The part of the frame the tilted floor and what stands on it take up (styles.css: .ho-3d).
const STAGE_3D = { top: 150, h: 570 }

// Rooms in the order work flows; colours are the ones the vault's canvases use (VaultBoard.psm1).
const ROOMS = [
  { key: 'intake', name: 'Intake', color: '#56b4e9', x: 14, y: 56, w: 196, h: 340, hasAgent: true },
  { key: 'builder', name: 'Builder', color: '#e69f00', x: 222, y: 56, w: 196, h: 340, hasAgent: true },
  { key: 'tester', name: 'Tester', color: '#2fbf71', x: 430, y: 56, w: 196, h: 340, hasAgent: true },
  { key: 'security', name: 'Security', color: '#e5484d', x: 638, y: 56, w: 196, h: 340, hasAgent: true },
  { key: 'reviewer', name: 'Reviewer', color: '#b07cf7', x: 846, y: 56, w: 196, h: 340, hasAgent: true },
  { key: 'ready', name: '待交付', color: '#d0d4da', x: 1054, y: 56, w: 212, h: 340, hasAgent: false },
  { key: 'parked', name: '暫停', color: '#8a8f98', x: 14, y: 424, w: 104, h: 282, hasAgent: false },
  { key: 'office', name: 'Office Manager：等我裁決或處理', color: '#f0e442', x: 130, y: 424, w: 404, h: 282, hasAgent: true },
  // No work item is ever in these two. The lounge is where two agents talk: an objection one raised
  // to another, face to face, or idle chatter. The break room is for a coffee.
  { key: 'lounge', name: '交誼廳', color: '#d9a05b', x: 546, y: 424, w: 212, h: 282, hasAgent: false, isSocial: true },
  { key: 'break', name: '茶水間', color: '#7fb7a4', x: 770, y: 424, w: 288, h: 282, hasAgent: false, isSocial: true },
  // The lift to the second floor: nobody but the two bosses takes it.
  { key: 'lift', name: '電梯', color: '#9aa7b5', x: 1070, y: 424, w: 196, h: 282, hasAgent: false, isSocial: true },
  // The second floor (floor: 2; a room without it is on the first), the council: the offices the two
  // bosses go up to; my own cubicle beside them, a desk wide; the one office of the council, where every role of the /team
  // roster has a desk; the meeting room they go to while an agent team works; and the lift at the
  // place it has downstairs. No work item is ever up here: the meeting room holds the newest /team
  // discussions of the vault (readTeam), one folder each. One floor is shown at a time.
  { key: 'bearRoom', name: '熊董辦公室', color: '#c9a227', floor: 2, x: 14, y: 56, w: 520, h: 340, hasAgent: false, isSocial: true },
  { key: 'duckRoom', name: '鴨總辦公室', color: '#ffd41d', floor: 2, x: 546, y: 56, w: 520, h: 340, hasAgent: false, isSocial: true },
  { key: 'myRoom', name: '我的座位', color: '#7fd1c7', floor: 2, x: 1078, y: 56, w: 188, h: 340, hasAgent: false, isSocial: true },
  { key: 'council', name: '議事部辦公室', color: '#8fb8de', floor: 2, x: 14, y: 424, w: 836, h: 282, hasAgent: false, isSocial: true },
  { key: 'meeting', name: '議事廳', color: '#f28fb1', floor: 2, x: 862, y: 424, w: 196, h: 282, hasAgent: false },
  { key: 'lift2', name: '電梯', color: '#9aa7b5', floor: 2, x: 1070, y: 424, w: 196, h: 282, hasAgent: false, isSocial: true },
]
const ROOM = Object.fromEntries(ROOMS.map(r => [r.key, r]))
const floorOf = r => r.floor || 1
const FLOOR_NAME = { 1: '1F 產線部', 2: '2F 議事部' }
// Who has a work item in each state (the same table as $script:BoardRooms).
const STATE_ROOM = {
  NEW: 'intake', BRIEFED: 'builder', PLANNED: 'office', BUILDING: 'builder', TESTING: 'tester',
  SEC_REVIEW: 'security', REVIEW: 'reviewer', READY: 'ready', PARKED: 'parked', BLOCKED: 'office',
}
const AGENT_NAME = { intake: 'Intake', builder: 'Builder', tester: 'Tester', security: 'Security', reviewer: 'Reviewer', office: 'Office Manager' }
const THREAD_ROLE = { intake: 'intake', builder: 'builder', tester: 'tester', security: 'security', reviewer: 'reviewer', 'office-manager': 'office' }

// ---------------------------------------------------------------------------------------------
// Reading the office (pure: paths in, plain values out)

function roomOf(status) {
  if (status.pendingDecision != null && status.state !== 'PARKED') return 'office'
  return STATE_ROOM[status.state] || null
}

// What the mod wrote about the agent on this item, or null when nobody works on it now: the status
// must be working or waiting and the last write at most 90 seconds old (the rule of Get-VaultLiveLine).
function liveOf(raw, nowMs) {
  let l
  try { l = JSON.parse(raw) } catch { return null }
  if (!l || (l.status !== 'working' && l.status !== 'waiting') || !AGENT_NAME[l.role] || l.role === 'office') return null
  const beat = Date.parse(l.beat)
  if (!Number.isFinite(beat) || nowMs - beat > LIVE_MAX_AGE_MS) return null
  const minutesSince = iso => {
    const t = Date.parse(iso)
    return Number.isFinite(t) ? Math.max(0, Math.floor((nowMs - t) / 60000)) : null
  }
  // A command the agent left running in the background (the mod's `background`): what it is and for
  // how long. `expected` is filled in by readOffice when an earlier run says how long it takes.
  const bg = l.background && typeof l.background === 'object' ? l.background : null
  return {
    role: l.role, status: l.status, action: String(l.action || ''), target: String(l.target || ''),
    isDebugging: !!l.isDebugging, minutes: minutesSince(l.since),
    background: bg ? { action: String(bg.action || ''), target: String(bg.target || ''), minutes: minutesSince(bg.since), expected: null }
      // Its turn ended for background work whose start the mod did not see: something still runs.
      : l.status === 'waiting' ? { action: '執行', target: '背景工作', minutes: minutesSince(l.since), expected: null } : null,
  }
}

// True while the agent does nothing but wait for its background command.
const isWaitingOn = live => !!(live && live.background && (live.status === 'waiting' || /等待/.test(live.action)))

// How many minutes this item's last test run of that tier took, from office/work/<id>/test-runs
// (SPEC §3.12), or null. A run that skipped every part took no time and says nothing.
function lastTestMinutes(dir, tier) {
  try {
    const runs = path.join(dir, 'test-runs')
    const files = fs.readdirSync(runs).filter(n => n.endsWith(`-${tier}.json`))
      .map(n => ({ n, t: fs.statSync(path.join(runs, n)).mtimeMs })).sort((a, b) => b.t - a.t)
    for (const f of files.slice(0, 5)) {
      const r = JSON.parse(fs.readFileSync(path.join(runs, f.n), 'utf8').replace(/^\uFEFF/, ''))
      const min = Math.round((Date.parse(r.finishedAt) - Date.parse(r.startedAt)) / 60000)
      if (Number.isFinite(min) && min >= 1) return min
    }
  } catch { /* no runs yet */ }
  return null
}

function postureOf(live) {
  if (!live) return 'idle'
  if (live.status === 'waiting' || /等待/.test(live.action)) return live.background ? 'watching' : 'waiting'
  if (/測試/.test(live.action)) return 'testing'
  if (/寫程式|commit/.test(live.action)) return 'coding'
  if (/閱讀|搜尋/.test(live.action)) return 'reading'
  return 'running'
}

// The item an agent's character shows, of those in the model: one its role works on now, an agent
// that is at it before one that only waits for its background work. Two agents of a role can run at
// once; `more` is how many other items of the role are live as well, and `bg` the background command
// the machine shows: the shown item's own, else that of another item of the role.
function workOf(items, role) {
  const live = items.filter(it => it.live && it.live.role === role)
  const it = live.find(i => !isWaitingOn(i.live) && i.live.status !== 'waiting') || live[0]
  const withBg = (it && it.live.background ? it : null) || live.find(i => i.live.background)
  return { it, more: Math.max(0, live.length - 1), bg: withBg ? { ...withBg.live.background, num: withBg.num } : null }
}

// The lines under an agent: `it` is the item it works on now (with .live) or undefined, `mine` the
// items in its room, `more` how many other items it works on at the same time. { main, sub, title },
// sub null for a single line; null when there is nothing to say.
function captionOf(key, it, mine, more = 0) {
  if (it) {
    const l = it.live
    const bg = l.background
    // Waiting for its background command: that command and its time, not the wait's own.
    const on = isWaitingOn(l)
    const minutes = on ? bg.minutes : l.minutes
    const doing = on ? '等待' : l.status === 'waiting' ? '等背景工作' : (l.action || '工作中') + (l.isDebugging ? '（除錯中）' : '')
    const what = on ? [bg.target, bg.expected ? `上次 ${bg.expected} 分` : ''].filter(Boolean).join(' · ') : l.target
    const others = more ? `另有 ${more} 件進行中` : ''
    return { main: [it.num, doing, minutes ? `${minutes} 分` : ''].filter(Boolean).join(' · ') + (more ? `　＋${more}` : ''), sub: what, title: [`${it.ref}　${what}`, others].filter(Boolean).join('\n') }
  }
  if (key === 'office') return { main: mine.length ? `${mine.length} 件等你` : '沒有待辦', sub: null, title: '' }
  // The item is this agent's to do, but no agent reports working on it. Something happened to it a
  // moment ago: the Office Manager is between two steps of the loop, handing it on. Nothing for a
  // while: the session that runs it waits or is not there, and the line says for how long.
  if (mine.length) {
    const count = mine.length > 1 ? ` 等 ${mine.length} 件` : ''
    const title = mine.map(i => i.ref).join('、')
    const moving = mine.find(i => i.quiet && i.quiet.ms <= HANDOVER_MAX_AGE_MS)
    if (moving) return { main: `${moving.num}${count} · 交接中`, sub: 'Office Manager 處理中', title }
    const ages = mine.map(i => i.quiet && i.quiet.ms).filter(Number.isFinite)
    const minutes = ages.length ? Math.floor(Math.min(...ages) / 60000) : 0
    return { main: `${mine[0].num}${count} · 待命`, sub: '目前沒有 agent 在執行' + (minutes ? ` · 已 ${minutes} 分` : ''), title }
  }
  return null
}

// What a folder shows. It is small: a waiting decision matters more than the state, the rounds ride along.
function folderText(it) {
  return {
    proj: it.project, num: it.num,
    state: (it.pending != null ? `等裁決 #${it.pending}` : it.state) + (it.round ? ` · R${it.round}` : ''),
    title: [`${it.ref}　${it.title}`, it.state, it.round ? `返工 ${it.round} 輪` : '', it.pending != null ? `等裁決 #${it.pending}` : ''].filter(Boolean).join('\n'),
  }
}

// How long ago the newest line of an events.jsonl text (its end is enough) was written, and by which
// role: { ms, role }, or null when no line can be read.
function lastEventOf(text, nowMs) {
  const lines = text.split(/\r?\n/).filter(Boolean)
  for (let i = lines.length - 1; i >= 0; i--) {
    let e
    try { e = JSON.parse(lines[i]) } catch { continue }   // the first line of a tail is cut off
    const t = Date.parse(e && e.ts)
    if (Number.isFinite(t)) return { ms: Math.max(0, nowMs - t), role: String(e.role || '') }
  }
  return null
}

// The last `max` bytes of a file as text.
function tailOf(file, max) {
  const size = fs.statSync(file).size
  const fd = fs.openSync(file, 'r')
  try {
    const len = Math.min(size, max)
    const buf = Buffer.alloc(len)
    fs.readSync(fd, buf, 0, len, size - len)
    return { text: buf.toString('utf8'), size }
  } finally { fs.closeSync(fd) }
}

// The last entry of a thread.md text: { key, from, to, kind, text }, or null.
function lastThreadEntry(text) {
  const heads = [...text.matchAll(/^### \[([^\]]+)\] (\S+) → (\S+) · (\S+)[ \t]*\r?\n/gm)]
  const m = heads[heads.length - 1]
  if (!m) return null
  const body = text.slice(m.index + m[0].length).split(/\r?\n/).map(s => s.trim()).filter(s => s && !/^refs:/.test(s))
  return { key: `${heads.length}|${m[1]}|${m[2]}|${m[4]}`, from: m[2], to: m[3], kind: m[4], text: body[0] || '' }
}

// Every open work item of the office folder. Never throws: a folder that cannot be read is left out,
// and a missing office folder comes back as { items: [], error }.
function readOffice(officeRoot, nowMs = Date.now()) {
  const workRoot = path.join(officeRoot || '', 'work')
  let names
  try { names = fs.readdirSync(workRoot) } catch { return { items: [], error: `找不到 ${workRoot}` } }
  const items = []
  // Every work item the office has and has not given up: `<project path>#<iid>`, as GitLab writes it.
  const taken = []
  for (const id of names) {
    const dir = path.join(workRoot, id)
    let s
    try { s = JSON.parse(fs.readFileSync(path.join(dir, 'status.json'), 'utf8').replace(/^\uFEFF/, '')) } catch { continue }
    if (s && !s.abandonedAt && s.state !== 'PURGED') taken.push(`${s.project}#${s.iid}`)
    if (!s || s.abandonedAt || s.state === 'DELIVERED' || s.state === 'PURGED') continue
    const room = roomOf(s)
    if (!room) continue
    let live = null
    try { live = liveOf(fs.readFileSync(path.join(dir, 'live.json'), 'utf8'), nowMs) } catch { /* nobody works on it */ }
    if (live && live.background && /測試|驗證/.test(live.background.action + live.background.target)) {
      live.background.expected = lastTestMinutes(dir, /快速/.test(live.background.target) ? 'fast' : 'full')
    }
    let said = null
    try {
      // The last entry is all that is shown, and it sits at the end of an append-only file.
      const { text, size } = tailOf(path.join(dir, 'thread.md'), 8192)
      said = lastThreadEntry(text)
      if (said) said.key = `${size}|${said.key}`
    } catch { /* no thread yet */ }
    // With no agent on it, when something last happened to it says whether it is being handed on.
    let quiet = null
    if (!live) {
      try { quiet = lastEventOf(tailOf(path.join(dir, 'events.jsonl'), 4096).text, nowMs) } catch { /* no events yet */ }
    }
    const project = String(s.project || '').split('/').pop()
    items.push({
      id, project, num: `#${s.iid}`, ref: `${project}#${s.iid}`, title: String(s.title || ''), state: String(s.state),
      round: Number(s.round) || 0, pending: s.pendingDecision ?? null, room, live, said, quiet,
    })
  }
  items.sort((a, b) => a.ref.localeCompare(b.ref, 'en', { numeric: true }))
  return { items, taken, error: null }
}

// How many discussions the meeting room shows: two rows of two folders, under the table.
const TEAM_SHOWN = 4
// The roster of /team (~/.claude/agents/team-*.md): what a role is called and its colour at the table.
const TEAM_ROLE = {
  'team-architect': { name: '架構師', color: '#56b4e9' },
  'team-skeptic': { name: '唱反調', color: '#e69f00' },
  'team-verifier': { name: '驗證者', color: '#2fbf71' },
  'team-security': { name: '安全', color: '#e5484d' },
  'team-advocate': { name: '需求代表', color: '#b07cf7' },
  // The one teammate that changes files: it works at its own desk and does not go to the table.
  'team-builder': { name: '開發者', color: '#f2994a', atDesk: true },
}
const TEAM_OTHER = { name: '隊友', color: '#c0c4cc' }
// Where the members of a team are: `table`, those who sit in the meeting room (its five chairs),
// and `desks`, by role, those whose role works at its own desk in the council's office.
function teamPlaces(team) {
  const table = []
  const desks = {}
  for (const m of team ? team.members : []) {
    if (TEAM_ROLE[m.role] && TEAM_ROLE[m.role].atDesk) (desks[m.role] = desks[m.role] || []).push(m)
    else if (table.length < 5) table.push(m)
  }
  return { table, desks }
}
// What a teammate is doing, for the line under the cursor.
const teammateLine = m => [`${m.name}（${(TEAM_ROLE[m.role] || TEAM_OTHER).name}）`, m.status === 'idle' ? '等訊息' : [m.action || '工作中', m.target, m.minutes ? `${m.minutes} 分` : ''].filter(Boolean).join(' · ')].join('\n')
// The posture of a desk several teammates of one role share: of the first that works, else waiting.
const deskPosture = members => {
  const busy = members.find(m => m.status !== 'idle')
  return busy ? postureOf({ status: 'working', action: busy.action }) : members.length ? 'waiting' : 'idle'
}
// The five chairs of the meeting room: three behind the table, one at each end. Who sits where
// depends on how many there are, so a small team does not sit all on one side.
const SEAT_ORDER = { 1: [1], 2: [0, 2], 3: [0, 1, 2], 4: [0, 2, 3, 4], 5: [0, 1, 2, 3, 4] }
const seatsOf = n => SEAT_ORDER[Math.max(0, Math.min(5, n))] || []

// Who took part in a discussion, from its front matter: `lineup` is ["name:role", …] (role may be
// empty); notes without it give the names of `members`. [{ name, role }], at most five.
function lineupOf(fm) {
  const list = text => { try { const a = JSON.parse(text); return Array.isArray(a) ? a.map(String) : [] } catch { return [] } }
  const seats = list(fm.lineup).map(s => { const i = s.lastIndexOf(':'); return i < 0 ? { name: s, role: null } : { name: s.slice(0, i), role: s.slice(i + 1) || null } })
  return (seats.length ? seats : list(fm.members).map(name => ({ name, role: null }))).filter(s => s.name).slice(0, 5)
}

// The front matter of a note's text as { key: text }, or null when it has none. Only `key: value`
// lines; a value in double quotes is read as the JSON string it is.
function frontMatter(text) {
  const m = /^\uFEFF?---\r?\n([\s\S]*?)\r?\n---[ \t]*(\r?\n|$)/.exec(text)
  if (!m) return null
  const out = {}
  for (const line of m[1].split(/\r?\n/)) {
    const kv = /^([A-Za-z][\w-]*):[ \t]*(.*)$/.exec(line)
    if (!kv) continue
    let v = kv[2].trim()
    if (v.startsWith('"')) { try { v = String(JSON.parse(v)) } catch { /* kept as written */ } }
    out[kv[1]] = v
  }
  return out
}

// The newest /team discussions of the vault (team/<date>-<topic>.md, type team-session, written by
// team-vault.ps1), newest first, as items of the meeting room: they are drawn as folders like work
// items, and `isSession` tells them apart. Never throws: no team folder means no discussions.
function readTeam(vaultRoot, limit = TEAM_SHOWN) {
  const dir = path.join(vaultRoot || '', 'team')
  let names
  try { names = fs.readdirSync(dir) } catch { return [] }
  // The name starts with the date, so the names in reverse are newest first.
  names = names.filter(n => /^\d{4}-\d{2}-\d{2}-.+\.md$/.test(n)).sort().reverse()
  const items = []
  for (const name of names) {
    if (items.length >= limit) break
    let fm = null
    try {
      const fd = fs.openSync(path.join(dir, name), 'r')
      try {
        const buf = Buffer.alloc(2048)
        fm = frontMatter(buf.toString('utf8', 0, fs.readSync(fd, buf, 0, buf.length, 0)))
      } finally { fs.closeSync(fd) }
    } catch { continue }
    if (!fm || fm.type !== 'team-session') continue
    const count = k => Math.max(0, Number(fm[k]) || 0)
    const topic = fm.topic || name.slice(11, -3)
    items.push({
      id: `team/${name.slice(0, -3)}`, isSession: true, room: 'meeting',
      // On the folder: the topic small on top, the day in large, what came of it below.
      project: topic, num: name.slice(5, 10), ref: `團隊討論 ${name.slice(0, 10)}`, title: topic,
      state: `成立 ${Math.max(0, count('findings') - count('dropped'))} · 推翻 ${count('dropped')}`,
      round: 0, pending: null, live: null, said: null, seats: lineupOf(fm),
    })
  }
  return items
}

// The agent team that works right now, from the files the team-live mod writes (one per session,
// <dir>/<session id>.json, removed when its team is over), or null: the one written last, and only
// while its last write is at most 90 seconds old, so a session that died stops showing.
// { id, topic, members: [{ name, role, status: working | idle, action, target, minutes }], said }
// where `said` is the newest message between them ({ key, from, to, text }) or null. Never throws.
// What the two bosses wrote on the GitLab issues I watch: office/boss-notes.json, written by
// scripts/boss-notes.ps1 (the plugin itself never asks GitLab). [{ key, who, ref, text, at, url }]
// in the order written; who is 'bear' or 'duck'. Nothing when the file is missing or not as expected.
function readBossNotes(officeRoot) {
  try {
    const doc = JSON.parse(fs.readFileSync(path.join(officeRoot, 'boss-notes.json'), 'utf8'))
    return (Array.isArray(doc.notes) ? doc.notes : [])
      .filter(n => n && (n.who === 'bear' || n.who === 'duck') && typeof n.text === 'string' && n.text)
      .map(n => ({ key: `${n.ref}/${n.id}`, who: n.who, ref: String(n.ref || ''), text: n.text, at: Date.parse(n.at) || 0, url: String(n.url || '') }))
  } catch { return [] }
}
// The notes I have not acknowledged. `acks` holds the keys of those I have: kept for the plugin's
// whole run and shared by the views, and saved with the plugin's settings (Obsidian's data.json),
// so a note stays acknowledged. What a note says is shown as it is; it is data, and nothing here
// acts on it.
const unreadNotes = (notes, acks) => notes.filter(n => !acks.has(n.key))
const noteAcks = new Set()
// What the agent runtime watchdog saw at its last pass (SPEC §3.16): summary.json in its data
// folder, written by watchdog/huddle_watchdog. { at, incidents: [{ id, item, role, rule, level,
// score, text }] } in the order written (the worst first), or null when there is no such file.
// What it says is shown as it is; it is data, and nothing here acts on it.
const WATCH_RULE = { R01: '工具逾時', R02: '重複呼叫', R04: '重複錯誤', R05: '沒有進展', R06: '沒有動靜', R08: '超過預期時間', R11: '心跳中斷' }
const WATCH_LEVELS = ['NORMAL', 'WARNING', 'HIGH_RISK', 'CRITICAL']
const WATCH_SHOWN = 4
// The watchdog passes every 5 minutes: three missed passes and it is no longer watching.
const WATCH_STALE_MS = 15 * 60000
// Where the watchdog keeps its data (watchdog/huddle_watchdog/config.py), or null.
function watchdogHome(env = process.env) {
  if (env.HUDDLE_WATCHDOG_HOME) return env.HUDDLE_WATCHDOG_HOME
  return env.LOCALAPPDATA ? path.join(env.LOCALAPPDATA, 'huddle-watchdog') : null
}
function readWatchdog(dir) {
  try {
    const doc = JSON.parse(fs.readFileSync(path.join(dir, 'summary.json'), 'utf8'))
    const incidents = (Array.isArray(doc.incidents) ? doc.incidents : [])
      .filter(i => i && typeof i.id === 'string' && WATCH_LEVELS.includes(i.level))
      .map(i => ({ id: i.id, item: String(i.item || ''), role: String(i.role || ''), rule: String(i.rule || ''), level: i.level, score: Number(i.riskScore) || 0, text: String(i.text || '') }))
    return { at: Date.parse(doc.lastScanAt) || 0, incidents }
  } catch { return null }
}
// The one line that says whether the watchdog watches: { text, isLate }.
function watchLine(w, nowMs) {
  if (!w.at) return { text: '看門狗還沒掃描過', isLate: true }
  const late = nowMs - w.at
  if (late > WATCH_STALE_MS) return { text: `看門狗已 ${Math.floor(late / 60000)} 分鐘沒掃描`, isLate: true }
  const at = new Date(w.at).toLocaleTimeString('zh-TW', { hour12: false, hour: '2-digit', minute: '2-digit' })
  return { text: `看門狗 ${at} · ${w.incidents.length ? `警示 ${w.incidents.length}` : '無警示'}`, isLate: false }
}
// Fills the watchdog's corner of a view: its line, and a card for each incident. Empty when the
// watchdog has never written (w is null). Drawn again only when what it shows has changed.
function fillWatch(doc, box, w, nowMs) {
  const line = w ? watchLine(w, nowMs) : null
  const key = w ? `${line.text}|${w.incidents.map(i => `${i.id}${i.level}${i.score}`).join('|')}` : ''
  if (box.watchKey === key) return
  box.watchKey = key
  box.textContent = ''
  if (!w) return
  box.appendChild(el(doc, 'div', `ho-watch-line${line.isLate ? ' is-late' : ''}`, line.text))
  for (const i of w.incidents.slice(0, WATCH_SHOWN)) {
    const card = el(doc, 'div', `ho-watch-card is-${i.level.toLowerCase().replace('_', '-')}`)
    card.title = `${i.text}（${i.level} ${i.score}，${i.id}）`
    card.append(el(doc, 'div', 'ho-watch-who', `${AGENT_NAME[i.role] || i.role} · ${WATCH_RULE[i.rule] || i.rule}`), el(doc, 'div', 'ho-watch-text', i.item.length > 22 ? `…${i.item.slice(-21)}` : i.item))
    box.appendChild(card)
  }
  if (w.incidents.length > WATCH_SHOWN) box.appendChild(el(doc, 'div', 'ho-note-more', `還有 ${w.incidents.length - WATCH_SHOWN} 項`))
}
// What is assigned to me on GitLab and the office has not taken: office/assigned.json, written by
// scripts/notify-new.ps1 on every run of its scheduled task (the plugin itself never asks GitLab),
// less the work items the office has (`taken`, from readOffice). { at, items: [{ ref, short, title,
// url }] } in the order written, or null when there is no such file. Shown only: a title is data.
// An item the council's scout discussed (office/council/<id>.json, written by
// scripts/council-record.ps1) also has { verdict, summary, route }, unless its issue changed since.
const VERDICT = { take: '建議收', ask: '要先問', skip: '不建議' }
const workItemId = (project, iid) => `${project.toLowerCase().replace(/[^a-z0-9._-]+/g, '-').replace(/^-+|-+$/g, '')}-${iid}`
function readCouncilNote(officeRoot, project, iid, updatedAt) {
  try {
    const n = JSON.parse(fs.readFileSync(path.join(officeRoot, 'council', `${workItemId(project, iid)}.json`), 'utf8').replace(/^\uFEFF/, ''))
    if (!VERDICT[n.verdict]) return null
    const seen = Date.parse(n.issueUpdatedAt), now = Date.parse(updatedAt)
    if (now && !(seen >= now)) return null
    return { verdict: n.verdict, summary: String(n.summary || ''), route: n.route === 'line-full' ? 'line-full' : 'line' }
  } catch { return null }
}
function readAssigned(officeRoot, taken = []) {
  try {
    const doc = JSON.parse(fs.readFileSync(path.join(officeRoot, 'assigned.json'), 'utf8').replace(/^\uFEFF/, ''))
    const has = new Set(taken)
    const items = (Array.isArray(doc.items) ? doc.items : [])
      .filter(i => i && typeof i.reference === 'string' && /^[^#]+#\d+$/.test(i.reference) && !has.has(i.reference))
      .map(i => {
        const [project, iid] = i.reference.split('#')
        return { ref: i.reference, short: `${project.split('/').pop()}#${iid}`, title: String(i.title || ''), url: String(i.webUrl || ''), ...readCouncilNote(officeRoot, project, iid, i.updatedAt) }
      })
    return { at: Date.parse(doc.fetchedAt) || 0, items }
  } catch { return null }
}
const INBOX_SHOWN = 8
// The scheduled task runs every 10 minutes: after three missed runs the list is said to be old.
const INBOX_STALE_MS = 30 * 60000
// Fills the inbox of a view: a badge with how many wait, and under it, when the badge is clicked,
// the first of them; a row opens its work item on GitLab. Empty when nothing waits.
function fillInbox(doc, box, a, nowMs, on) {
  const isOld = !!a && nowMs - a.at > INBOX_STALE_MS
  const key = a && a.items.length ? `${isOld}|${a.items.map(i => `${i.ref}:${i.verdict || ''}:${i.route || ''}:${i.summary || ''}`).join('|')}` : ''
  if (box.inboxKey === key) return
  box.inboxKey = key
  box.textContent = ''
  if (!key) { box.classList.remove('is-open'); return }
  const talked = a.items.filter(i => i.verdict).length
  const badge = el(doc, 'button', 'ho-inbox-badge', `待收 ${a.items.length}${talked ? ` · 已議 ${talked}` : ''}`)
  badge.title = '指派給我、還沒收進 Huddle 的單；「已議」是議事部討論過的（點一下展開）'
  badge.addEventListener('click', e => { e.stopPropagation(); box.classList.toggle('is-open') })
  const list = el(doc, 'div', 'ho-inbox-list')
  if (isOld) list.appendChild(el(doc, 'div', 'ho-inbox-old', `清單是 ${Math.floor((nowMs - a.at) / 60000)} 分鐘前的`))
  for (const i of a.items.slice(0, INBOX_SHOWN)) {
    const row = el(doc, 'div', 'ho-inbox-row')
    row.title = i.verdict ? `${i.ref} ${i.title}\n議事部：${VERDICT[i.verdict]}${i.route === 'line-full' ? '（產線已滿）' : ''}。${i.summary}` : `${i.ref} ${i.title}`
    row.append(el(doc, 'span', 'ho-inbox-ref', i.short))
    if (i.verdict) row.append(el(doc, 'span', `ho-inbox-v is-${i.verdict}`, VERDICT[i.verdict] + (i.route === 'line-full' ? '·線滿' : '')))
    row.append(el(doc, 'span', '', i.title))
    if (i.url && on && on.openUrl) row.addEventListener('click', e => { e.stopPropagation(); on.openUrl(i.url) })
    list.appendChild(row)
    if (i.verdict && i.summary) list.appendChild(el(doc, 'div', 'ho-inbox-sum', clip(i.summary, 80)))
  }
  if (a.items.length > INBOX_SHOWN) list.appendChild(el(doc, 'div', 'ho-note-more', `還有 ${a.items.length - INBOX_SHOWN} 張`))
  box.append(badge, list)
}
// How many cards fit under my desk.
const NOTES_SHOWN = 2
const noteText = n => `${n.ref}：${clip(n.text, 60)}`

function readTeamLive(dir, nowMs = Date.now()) {
  let names
  try { names = fs.readdirSync(dir).filter(n => n.endsWith('.json')) } catch { return null }
  let best = null
  for (const name of names) {
    let l
    try { l = JSON.parse(fs.readFileSync(path.join(dir, name), 'utf8').replace(/^\uFEFF/, '')) } catch { continue }
    const beat = Date.parse(l && l.beat)
    if (!l || !Array.isArray(l.members) || !Number.isFinite(beat) || nowMs - beat > LIVE_MAX_AGE_MS || beat - nowMs > LIVE_MAX_AGE_MS) continue
    const members = l.members.filter(m => m && typeof m.name === 'string' && m.name).slice(0, 5).map(m => {
      const since = Date.parse(m.since)
      return {
        name: m.name, role: String(m.role || ''), status: m.status === 'idle' ? 'idle' : 'working',
        action: String(m.action || ''), target: String(m.target || ''),
        minutes: Number.isFinite(since) ? Math.max(0, Math.floor((nowMs - since) / 60000)) : null,
      }
    })
    if (!members.length || (best && best.beat >= beat)) continue
    const last = Array.isArray(l.messages) ? l.messages[l.messages.length - 1] : null
    best = {
      beat, id: String(l.session || name.slice(0, -5)), topic: String(l.topic || ''), members,
      said: last && last.text ? { key: `${last.at}|${last.from}|${last.to}`, from: String(last.from || ''), to: String(last.to || ''), text: String(last.text) } : null,
    }
  }
  return best
}

// ---------------------------------------------------------------------------------------------
// Drawing

const PROPS = {
  intake: '<rect x="20" y="60" width="32" height="20" rx="3" fill="#fff" stroke="#2b2f36" stroke-width="2"/><path d="M20 62l16 11 16-11" fill="none" stroke="#2b2f36" stroke-width="2"/>',
  builder: '<rect x="18" y="56" width="36" height="22" rx="3" fill="#2b2f36"/><rect x="21" y="59" width="30" height="16" rx="1.5" class="ho-screen" fill="#9fe8ff"/><rect x="12" y="78" width="48" height="5" rx="2.5" fill="#5b616b"/>',
  tester: '<g transform="rotate(18 38 66)"><rect x="31" y="50" width="14" height="32" rx="7" fill="#fff" stroke="#2b2f36" stroke-width="2"/><rect x="33" y="66" width="10" height="14" rx="5" class="ho-liquid" fill="#2fbf71"/></g>',
  security: '<path d="M36 54l15 5v11c0 9-7 14-15 17-8-3-15-8-15-17V59z" fill="#fff" stroke="#2b2f36" stroke-width="2"/><path d="M29 70l5 5 9-10" fill="none" stroke="#e5484d" stroke-width="3" stroke-linecap="round" stroke-linejoin="round"/>',
  reviewer: '<circle cx="32" cy="66" r="11" fill="#eaf6ff" stroke="#2b2f36" stroke-width="3"/><path d="M40 74l11 11" stroke="#2b2f36" stroke-width="5" stroke-linecap="round"/>',
  office: '<rect x="22" y="54" width="28" height="32" rx="3" fill="#fff" stroke="#2b2f36" stroke-width="2"/><rect x="30" y="50" width="12" height="7" rx="2" fill="#2b2f36"/><path d="M27 66h18M27 72h18M27 78h11" stroke="#8a8f98" stroke-width="2" stroke-linecap="round"/>',
}

// A cabinet with a turning wheel, two lights and a bar: a command running in the background.
const MACHINE_SVG = `<svg viewBox="0 0 44 66" width="44" height="66" aria-hidden="true">
<rect x="2" y="2" width="40" height="60" rx="6" fill="#2b2f36" stroke="#5b616b" stroke-width="2"/>
<circle class="ho-wheel" cx="22" cy="24" r="11" fill="none" stroke="#9fe8ff" stroke-width="4" stroke-dasharray="9 8"/>
<circle cx="22" cy="24" r="3" fill="#9fe8ff"/>
<circle class="ho-lamp" cx="12" cy="44" r="2.5" fill="#2fbf71"/><circle class="ho-lamp ho-lamp-2" cx="20" cy="44" r="2.5" fill="#f0e442"/>
<rect x="8" y="51" width="28" height="5" rx="2.5" fill="#15171a"/><rect class="ho-bar" x="8" y="51" width="28" height="5" rx="2.5" fill="#2fbf71"/>
</svg>`

// The break room's furniture: a coffee machine and a plant.
const COFFEE_SVG = `<svg viewBox="0 0 56 84" width="56" height="84" aria-hidden="true">
<rect x="4" y="50" width="48" height="32" rx="4" fill="#3a3f47" stroke="#5b616b" stroke-width="2"/>
<rect x="10" y="6" width="36" height="46" rx="5" fill="#2b2f36" stroke="#5b616b" stroke-width="2"/>
<rect x="16" y="12" width="24" height="10" rx="2" fill="#9fe8ff" opacity=".7"/><circle cx="20" cy="30" r="2.5" fill="#2fbf71"/><circle cx="28" cy="30" r="2.5" fill="#f0e442"/>
<rect x="21" y="38" width="14" height="12" rx="2" fill="#fff" stroke="#2b2f36" stroke-width="1.5"/>
<path class="ho-steam" d="M25 36q-3-4 0-8M31 36q3-4 0-8" fill="none" stroke="#dcddde" stroke-width="1.5" stroke-linecap="round"/></svg>`
const PLANT_SVG = `<svg viewBox="0 0 44 70" width="44" height="70" aria-hidden="true">
<g class="ho-leaves"><path d="M22 46C10 40 6 24 12 12c8 8 12 20 10 34z" fill="#2fbf71"/><path d="M22 46c12-6 16-22 10-34-8 8-12 20-10 34z" fill="#27a862"/><path d="M22 48C20 34 22 16 22 6c5 12 5 28 0 42z" fill="#3ad183"/></g>
<path d="M10 46h24l-3 22H13z" fill="#b8683a" stroke="#2b2f36" stroke-width="1.5"/></svg>`

// What an agent with no work may do for a while. `away` ones leave the desk for the break room.
const IDLE = [
  { name: 'sip', weight: 3, ms: [5000, 8000] },
  { name: 'stretch', weight: 2, ms: [3000, 4500] },
  { name: 'look', weight: 2, ms: [4000, 7000] },
  { name: 'nap', weight: 1, ms: [9000, 16000] },
  { name: 'break', weight: 3, ms: [9000, 16000], away: true },
  { name: 'chat', weight: 3, ms: [8000, 14000], away: true },
  { name: 'greet', weight: 3, ms: [5000, 8000], away: true },
]
// Idle chatter in the lounge: made-up small talk, drawn in a bubble of its own kind (dashed, italic)
// so it is never taken for a thread entry, which is the only text here that an agent really wrote.
// Each entry is one exchange: what the first says, what the second answers.
const SMALL_TALK = {
  weather: [
    ['今天天氣好像不錯', '是嗎，我一整天沒離開座位'],
    ['外面是不是下雨了？', '不知道，這裡沒有窗戶'],
    ['今天好冷', '機房比較暖，要不要搬過去'],
    ['聽說週末會出太陽', '那也要排得到假才行'],
  ],
  misc: [
    ['咖啡機是不是又壞了', '我剛剛還喝得到'],
    ['午餐吃什麼', '跟昨天一樣吧'],
    ['茶水間那盆植物長高了', '大概只有它在成長'],
    ['你有看到我的杯子嗎', '在你手上'],
    ['最近單好像變多了', '噓，不要說出來'],
  ],
  early: [['才這個時間就想下班了', '我從早上就在想了'], ['今天感覺會很長', '每天都很長']],
  late: [['什麼時候才要下班啊', '等佇列清空吧'], ['今天能準時走嗎', '看有沒有人被退回來'], ['都這個時間了', '再撐一下，快了']],
  overtime: [['都過六點了，怎麼還在這', '你不也是'], ['該下班了吧', '說得好像我們能下班一樣']],
}
// What each agent says about the item it last wrote a thread entry for (the number is real; the
// sentiment is not), and what the other may answer.
const WORK_TALK = {
  intake: n => `${n} 的需求我整理好了`, builder: n => `${n} 改得我頭昏眼花`, tester: n => `${n} 的測試跑了好久`,
  security: n => `${n} 我從頭掃過一遍了`, reviewer: n => `${n} 我看完了，眼睛好痠`, office: n => `${n} 總算往前推了一步`,
}
const WORK_REPLY = ['辛苦了', '我也看到那張了', '希望不要再被退回來', '那張我有印象', '喝杯咖啡吧']
const pickOne = list => list[Math.floor(Math.random() * list.length)]

// A short conversation for two agents: lines of [who (0 or 1), text]. `last` holds, per role, the
// number of the item it last dealt with; hour is the time of day, for the talk about going home.
function smallTalk(roles, last, hour) {
  const lines = []
  const topics = ['weather', 'misc', hour >= 18 ? 'overtime' : hour >= 15 ? 'late' : 'early']
  const who = Math.random() < 0.5 ? 0 : 1
  if (last[roles[who]] && Math.random() < 0.6) lines.push([who, WORK_TALK[roles[who]](last[roles[who]])], [1 - who, pickOne(WORK_REPLY)])
  const first = lines.length ? 1 - who : who
  for (const topic of topics.sort(() => Math.random() - 0.5).slice(0, lines.length ? 1 : 2)) {
    const [say, answer] = pickOne(SMALL_TALK[topic])
    lines.push([first, say], [1 - first, answer])
  }
  return lines
}
// Where the two who talk stand in the lounge, either side of the table.
// Where two agents stand to talk: in the break room, either side of its table, below the coffee.
const talkSpot = i => ({ x: ROOM.break.x + (i === 0 ? 30 : 172), y: ROOM.break.y + 176 })
const TABLE_SVG = `<svg viewBox="0 0 84 60" width="84" height="60" aria-hidden="true">
<ellipse cx="42" cy="54" rx="30" ry="5" fill="rgba(0,0,0,.3)"/><rect x="38" y="22" width="8" height="30" fill="#7a5a36"/>
<ellipse cx="42" cy="20" rx="38" ry="12" fill="#b98a55" stroke="#2b2f36" stroke-width="1.5"/><ellipse cx="42" cy="18" rx="38" ry="12" fill="#d9a05b" stroke="#2b2f36" stroke-width="1.5"/>
<rect x="28" y="9" width="9" height="9" rx="2" fill="#fff" stroke="#2b2f36" stroke-width="1.2"/><rect x="48" y="11" width="9" height="9" rx="2" fill="#fff" stroke="#2b2f36" stroke-width="1.2"/></svg>`
// The meeting room, in the room's own coordinates: where the feet of whoever sits on a chair are.
const MEETING_SEATS = [[48, 92], [98, 88], [148, 92], [22, 120], [174, 120]]
const CHAIR_SVG = `<svg viewBox="0 0 32 40" width="32" height="40" aria-hidden="true">
<rect x="1" y="1" width="30" height="30" rx="8" fill="#5b616b" stroke="#2b2f36" stroke-width="1.5"/><rect x="5" y="30" width="4" height="9" fill="#3b3f46"/><rect x="23" y="30" width="4" height="9" fill="#3b3f46"/></svg>`
const MEETING_TABLE_SVG = `<svg viewBox="0 0 116 52" width="116" height="52" aria-hidden="true">
<ellipse cx="58" cy="47" rx="50" ry="5" fill="rgba(0,0,0,.3)"/><rect x="14" y="20" width="8" height="26" fill="#7a5a36"/><rect x="94" y="20" width="8" height="26" fill="#7a5a36"/>
<rect x="2" y="6" width="112" height="20" rx="10" fill="#b98a55" stroke="#2b2f36" stroke-width="1.5"/><rect x="2" y="3" width="112" height="20" rx="10" fill="#d9a05b" stroke="#2b2f36" stroke-width="1.5"/>
<rect x="28" y="8" width="13" height="9" rx="1.5" fill="#fff" stroke="#2b2f36" stroke-width="1.2"/><rect x="74" y="8" width="13" height="9" rx="1.5" fill="#fff" stroke="#2b2f36" stroke-width="1.2"/></svg>`
// Where the i-th role of the roster sits in the council's office: side by side at its long desk.
const councilSpot = i => ({ x: ROOM.council.x + 40 + i * 132, y: ROOM.council.y + 40 })
const IDLE_CLASSES = ['is-idle-sip', 'is-idle-stretch', 'is-idle-look', 'is-idle-nap', 'is-idle-greet', 'is-idle-greet-r']
const between = ([a, b]) => a + Math.random() * (b - a)
// Where visitors stand in the break room, in front of the coffee machine.
const breakSpot = i => ({ x: ROOM.break.x + 30 + i * 76, y: ROOM.break.y + 96 })
// The two bosses, 熊董 and 鴨總: made-up characters drawn as a bear and a duck. On the first
// floor, on their round, they sit on the sofa at the far end of the lounge, where the agents come to greet them with a wave
// and a word (agents talk to each other in the break room); now and then each takes the lift up to
// its office on the second floor, or back down. Where they are and what
// is said to them is made up, like the small talk, and drawn the same way.
const BOSS = {
  bear: { name: '熊董', talk: ['熊董好', '熊董早', '熊董辛苦了', '熊董，測試都過了', '熊董，今天會準時交付'], reply: ['辛苦了', '做得好', '好，繼續加油', '有問題隨時說'] },
  duck: { name: '鴨總', talk: ['鴨總好', '鴨總早', '鴨總辛苦了', '鴨總，需求我再確認一次', '鴨總，審查意見都處理了'], reply: ['你也辛苦了', '做得很好', '好，慢慢來', '需要幫忙就說'] },
}
// What a boss answers to a greeting, with a nod; `isNeeded`: to somebody whose SAN is low.
const CHEER = ['深呼吸，你可以的', '沒事的，慢慢來', '先喘口氣再繼續']
const replyTalk = (who, isNeeded) => pickOne(isNeeded ? CHEER : BOSS[who].reply)
// On the sofa at the far end of the lounge, away from its door (the door is on the corridor, above).
const bossSpot = { bear: { x: ROOM.lounge.x + 34, y: ROOM.lounge.y + 178 }, duck: { x: ROOM.lounge.x + 114, y: ROOM.lounge.y + 178 } }
// Where the one who greets it stands: before its boss, on the door's side.
const greetSpot = { bear: { x: bossSpot.bear.x - 14, y: bossSpot.bear.y - 112 }, duck: { x: bossSpot.duck.x + 6, y: bossSpot.duck.y - 112 } }
const greetTalk = who => pickOne(BOSS[who].talk)
// Where a boss stands in front of the lift (the same place on both floors), and where it stands
// on each floor.
const liftSpot = { x: ROOM.lift.x + ROOM.lift.w / 2 - 32, y: ROOM.lift.y + 70 }
const bossHome = {
  1: bossSpot,
  2: Object.fromEntries([['bear', ROOM.bearRoom], ['duck', ROOM.duckRoom]].map(([who, r]) => [who, { x: r.x + r.w / 2 - 32, y: r.y + 106 }])),
}
// Which floor each boss is on, and when it next changes floor by itself. Kept here, in memory
// only, so every view shows the same; made up like the rest.
const bossAt = { bear: { floor: 1, nextAt: 0 }, duck: { floor: 1, nextAt: 0 } }
const BOSS_STAY_MS = [60000, 150000]
const BOSS_WALK_MS = 2400
// The floor a boss goes to next. The bear sits in on the council while an agent team works; the
// duck comes down while somebody's SAN is low; otherwise each changes floor when its stay is over.
function bossFloorWanted(who, floor, { isTeamLive, isSanLow, isDue }) {
  if (who === 'bear' && isTeamLive) return 2
  if (who === 'duck' && isSanLow) return 1
  return isDue ? 3 - floor : floor
}
// What stands in a boss's office upstairs (made up): its desk with a name plate and
// a screen, a shelf, a motto on the wall, a sofa for visitors, and things of its own (the bear's trophy, fridge and snacks; the duck's pond).
// Me, in my cubicle upstairs: at my desk, with how many decisions wait for me (the folders in the
// Office Manager's room) under it.
const ME = { name: '我', color: '#7fd1c7' }
// Who the two bosses and I look like is not part of the plugin. Without anything else each is a
// plain figure in its colour. A file characters.js next to main.js replaces them (see
// characters.example.js): per character an `svg` for the flat views, and for the free-camera view
// `parts` (a boss) or `figure` (me).
const plainSvg = (w, h, color, mark) => `<svg viewBox="0 0 ${w} ${h}" width="${w}" height="${h}" aria-hidden="true">
<ellipse cx="${w / 2}" cy="${h - 4}" rx="${w * 0.32}" ry="4" fill="rgba(0,0,0,.3)"/>
<path d="M${w * 0.2} ${h - 4}V${h * 0.62}c0-${h * 0.16} ${w * 0.13}-${h * 0.24} ${w * 0.3}-${h * 0.24}s${w * 0.3} ${h * 0.08} ${w * 0.3} ${h * 0.24}v${h * 0.38 - 4}z" fill="${color}" stroke="#2b2f36" stroke-width="1.5"/>
<circle cx="${w / 2}" cy="${h * 0.25}" r="${w * 0.2}" fill="#f1c9a5" stroke="#2b2f36" stroke-width="1.5"/>
<text x="${w / 2}" y="${h * 0.74}" text-anchor="middle" font-size="${w * 0.2}" font-weight="700" fill="#15161a">${mark}</text>
</svg>`
const CHARACTERS = {
  bear: { svg: plainSvg(64, 80, '#c9a227', 'A'), parts: null },
  duck: { svg: plainSvg(64, 80, '#ffd41d', 'B'), parts: null },
  me: { svg: plainSvg(72, 96, ME.color, ME.name), figure: null },
}
// Takes what a characters.js gives; anything it leaves out stays plain.
function useCharacters(custom) {
  for (const who of Object.keys(CHARACTERS)) {
    const c = custom && custom[who]
    if (!c) continue
    for (const key of Object.keys(CHARACTERS[who])) {
      const ok = key === 'svg' ? typeof c[key] === 'string' : typeof c[key] === 'function'
      if (ok) CHARACTERS[who][key] = c[key]
    }
  }
  return CHARACTERS
}
// Reads a characters.js as a module of its own: main.js itself needs nothing but fs, path and obsidian.
function readCharacters(file) {
  const mod = { exports: {} }
  new Function('module', 'exports', fs.readFileSync(file, 'utf8'))(mod, mod.exports)
  return useCharacters(mod.exports)
}
const meSpot = { x: ROOM.myRoom.x + ROOM.myRoom.w / 2 - 36, y: ROOM.myRoom.y + 40 }
const meText = waiting => (waiting ? `${waiting} 件等我裁決` : '')
// When more waits for me than the Office Manager last told me of, it takes the lift up to my
// cubicle and says so, then goes back down. `told` is kept here, in memory only, so a change of
// view does not send it up again; it falls with the number, so the next new one is told as well.
const meNotice = { told: 0 }
const shouldTell = (waiting, told) => waiting > told
const tellText = waiting => `有 ${waiting} 件事等你裁決`
// Where a boss stands with a note for me: before my desk, the bear on my left and the duck on my
// right, above the cards.
const noteSpot = { bear: { x: ROOM.myRoom.x + 10, y: ROOM.myRoom.y + 158 }, duck: { x: ROOM.myRoom.x + 114, y: ROOM.myRoom.y + 158 } }
// A work item that is not one: shown for a while by the command that tries the Office Manager's
// trip up to me, as a decision that waits for me. It is only ever in the model of the view: nothing
// of it is read from or written to the office folder.
const DEMO_MS = 40000
const demoItem = () => ({
  id: 'demo-test', isDemo: true, project: '測試', num: '#0', ref: '測試案件#0', title: '假裝要裁決的測試案件（不是真的，不在 office 資料夾裡）',
  state: 'PLANNED', round: 0, pending: 1, room: 'office', live: null, said: null,
})
// Where the Office Manager stands in my cubicle: in front of my desk, on my right, far enough
// down that its words do not cover me.
const meVisitSpot = { x: ROOM.myRoom.x + ROOM.myRoom.w - 78, y: ROOM.myRoom.y + 190 }
const BOSS_OFFICE = {
  bear: { room: 'bearRoom', plate: '熊董', motto: '使命必達', wood: '#5a3a2a', accent: '#e5484d' },
  duck: { room: 'duckRoom', plate: '鴨總', motto: '理智長存', wood: '#7a5a36', accent: '#f4511e' },
}
const execDeskSvg = o => `<svg viewBox="0 0 170 74" width="170" height="74" aria-hidden="true">
<ellipse cx="85" cy="70" rx="78" ry="4" fill="rgba(0,0,0,.3)"/>
<rect x="34" y="2" width="40" height="26" rx="3" fill="#15161a" stroke="${o.accent}" stroke-width="2"/><rect x="50" y="28" width="8" height="6" fill="#3b3f46"/>
<rect x="2" y="32" width="166" height="12" rx="4" fill="${o.wood}" stroke="#2b2f36" stroke-width="1.5"/>
<rect x="8" y="44" width="154" height="24" rx="2" fill="${o.wood}" stroke="#2b2f36" stroke-width="1.5"/><rect x="8" y="44" width="154" height="24" rx="2" fill="#000" opacity=".18"/>
<rect x="94" y="22" width="52" height="14" rx="2" fill="#fff" stroke="#2b2f36" stroke-width="1.2"/><text x="120" y="33" text-anchor="middle" font-size="10" font-weight="700" fill="#2b2f36">${o.plate}</text></svg>`
const SHELF_SVG = `<svg viewBox="0 0 96 110" width="96" height="110" aria-hidden="true">
<rect x="2" y="2" width="92" height="106" rx="3" fill="#5a4a3a" stroke="#2b2f36" stroke-width="1.5"/>
${[10, 42, 74].map((y, row) => `<rect x="8" y="${y}" width="80" height="26" fill="#2b2320"/>` + ['#56b4e9', '#e69f00', '#2fbf71', '#e5484d', '#b07cf7', '#d0d4da', '#f0e442'].map((c, i) => `<rect x="${11 + i * 11}" y="${y + 4 + ((i + row) % 3)}" width="8" height="${22 - ((i + row) % 3)}" fill="${c}"/>`).join('')).join('')}</svg>`
const mottoSvg = o => `<svg viewBox="0 0 120 44" width="120" height="44" aria-hidden="true">
<rect x="2" y="2" width="116" height="40" rx="3" fill="#c9a227" stroke="#2b2f36" stroke-width="1.5"/><rect x="8" y="8" width="104" height="28" fill="#f6efd9"/>
<text x="60" y="28" text-anchor="middle" font-size="15" font-weight="700" fill="#2b2f36">${o.motto}</text></svg>`
const sofaSvg = color => `<svg viewBox="0 0 120 66" width="120" height="66" aria-hidden="true">
<ellipse cx="60" cy="62" rx="54" ry="4" fill="rgba(0,0,0,.3)"/>
<rect x="8" y="4" width="104" height="34" rx="10" fill="${color}" stroke="#2b2f36" stroke-width="1.5"/><rect x="8" y="4" width="104" height="34" rx="10" fill="#000" opacity=".2"/>
<rect x="2" y="24" width="18" height="34" rx="7" fill="${color}" stroke="#2b2f36" stroke-width="1.5"/><rect x="100" y="24" width="18" height="34" rx="7" fill="${color}" stroke="#2b2f36" stroke-width="1.5"/>
<rect x="18" y="32" width="84" height="26" rx="6" fill="${color}" stroke="#2b2f36" stroke-width="1.5"/></svg>`
const TROPHY_SVG = `<svg viewBox="0 0 50 78" width="50" height="78" aria-hidden="true">
<ellipse cx="25" cy="74" rx="20" ry="3.5" fill="rgba(0,0,0,.3)"/><rect x="9" y="46" width="32" height="28" rx="2" fill="#3b3f46" stroke="#2b2f36" stroke-width="1.5"/>
<path d="M14 6h22v10c0 8-5 13-11 13s-11-5-11-13z" fill="#f2c94c" stroke="#2b2f36" stroke-width="1.5"/><path d="M14 9H7c0 7 3 10 8 11M36 9h7c0 7-3 10-8 11" fill="none" stroke="#f2c94c" stroke-width="3"/>
<rect x="22" y="29" width="6" height="9" fill="#f2c94c" stroke="#2b2f36" stroke-width="1.2"/><rect x="15" y="38" width="20" height="8" rx="2" fill="#f2c94c" stroke="#2b2f36" stroke-width="1.5"/>
<text x="25" y="64" text-anchor="middle" font-size="9" font-weight="700" fill="#f2c94c">No.1</text></svg>`
// In the bear's office: a fridge and a cabinet of snacks.
const FRIDGE_SVG = `<svg viewBox="0 0 46 100" width="46" height="100" aria-hidden="true">
<ellipse cx="23" cy="96" rx="20" ry="3.5" fill="rgba(0,0,0,.3)"/>
<rect x="3" y="2" width="40" height="92" rx="5" fill="#e8eaee" stroke="#2b2f36" stroke-width="1.5"/>
<path d="M3 34h40" stroke="#2b2f36" stroke-width="1.5"/><rect x="34" y="12" width="3.5" height="16" rx="1.5" fill="#8a8f98"/><rect x="34" y="42" width="3.5" height="24" rx="1.5" fill="#8a8f98"/>
<rect x="9" y="8" width="12" height="6" rx="1.5" fill="#9fe8ff"/></svg>`
const SNACK_SVG = `<svg viewBox="0 0 62 86" width="62" height="86" aria-hidden="true">
<ellipse cx="31" cy="82" rx="27" ry="3.5" fill="rgba(0,0,0,.3)"/>
<rect x="2" y="2" width="58" height="78" rx="3" fill="#8a6b4c" stroke="#2b2f36" stroke-width="1.5"/>
${[7, 31, 55].map((y, row) => `<rect x="6" y="${y}" width="50" height="20" fill="#f6efd9"/>` + ['#e5484d', '#f2c94c', '#2fbf71', '#56b4e9', '#e69f00'].map((c, i) => (i + row) % 2
  ? `<circle cx="${11 + i * 10}" cy="${y + 13}" r="4.5" fill="${c}" stroke="#2b2f36" stroke-width=".8"/>`
  : `<rect x="${7 + i * 10}" y="${y + 5}" width="8" height="14" rx="1.5" fill="${c}" stroke="#2b2f36" stroke-width=".8"/>`).join('')).join('')}</svg>`
// The screen on a desk of the council's office, seen from behind, edged in the role's colour.
const monitorSvg = color => `<svg viewBox="0 0 40 38" width="40" height="38" aria-hidden="true">
<rect x="2" y="2" width="36" height="24" rx="3" fill="#15161a" stroke="${color}" stroke-width="2"/><circle cx="20" cy="14" r="2.5" fill="${color}"/>
<rect x="17" y="26" width="6" height="6" fill="#3b3f46"/><rect x="9" y="32" width="22" height="4" rx="2" fill="#3b3f46"/></svg>`
const LIFT_SVG = `<svg viewBox="0 0 84 100" width="84" height="100" aria-hidden="true">
<rect x="2" y="2" width="80" height="96" rx="6" fill="#3b3f46" stroke="#2b2f36" stroke-width="1.5"/>
<rect x="10" y="18" width="31" height="76" fill="#aeb6c2"/><rect x="43" y="18" width="31" height="76" fill="#c3cad4"/>
<rect x="30" y="5" width="24" height="9" rx="2" fill="#15161a"/><path d="M38 12.5l4-5.5 4 5.5z" fill="#2fbf71"/></svg>`

// SAN: what long work wears down and a word with 鴨總 brings back. Made up as well. Kept here, in
// memory only, so every view shows the same number; nothing is read from or written to the office.
const SAN = { max: 100, low: 30, perMinute: 6, perMinuteDebugging: 12, perSecondGreeting: 18, pass: 10 }
const SAN_TALK = ['SAN 值見底了，去找鴨總聊聊', '撐不住了，找鴨總打個氣', '鴨總，我需要一點鼓勵']
const sanTalk = () => pickOne(SAN_TALK)
const sanity = {}
const sanOf = key => (sanity[key] == null ? SAN.max : sanity[key])
const addSan = (key, n) => (sanity[key] = Math.max(0, Math.min(SAN.max, sanOf(key) + n)))
const isWearing = posture => !['idle', 'waiting', 'watching'].includes(posture)
// The value after `ms` in a posture: only work wears it down, debugging twice as fast.
function sanAfter(value, posture, isDebugging, ms) {
  if (!isWearing(posture)) return value
  return Math.max(0, value - ((isDebugging ? SAN.perMinuteDebugging : SAN.perMinute) * ms) / 60000)
}

// A character: a round body in its office's colour, a head, two hands and the tool of its trade.
function characterSvg(role, color) {
  return `<svg viewBox="0 0 72 96" width="72" height="96" aria-hidden="true">
<ellipse cx="36" cy="91" rx="22" ry="4" class="ho-shadow"/>
<g class="ho-body"><path d="M14 88V62c0-13 10-22 22-22s22 9 22 22v26z" fill="${color}"/>
<g class="ho-head"><circle cx="36" cy="26" r="18" fill="${color}"/><circle cx="36" cy="26" r="18" fill="#fff" opacity=".55"/>
<g class="ho-eyes"><circle cx="29" cy="26" r="2.6" fill="#2b2f36"/><circle cx="43" cy="26" r="2.6" fill="#2b2f36"/></g>
<path class="ho-mouth" d="M31 34q5 4 10 0" fill="none" stroke="#2b2f36" stroke-width="2" stroke-linecap="round"/></g>
<g class="ho-prop">${PROPS[role] || ''}</g>
<g class="ho-cup"><rect x="50" y="62" width="11" height="12" rx="2" fill="#fff" stroke="#2b2f36" stroke-width="1.5"/><path d="M61 65q5 1 0 6" fill="none" stroke="#2b2f36" stroke-width="1.5"/></g>
<g class="ho-hands"><circle class="ho-hand-l" cx="17" cy="72" r="5.5" fill="${color}" stroke="#2b2f36" stroke-width="1.5"/><circle class="ho-hand-r" cx="55" cy="72" r="5.5" fill="${color}" stroke="#2b2f36" stroke-width="1.5"/></g></g>
</svg>`
}

const el = (doc, tag, cls, text) => {
  const n = doc.createElement(tag)
  if (cls) n.className = cls
  if (text != null) n.textContent = text
  return n
}
const clip = (s, n) => (s.length > n ? `${s.slice(0, n - 1)}…` : s)
// Where a thing stands on the floor. In the 3D view the floor is tilted back and --ho-up turns the
// thing upright again (0deg in the flat view), so the same coordinates serve both.
const place = (node, x, y) => { node.style.transform = `translate(${Math.round(x)}px, ${Math.round(y)}px) rotateX(var(--ho-up, 0deg))` }

// Where things stand in a room: the agent in the middle near the top, its line under it, then the
// folders of the items in the room, two to a row (three in the wide Office Manager room).
const deskOf = r => ({ x: r.x + (r.key === 'office' ? 60 : r.w / 2 - 36), y: r.y + 40 })
function slotOf(r, i) {
  const cols = Math.max(1, Math.floor((r.w - 8) / 92))
  const top = r.key === 'meeting' ? r.y + 158 : r.hasAgent && r.key !== 'office' ? r.y + 204 : r.y + 44
  const left = r.key === 'office' ? r.x + 170 : r.x + 8
  const perRow = r.key === 'office' ? Math.max(1, Math.floor((r.w - 178) / 92)) : cols
  return { x: left + (i % perRow) * 92, y: top + Math.floor(i / perRow) * 64 }
}

class Scene {
  // host: an element to draw into. on: { openItem(id), openAgent(name), setMode(is3d), openThree() },
  // all optional; with openThree there is a button for the free-camera view.
  // is3d: start in the 3D view (the floor tilted back, everything on it standing) or the flat one.
  constructor(host, on = {}, is3d = false) {
    this.host = host
    this.on = on
    this.is3d = !!is3d
    this.doc = host.ownerDocument
    this.folders = new Map()   // item id -> { node, room }
    this.chars = new Map()     // room key -> { node, caption, bubble, home, busyUntil }
    this.said = new Map()      // item id -> key of the last thread entry seen
    this.isFirst = true
    this.timers = new Set()
    host.textContent = ''
    host.classList.add('ho-host')
    // frame: scaled to the space there is, and the eye of the 3D view. stage: the floor.
    this.frame = el(this.doc, 'div', 'ho-frame')
    this.stage = el(this.doc, 'div', 'ho-stage')
    for (const box of [this.frame, this.stage]) Object.assign(box.style, { width: `${STAGE.w}px`, height: `${STAGE.h}px` })
    this.clock = el(this.doc, 'div', 'ho-clock')
    this.toggle = el(this.doc, 'button', 'ho-toggle')
    this.toggle.addEventListener('click', () => {
      this.setMode(!this.is3d)
      if (this.on.setMode) this.on.setMode(this.is3d)
    })
    this.frame.append(this.stage, el(this.doc, 'div', 'ho-title', 'Huddle 辦公室'), this.clock, this.toggle)
    if (this.on.openThree) {
      const three = el(this.doc, 'button', 'ho-toggle ho-toggle-three', '自由視角')
      three.title = '切換成可以轉動、縮放的立體場景'
      three.addEventListener('click', () => this.on.openThree())
      this.frame.appendChild(three)
    }
    // One floor is shown at a time: this button goes to the other.
    this.floorButton = el(this.doc, 'button', 'ho-toggle ho-toggle-floor')
    this.floorButton.addEventListener('click', () => this.setFloor(3 - this.floor))
    this.frame.appendChild(this.floorButton)
    host.appendChild(this.frame)
    this.note = el(this.doc, 'div', 'ho-note')
    host.appendChild(this.note)
    // The watchdog's corner: a row in the bar over the rooms, between the title and the buttons.
    this.watch = el(this.doc, 'div', 'ho-watch ho-watch-bar')
    this.frame.appendChild(this.watch)
    // The inbox: at Intake's door, where a work item that is taken goes first.
    this.inbox = el(this.doc, 'div', 'ho-inbox')
    Object.assign(this.inbox.style, { left: `${ROOM.intake.x + ROOM.intake.w - 66}px`, top: `${ROOM.intake.y + 9}px` })
    this.stage.appendChild(this.inbox)
    for (const r of ROOMS) this.drawRoom(r)
    this.drawBreakRoom()
    this.drawMeetingRoom()
    this.drawLift()
    this.setFloor(1)
    this.setMode(this.is3d)
    // Agents with no work find something to do; anything they do ends the moment work arrives.
    this.load = {}
    this.lastWork = {}   // role -> number of the item it last wrote a thread entry for
    this.breakSpots = [null, null, null]
    this.greetUsers = { bear: null, duck: null }
    this.unread = []         // what a boss wrote on GitLab and I have not acknowledged
    this.presenting = { bear: null, duck: null }   // 'going' | 'there' | 'leaving' while a boss is at my desk with a note
    this.noteKey = ''
    this.talkUsers = []
    this.idleTimer = setInterval(() => this.idleTick(), 2500)
  }

  drawRoom(r) {
    const room = el(this.doc, 'div', `ho-room ho-room-${r.key}${floorOf(r) === 2 ? ' ho-f2' : ''}`)
    Object.assign(room.style, { left: `${r.x}px`, top: `${r.y}px`, width: `${r.w}px`, height: `${r.h}px` })
    room.style.setProperty('--ho-color', r.color)
    const label = el(this.doc, 'div', 'ho-room-name', r.name)
    // Walls, drawn only in the 3D view.
    room.append(el(this.doc, 'div', 'ho-wall ho-wall-back'), el(this.doc, 'div', 'ho-wall ho-wall-left'), el(this.doc, 'div', 'ho-wall ho-wall-right'), label)
    this.stage.appendChild(room)
    r.label = label
    if (!r.hasAgent) return
    const home = deskOf(r)
    const node = el(this.doc, 'div', `ho-char ho-role-${r.key} is-idle`)
    node.innerHTML = characterSvg(r.key, r.color)
    node.title = AGENT_NAME[r.key]
    node.addEventListener('click', () => this.on.openAgent && this.on.openAgent(AGENT_NAME[r.key]))
    place(node, home.x, home.y)
    const caption = el(this.doc, 'div', r.key === 'office' ? 'ho-caption ho-caption-left' : 'ho-caption')
    Object.assign(caption.style, r.key === 'office'
      ? { left: `${r.x + 8}px`, top: `${r.y + 142}px`, width: '160px' }
      : { left: `${r.x + 6}px`, top: `${r.y + 140}px`, width: `${r.w - 12}px` })
    const bubble = el(this.doc, 'div', 'ho-bubble')
    // The machine beside the agent: shown while a command of its own runs in the background.
    const machine = el(this.doc, 'div', 'ho-machine')
    machine.innerHTML = MACHINE_SVG
    place(machine, home.x + 82, home.y + 22)
    const san = el(this.doc, 'div', 'ho-san')
    node.appendChild(san)
    this.stage.append(caption, machine, node, bubble)
    this.chars.set(r.key, { key: r.key, node, caption, bubble, machine, san, home, busyUntil: 0, posture: 'idle' })
    this.showSan(this.chars.get(r.key))
    this.moveBubble(this.chars.get(r.key), home)
  }

  later(ms, fn) {
    const t = setTimeout(() => { this.timers.delete(t); fn() }, ms)
    this.timers.add(t)
  }

  // Shows one floor: what stands on the second floor carries the class ho-f2, everything else is
  // on the first (styles.css hides the floor that is not shown).
  setFloor(floor) {
    this.floor = floor === 2 ? 2 : 1
    this.host.classList.toggle('is-floor-2', this.floor === 2)
    // From downstairs the button says how many notes wait for me upstairs.
    const waiting = this.floor === 1 && this.unread && this.unread.length ? ` · 留言 ${this.unread.length}` : ''
    this.floorButton.textContent = FLOOR_NAME[3 - this.floor] + waiting
    this.floorButton.title = `現在是 ${FLOOR_NAME[this.floor]}，切換到 ${FLOOR_NAME[3 - this.floor]}`
  }

  setMode(is3d) {
    this.is3d = !!is3d
    this.host.classList.toggle('ho-3d', this.is3d)
    this.toggle.textContent = this.is3d ? '平面' : '立體'
    this.toggle.title = this.is3d ? '切換成平面圖' : '切換成立體'
    this.fit()
  }

  // Scales the fixed-size frame to the space it has. Tilted back, the floor takes less height and
  // leaves its upper part empty, so the 3D view is fitted to what shows and moved up by the rest.
  fit() {
    const w = this.host.clientWidth || STAGE.w
    const h = this.host.clientHeight || STAGE.h
    const shown = this.is3d ? STAGE_3D : { top: 0, h: STAGE.h }
    const k = Math.max(0.25, Math.min(w / STAGE.w, h / shown.h))
    // Room left over below a wide, low view goes partly above it, so it does not hang from the top.
    const spare = this.is3d ? Math.max(0, h - shown.h * k) * 0.35 : 0
    this.frame.style.transform = `translate(${Math.max(0, (w - STAGE.w * k) / 2)}px, ${spare - shown.top * k}px) scale(${k})`
  }

  update(model, nowMs = Date.now()) {
    this.note.textContent = model.error || (model.items.some(it => !it.isSession) ? '' : '目前沒有進行中的案件')
    this.note.style.display = this.note.textContent ? '' : 'none'
    this.clock.textContent = new Date(nowMs).toLocaleTimeString('zh-TW', { hour12: false })

    const byRoom = new Map(ROOMS.map(r => [r.key, []]))
    for (const it of model.items) if (byRoom.has(it.room)) byRoom.get(it.room).push(it)
    for (const r of ROOMS) r.label.textContent = r.isSocial ? r.name : `${r.name}（${byRoom.get(r.key).length}）`
    // How many folders lie in each room: an agent with one in its room is not free, running or not.
    this.load = Object.fromEntries(ROOMS.map(r => [r.key, byRoom.get(r.key).length]))

    // Folders: one per open item, on a slot of its room; a change of room is carried there.
    const seen = new Set()
    for (const r of ROOMS) {
      byRoom.get(r.key).forEach((it, i) => {
        seen.add(it.id)
        const slot = slotOf(r, i)
        let f = this.folders.get(it.id)
        if (!f) {
          const node = el(this.doc, 'div', `ho-folder is-new${floorOf(r) === 2 ? ' ho-f2' : ''}`)
          // A long reference is wider than a folder: the project goes small on a line
          // of its own, so the number is always readable.
          const lines = { proj: el(this.doc, 'div', 'ho-folder-proj'), num: el(this.doc, 'div', 'ho-folder-ref'), state: el(this.doc, 'div', 'ho-folder-state') }
          node.append(el(this.doc, 'div', 'ho-folder-tab'), lines.proj, lines.num, lines.state)
          node.addEventListener('click', () => this.on.openItem && this.on.openItem(it.id))
          place(node, slot.x, slot.y)
          this.stage.appendChild(node)
          f = { node, room: r.key, lines }
          this.folders.set(it.id, f)
          this.later(600, () => node.classList.remove('is-new'))
        } else if (f.room !== r.key) {
          this.carry(f, f.room, r.key, slot)
          f.room = r.key
        } else if (!f.node.classList.contains('is-carried')) {
          place(f.node, slot.x, slot.y)
        }
        f.node.style.setProperty('--ho-color', r.color)
        const text = folderText(it)
        f.lines.proj.textContent = text.proj
        f.lines.num.textContent = text.num
        f.lines.state.textContent = text.state
        f.node.title = text.title
        f.node.classList.toggle('is-live', !!it.live)
        f.node.classList.toggle('is-waiting-me', r.key === 'office')
      })
    }
    for (const [id, f] of this.folders) {
      if (seen.has(id)) continue
      this.folders.delete(id)
      this.said.delete(id)
      f.node.classList.add('is-gone')
      this.later(700, () => f.node.remove())
    }

    // The meeting room: whoever took part in the newest discussion sits at the table.
    this.seatTeam(model.items.find(it => it.isSession), model.team || null)
    this.isTeamLive = !!model.team
    this.meCaption.textContent = meText(this.load.office)
    // Something new waits for me: the Office Manager comes up and tells me, once it has heard out
    // whatever it is being told itself.
    const boss = this.chars.get('office')
    if (this.load.office < meNotice.told) meNotice.told = this.load.office
    if (shouldTell(this.load.office, meNotice.told) && (boss.meetingUntil || 0) <= nowMs) {
      meNotice.told = this.load.office
      this.recall(boss, true)
      this.tellMe(boss, tellText(this.load.office))
    }
    this.showNotes(model.bossNotes || [])
    fillWatch(this.doc, this.watch, model.watchdog || null, nowMs)
    fillInbox(this.doc, this.inbox, model.assigned || null, nowMs, this.on)

    // Characters: each agent takes the posture of what the mod says it is doing now.
    for (const [key, c] of this.chars) {
      const { it, more, bg } = workOf(model.items, key)
      const posture = postureOf(it && it.live)
      if (posture !== 'idle' || this.load[key]) this.recall(c)
      if (posture !== c.posture) {
        c.node.classList.remove(`is-${c.posture}`)
        c.node.classList.add(`is-${posture}`)
        c.posture = posture
      }
      c.node.classList.toggle('is-debugging', !!(it && it.live.isDebugging))
      c.caption.textContent = ''
      c.machine.classList.toggle('is-on', !!bg)
      if (bg) {
        // The bar fills towards the time the last run took; with nothing to go by it only moves.
        const part = bg.expected && bg.minutes != null ? Math.min(1, bg.minutes / bg.expected) : null
        c.machine.classList.toggle('is-unknown', part == null)
        c.machine.style.setProperty('--ho-part', part == null ? '1' : String(Math.max(0.04, part)))
        c.machine.title = [bg.num, bg.target, bg.minutes == null ? '' : `已 ${bg.minutes} 分鐘`, bg.expected ? `上次 ${bg.expected} 分鐘` : ''].filter(Boolean).join(' · ')
      }
      const text = captionOf(key, it, byRoom.get(key), more)
      if (text) {
        c.caption.append(el(this.doc, 'div', 'ho-caption-main', text.main))
        if (text.sub != null) c.caption.append(el(this.doc, 'div', 'ho-caption-sub', text.sub))
        c.caption.title = text.title
      }
    }

    // Speech: the newest thread entry of an item, said once by whoever wrote it.
    for (const it of model.items) {
      if (!it.said) continue
      const before = this.said.get(it.id)
      this.said.set(it.id, it.said.key)
      // Who dealt with which item last, for the small talk; known from the first reading on.
      const writer = this.chars.get(THREAD_ROLE[it.said.from])
      if (writer) this.lastWork[writer.key] = it.num
      if (this.isFirst || before === it.said.key) continue
      const c = this.chars.get(THREAD_ROLE[it.said.from])
      if (!c || !it.said.text) continue
      const text = clip(`${it.ref}：${it.said.text}`, 70)
      // An objection one agent raised to another is said to its face, in the lounge, once the
      // folder it sends back has been carried over. Anything else is said from the desk.
      const to = this.chars.get(THREAD_ROLE[it.said.to])
      if (it.said.kind === 'objection' && to && to !== c) this.later(2600, () => this.meet(c, to, text))
      else this.say(c, text, 7000)
    }
    this.isFirst = false
  }

  // Moves a folder from one room to a slot of another. The agent of the room it leaves walks it over
  // and comes back; a room without an agent (待交付, 暫停), or one whose agent is already out, lets it slide.
  // Shows a line over a character for a while. isChat: a sign of idle chatter, not words.
  say(c, text, ms, isChat = false) {
    c.bubble.textContent = text
    c.bubble.classList.toggle('is-chat', isChat)
    c.bubble.classList.add('is-shown')
    clearTimeout(c.bubbleTimer)
    c.bubbleTimer = setTimeout(() => c.bubble.classList.remove('is-shown'), ms)
  }

  // A character's bubble goes where the character stands: its anchor is the middle of the
  // character's top edge, and the style sheet sets it right over the head from there, in both views.
  moveBubble(c, pos) {
    Object.assign(c.bubble.style, { left: `${Math.max(116, Math.min(pos.x + 36, STAGE.w - 116))}px`, top: `${pos.y}px` })
  }

  // Two agents meet in the lounge. With `said` (a real thread entry) the first says it to the
  // second, and both stay long enough for it to be read even if work arrives meanwhile; without, it
  // is idle chatter and gives way to anything. Returns false when the lounge is taken.
  meet(a, b, said) {
    if (this.talkUsers.length) {
      if (!said) return false
      for (const c of [...this.talkUsers]) this.recall(c, true)
    }
    const pair = [a, b]
    const talk = said ? [] : smallTalk(pair.map(c => c.key), this.lastWork, new Date().getHours())
    const ms = said ? 9000 : 1300 + talk.length * 2900
    pair.forEach(c => this.recall(c, true))
    this.talkUsers = pair
    const tokens = pair.map((c, i) => {
      const token = (c.idleToken = (c.idleToken || 0) + 1)
      const spot = talkSpot(i)
      c.idling = true
      c.meetingUntil = said ? Date.now() + 7000 : 0
      c.node.classList.add('is-walking')
      place(c.node, spot.x, spot.y)
      this.moveBubble(c, spot)
      this.later(1100, () => { if (c.idleToken === token) c.node.classList.remove('is-walking') })
      this.later(1100 + ms, () => { if (c.idleToken === token) this.recall(c, true) })
      return token
    })
    const together = () => pair.every((c, i) => c.idleToken === tokens[i])
    if (said) {
      this.later(1200, () => { if (together()) this.say(a, said, 7500) })
      return true
    }
    talk.forEach(([who, text], i) => this.later(1300 + i * 2900, () => { if (together()) this.say(pair[who], text, 2600, true) }))
    return true
  }

  drawBreakRoom() {
    // The lounge is where the bosses sit downstairs (drawLift): a rug, and the sofa at its far end.
    const l = ROOM.lounge
    const rug = el(this.doc, 'div', 'ho-rug')
    Object.assign(rug.style, { left: `${l.x + 16}px`, top: `${l.y + 60}px`, width: `${l.w - 32}px`, height: '130px' })
    rug.style.setProperty('--ho-color', l.color)
    this.stage.appendChild(rug)
    // Wide enough for the two of them: the sofa of the offices upstairs, drawn wider.
    const sofa = el(this.doc, 'div', 'ho-furniture')
    sofa.innerHTML = sofaSvg(l.color).replace('width="120" height="66"', 'width="184" height="72" preserveAspectRatio="none"')
    place(sofa, l.x + 14, bossSpot.bear.y + 22)
    this.stage.appendChild(sofa)
    // The break room: the table two agents talk at, the coffee, a plant.
    const r = ROOM.break
    const table = el(this.doc, 'div', 'ho-furniture ho-table')
    table.innerHTML = TABLE_SVG
    place(table, r.x + 102, r.y + 204)
    this.stage.appendChild(table)
    for (const [svg, x, y, cls] of [[COFFEE_SVG, r.x + r.w - 78, r.y + 34, 'ho-coffee'], [PLANT_SVG, r.x + r.w - 136, r.y + 52, 'ho-plant']]) {
      const node = el(this.doc, 'div', `ho-furniture ${cls}`)
      node.innerHTML = svg
      place(node, x, y)
      this.stage.appendChild(node)
    }
  }

  // The meeting room: five chairs round a table, and a line that says whose discussion it was.
  drawMeetingRoom() {
    const r = ROOM.meeting
    for (const [x, y] of MEETING_SEATS) {
      const chair = el(this.doc, 'div', 'ho-furniture ho-chair ho-f2')
      chair.innerHTML = CHAIR_SVG
      // A little behind whoever sits on it, so the tilted view draws the sitter in front.
      place(chair, r.x + x - 16, r.y + y - 50)
      this.stage.appendChild(chair)
    }
    const table = el(this.doc, 'div', 'ho-furniture ho-meeting-table ho-f2')
    table.innerHTML = MEETING_TABLE_SVG
    place(table, r.x + 40, r.y + 84)
    this.meetingCaption = el(this.doc, 'div', 'ho-caption ho-meeting-caption ho-f2')
    Object.assign(this.meetingCaption.style, { left: `${r.x + 6}px`, top: `${r.y + 138}px`, width: `${r.w - 12}px` })
    // What one teammate tells another, over whoever says it.
    this.meetingTalk = { bubble: el(this.doc, 'div', 'ho-bubble ho-f2') }
    this.stage.append(table, this.meetingCaption, this.meetingTalk.bubble)
    this.teamNodes = []
    this.teamKey = null
    this.teamSaid = null
    // The council's office: every role of the roster at its own desk, its name under it.
    this.council = {}
    Object.entries(TEAM_ROLE).forEach(([role, info], i) => {
      const home = councilSpot(i)
      const node = el(this.doc, 'div', 'ho-char ho-council ho-f2 is-idle')
      node.innerHTML = characterSvg(null, info.color)
      node.title = info.name
      node.addEventListener('click', () => this.on.openItem && this.on.openItem(`team/roles/${role}`))
      place(node, home.x, home.y)
      const caption = el(this.doc, 'div', 'ho-caption ho-f2', info.name)
      Object.assign(caption.style, { left: `${home.x - 30}px`, top: `${ROOM.council.y + 140}px`, width: '132px' })
      // Its computer, on the desk beside it; it stays there when the role is at the meeting.
      const screen = el(this.doc, 'div', 'ho-furniture ho-front ho-f2')
      screen.innerHTML = monitorSvg(info.color)
      place(screen, home.x + 44, home.y + 62)
      this.stage.append(caption, screen, node)
      this.council[role] = { node, home, info, at: null, posture: 'idle' }
    })
  }

  // The lift, on both floors, with a line that says where the bosses are; a line in each boss's
  // office that says whether it is in; and the bosses themselves, on the floor each is on.
  drawLift() {
    this.liftSigns = []
    for (const r of [ROOM.lift, ROOM.lift2]) {
      const f2 = floorOf(r) === 2 ? ' ho-f2' : ''
      const door = el(this.doc, 'div', `ho-furniture ho-lift${f2}`)
      door.innerHTML = LIFT_SVG
      place(door, r.x + r.w / 2 - 42, r.y + 34)
      const sign = el(this.doc, 'div', `ho-caption${f2}`)
      Object.assign(sign.style, { left: `${r.x + 6}px`, top: `${r.y + 160}px`, width: `${r.w - 12}px` })
      this.stage.append(door, sign)
      this.liftSigns.push(sign)
    }
    // The bosses' offices upstairs: a rug, the desk the boss stands behind, and the rest along the walls.
    for (const [who, o] of Object.entries(BOSS_OFFICE)) {
      const r = ROOM[o.room]
      const mid = r.x + r.w / 2
      const flat = (cls, x, y, w, h) => {
        const n = el(this.doc, 'div', `${cls} ho-f2`)
        Object.assign(n.style, { left: `${x}px`, top: `${y}px`, width: `${w}px`, height: `${h}px` })
        n.style.setProperty('--ho-color', o.accent)
        this.stage.appendChild(n)
      }
      flat('ho-rug', mid - 170, r.y + 120, 340, 170)
      // The duck has a pond to float on.
      if (who === 'duck') flat('ho-pond', r.x + 26, r.y + 200, 136, 72)
      const things = [
        [SHELF_SVG, r.x + 36, r.y + 30, ''], [mottoSvg(o), mid - 60, r.y + 32, ''], [PLANT_SVG, r.x + r.w - 76, r.y + 44, ''],
        [sofaSvg(r.color), r.x + r.w - 170, r.y + 170, ''], [execDeskSvg(o), mid - 85, r.y + 172, ' ho-front'],
      ]
      if (who === 'bear') things.push([TROPHY_SVG, r.x + 60, r.y + 176, ''], [FRIDGE_SVG, r.x + 338, r.y + 24, ''], [SNACK_SVG, r.x + 386, r.y + 38, ''])
      for (const [svg, x, y, cls] of things) {
        const n = el(this.doc, 'div', `ho-furniture${cls} ho-f2`)
        n.innerHTML = svg
        place(n, x, y)
        this.stage.appendChild(n)
      }
    }
    // My cubicle: me at my desk, my computer on it.
    const me = el(this.doc, 'div', 'ho-char ho-me ho-f2 is-idle')
    me.innerHTML = CHARACTERS.me.svg
    me.title = ME.name
    place(me, meSpot.x, meSpot.y)
    const screen = el(this.doc, 'div', 'ho-furniture ho-front ho-f2')
    screen.innerHTML = monitorSvg(ME.color)
    place(screen, meSpot.x - 26, meSpot.y + 62)
    this.meCaption = el(this.doc, 'div', 'ho-caption ho-f2')
    Object.assign(this.meCaption.style, { left: `${ROOM.myRoom.x + 6}px`, top: `${ROOM.myRoom.y + 140}px`, width: `${ROOM.myRoom.w - 12}px` })
    // The notes that wait for me, under my desk.
    this.noteCards = el(this.doc, 'div', 'ho-note-cards ho-f2')
    Object.assign(this.noteCards.style, { left: `${ROOM.myRoom.x + 6}px`, top: `${ROOM.myRoom.y + 250}px`, width: `${ROOM.myRoom.w - 12}px` })
    this.stage.append(this.meCaption, screen, me, this.noteCards)
    this.bosses = {}
    for (const [who, svg, r] of [['bear', CHARACTERS.bear.svg, ROOM.bearRoom], ['duck', CHARACTERS.duck.svg, ROOM.duckRoom]]) {
      const floor = bossAt[who].floor
      const node = el(this.doc, 'div', `ho-furniture ho-boss ho-${who}${floor === 2 ? ' ho-f2' : ''}`)
      node.innerHTML = svg
      place(node, bossHome[floor][who].x, bossHome[floor][who].y)
      const sign = el(this.doc, 'div', 'ho-caption ho-f2')
      Object.assign(sign.style, { left: `${r.x + 6}px`, top: `${r.y + 262}px`, width: `${r.w - 12}px` })
      this.stage.append(node, sign)
      // What it answers to a greeting, over it.
      const bubble = el(this.doc, 'div', 'ho-bubble')
      this.stage.appendChild(bubble)
      this.bosses[who] = { node, sign, bubble, isMoving: false }
    }
    this.showBosses()
  }

  showBosses() {
    const text = Object.keys(BOSS).map(who => `${BOSS[who].name} ${bossAt[who].floor}F`).join(' · ')
    for (const sign of this.liftSigns) sign.textContent = text
    for (const who of Object.keys(BOSS)) this.bosses[who].sign.textContent = bossAt[who].floor === 2 ? '在辦公室' : '到 1F 巡視了'
  }

  // A boss on the first floor and standing still: one that can be greeted.
  bossHere(who) { return bossAt[who].floor === 1 && !this.bosses[who].isMoving }

  // Each boss changes floor when bossFloorWanted says so, unless somebody is greeting it.
  bossTick(now) {
    const isSanLow = [...this.chars.keys()].some(key => sanOf(key) <= SAN.low)
    for (const who of Object.keys(BOSS)) {
      const at = bossAt[who]
      if (this.bosses[who].isMoving || this.greetUsers[who] || this.presenting[who]) continue
      if (!at.nextAt) at.nextAt = now + between(BOSS_STAY_MS)
      const to = bossFloorWanted(who, at.floor, { isTeamLive: !!this.isTeamLive, isSanLow, isDue: now >= at.nextAt })
      if (to !== at.floor) this.rideBoss(who, to)
    }
  }

  // To the lift, out of sight while it rides, then from the lift to its place on the other floor.
  rideBoss(who, to) {
    const boss = this.bosses[who]
    const at = bossAt[who]
    boss.isMoving = true
    at.nextAt = Date.now() + BOSS_WALK_MS * 2 + between(BOSS_STAY_MS)
    boss.node.classList.add('is-walking')
    place(boss.node, liftSpot.x, liftSpot.y)
    this.later(BOSS_WALK_MS, () => boss.node.classList.add('is-riding'))
    this.later(BOSS_WALK_MS + 500, () => {
      at.floor = to
      boss.node.classList.toggle('ho-f2', to === 2)
      boss.node.classList.remove('is-riding')
      this.showBosses()
    })
    this.later(BOSS_WALK_MS + 900, () => place(boss.node, bossHome[to][who].x, bossHome[to][who].y))
    this.later(BOSS_WALK_MS * 2 + 900, () => {
      boss.node.classList.remove('is-walking')
      boss.isMoving = false
    })
  }

  // Who sits at the table: the agent team at work now (`team`, from readTeamLive), and nobody
  // otherwise. A teammate whose role is one of the roster's is that role's own character, come
  // over from its desk in the council's office; anybody else is drawn at the table for the time
  // being. Each takes the posture of what it is doing, one that waits for a message dozes, and a
  // message from one to another is shown over the one who sent it. `latest` (the newest
  // discussion, an item of readTeam, or undefined) is only named in the room's line.
  seatTeam(latest, team) {
    const { table: seats, desks } = teamPlaces(team)
    const key = `${team ? `live|${team.id}` : ''}|${seats.map(m => `${m.name}:${m.role}`).join(',')}`
    const r = ROOM.meeting
    if (key !== this.teamKey) {
      this.teamKey = key
      for (const n of this.teamNodes) {
        if (!n.own) { n.node.remove(); continue }
        // Back to its desk.
        n.own.at = null
        n.node.classList.remove(`is-${n.posture}`)
        n.node.classList.add('is-idle')
        n.node.title = n.own.info.name
        place(n.node, n.own.home.x, n.own.home.y)
      }
      this.teamNodes = []
      // Messages sent before the team was first seen are not said again.
      this.teamSaid = team && team.said ? team.said.key : null
      seatsOf(seats.length).forEach((at, i) => {
        const m = seats[i]
        const own = this.council[m.role] && this.council[m.role].at == null ? this.council[m.role] : null
        let node = own && own.node
        if (!node) {
          node = el(this.doc, 'div', 'ho-char ho-seat ho-f2 is-idle')
          node.innerHTML = characterSvg(null, (TEAM_ROLE[m.role] || TEAM_OTHER).color)
          // The role's note, when the role is one of the roster's; anybody else has none to open.
          if (TEAM_ROLE[m.role]) node.addEventListener('click', () => this.on.openItem && this.on.openItem(`team/roles/${m.role}`))
          this.stage.appendChild(node)
        } else own.at = at
        const [x, y] = MEETING_SEATS[at]
        // Smaller than an agent, and scaled from the feet so it stays on its chair in both views.
        node.style.transform = `translate(${r.x + x - 36}px, ${r.y + y - 96}px) rotateX(var(--ho-up, 0deg)) scale(0.55)`
        this.teamNodes.push({ node, own, name: m.name, at, posture: 'idle' })
      })
    }
    this.meetingCaption.textContent = team ? `討論中：${team.topic || `${seats.length} 位隊友`}` : latest ? `上一場：${latest.title}` : '還沒有團隊討論'
    this.meetingCaption.classList.toggle('is-live', !!team)
    this.teamNodes.forEach((n, i) => {
      const m = seats[i]
      // A teammate between two turns waits for a message.
      const posture = m.status === 'idle' ? 'waiting' : postureOf({ status: 'working', action: m.action })
      if (posture !== n.posture) {
        n.node.classList.remove(`is-${n.posture}`)
        n.node.classList.add(`is-${posture}`)
        n.posture = posture
      }
      n.node.title = teammateLine(m)
    })
    // A role that works at its desk stays there, in the posture of what its teammates do.
    for (const [role, own] of Object.entries(this.council)) {
      if (!own.info.atDesk) continue
      const mine = desks[role] || []
      const posture = deskPosture(mine)
      if (posture !== own.posture) {
        own.node.classList.remove(`is-${own.posture}`)
        own.node.classList.add(`is-${posture}`)
        own.posture = posture
      }
      own.node.title = mine.length ? mine.map(teammateLine).join('\n') : own.info.name
    }
    if (!team || !team.said || team.said.key === this.teamSaid) return
    this.teamSaid = team.said.key
    // Over whoever said it; the lead has no chair, so its words come from over the table.
    const from = this.teamNodes.find(n => n.name === team.said.from)
    const [x, y] = from ? MEETING_SEATS[from.at] : [98, 100]
    // From its desk, when it is one who works there.
    const desk = Object.keys(desks).find(role => desks[role].some(m => m.name === team.said.from))
    this.moveBubble(this.meetingTalk, desk ? { x: this.council[desk].home.x, y: this.council[desk].home.y - 26 } : { x: r.x + x - 36, y: r.y + y - 70 })
    this.say(this.meetingTalk, clip(`${team.said.from} → ${team.said.to}：${team.said.text}`, 80), 8000)
  }

  // Gives each agent with nothing to do, now and then, something of its own to do. Nothing to do
  // means no folder in its room at all: an item that waits there for its next step, or a decision
  // that waits for me at the Office Manager, keeps the agent at its desk even while nothing runs.
  idleTick() {
    const now = Date.now()
    // Work wears the SAN down. Low, and the agent goes to the duck at its first free moment; gone,
    // and it goes now, whatever it is doing. It stays there until the SAN is back.
    const ms = Math.min(10000, now - (this.sanAt || now))
    this.sanAt = now
    this.bossTick(now)
    for (const [key, c] of this.chars) {
      sanity[key] = sanAfter(sanOf(key), c.posture, c.node.classList.contains('is-debugging'), ms)
      this.showSan(c)
      const san = sanOf(key)
      // The duck may be upstairs: it comes down for a low SAN (bossTick), and the agent goes once it is there.
      if (san > SAN.low || c.idling || this.greetUsers.duck || now < c.busyUntil || !this.bossHere('duck')) continue
      if (san > 0 && isWearing(c.posture)) continue
      this.greet(c, 'duck', true)
    }
    for (const [key, c] of this.chars) {
      if (c.posture !== 'idle' || c.idling || now < c.busyUntil || now < (c.nextIdleAt || 0)) continue
      if (this.load[key]) continue
      if (Math.random() < 0.5) continue   // not everybody at once
      const free = this.breakSpots.indexOf(null)
      // Somebody else with nothing to do, to talk to in the lounge.
      const others = this.talkUsers.length ? [] : [...this.chars].filter(([k, o]) => o !== c && o.posture === 'idle' && !o.idling && now >= o.busyUntil && !this.load[k]).map(([, o]) => o)
      const bosses = Object.keys(this.greetUsers).filter(k => !this.greetUsers[k] && this.bossHere(k))
      const choices = IDLE.filter(a => (a.name === 'chat' ? others.length : a.name === 'greet' ? bosses.length : !a.away || free >= 0))
      let pick = Math.random() * choices.reduce((n, a) => n + a.weight, 0)
      const act = choices.find(a => (pick -= a.weight) < 0) || choices[0]
      if (act.name === 'chat') {
        this.meet(c, others[Math.floor(Math.random() * others.length)])
        continue
      }
      if (act.name === 'greet') {
        this.greet(c, pickOne(bosses), false, between(act.ms))
        continue
      }
      const ms = between(act.ms)
      const token = (c.idleToken = (c.idleToken || 0) + 1)
      const still = () => c.idleToken === token
      c.idling = true
      const done = () => {
        if (!still()) return
        c.idling = false
        c.nextIdleAt = Date.now() + between([6000, 16000])
      }
      if (!act.away) {
        c.node.classList.add(`is-idle-${act.name}`)
        this.later(ms, () => { if (still()) { c.node.classList.remove(`is-idle-${act.name}`); done() } })
        continue
      }
      // Off to the break room: walk there, drink something, walk back.
      const spot = breakSpot(free)
      this.breakSpots[free] = c
      c.node.classList.add('is-walking')
      place(c.node, spot.x, spot.y)
      this.later(1100, () => { if (still()) { c.node.classList.remove('is-walking'); c.node.classList.add('is-idle-sip') } })
      this.later(1100 + ms, () => {
        if (!still()) return
        c.node.classList.remove('is-idle-sip')
        c.node.classList.add('is-walking')
        this.breakSpots[free] = null
        place(c.node, c.home.x, c.home.y)
      })
      this.later(2200 + ms, () => { if (still()) { c.node.classList.remove('is-walking'); done() } })
    }
  }

  // The notes I have not acknowledged: a card for each in my cubicle, under my desk, with a button
  // that acknowledges it; and whoever wrote one comes to stand before my desk with it, and stays
  // until I have acknowledged all of its notes.
  showNotes(notes) {
    this.unread = unreadNotes(notes, noteAcks)
    const key = this.unread.map(n => n.key).join('|')
    if (key !== this.noteKey) {
      this.noteKey = key
      this.noteCards.textContent = ''
      for (const n of this.unread.slice(0, NOTES_SHOWN)) {
        const card = el(this.doc, 'div', 'ho-note-card')
        const text = el(this.doc, 'div', 'ho-note-text', clip(n.text, 44))
        text.title = n.text
        const ok = el(this.doc, 'button', 'ho-note-ok', '確認')
        ok.title = '我看到了：這則留言不再顯示'
        ok.addEventListener('click', e => {
          e.stopPropagation()
          noteAcks.add(n.key)
          if (this.on.ackNote) this.on.ackNote(n.key)
          this.showNotes(notes)
        })
        card.append(el(this.doc, 'div', 'ho-note-who', `${BOSS[n.who].name} · ${n.ref}`), text, ok)
        if (n.url && this.on.openUrl) text.addEventListener('click', () => this.on.openUrl(n.url))
        this.noteCards.appendChild(card)
      }
      if (this.unread.length > NOTES_SHOWN) this.noteCards.appendChild(el(this.doc, 'div', 'ho-note-more', `還有 ${this.unread.length - NOTES_SHOWN} 則`))
      this.setFloor(this.floor)
    }
    for (const who of Object.keys(BOSS)) {
      const mine = this.unread.filter(n => n.who === who)
      const boss = this.bosses[who]
      if (mine.length && !this.presenting[who] && !boss.isMoving && !this.greetUsers[who]) this.present(who)
      if (!mine.length && this.presenting[who] === 'there') this.dismiss(who)
      if (mine.length && this.presenting[who] === 'there') {
        // The oldest note it still has for me, over it for as long as it stands there.
        clearTimeout(boss.bubbleTimer)
        boss.bubble.textContent = noteText(mine[0]) + (mine.length > 1 ? `（共 ${mine.length} 則）` : '')
        boss.bubble.classList.remove('is-chat')
        boss.bubble.classList.add('is-shown', 'ho-f2')
        this.moveBubble(boss, { x: noteSpot[who].x - 4, y: noteSpot[who].y - 8 })
        boss.node.title = `${BOSS[who].name} 的留言\n${mine.map(n => `${n.ref}：${n.text}`).join('\n')}`
      }
    }
  }

  // A boss comes to my desk with its note: from downstairs by the lift, else straight from its office.
  present(who) {
    const boss = this.bosses[who]
    const at = bossAt[who]
    this.presenting[who] = 'going'
    boss.isMoving = true
    boss.node.classList.add('is-walking')
    const arrive = () => {
      place(boss.node, noteSpot[who].x, noteSpot[who].y)
      this.later(BOSS_WALK_MS, () => {
        boss.node.classList.remove('is-walking')
        this.presenting[who] = 'there'
      })
    }
    if (at.floor === 2) return arrive()
    place(boss.node, liftSpot.x, liftSpot.y)
    this.later(BOSS_WALK_MS, () => boss.node.classList.add('is-riding'))
    this.later(BOSS_WALK_MS + 500, () => {
      at.floor = 2
      boss.node.classList.add('ho-f2')
      boss.node.classList.remove('is-riding')
      this.showBosses()
      arrive()
    })
  }

  // All of its notes are acknowledged: back to its office, on this floor.
  dismiss(who) {
    const boss = this.bosses[who]
    this.presenting[who] = 'leaving'
    boss.bubble.classList.remove('is-shown')
    boss.node.title = ''
    boss.node.classList.add('is-walking')
    place(boss.node, bossHome[2][who].x, bossHome[2][who].y)
    this.later(BOSS_WALK_MS, () => {
      boss.node.classList.remove('is-walking')
      boss.isMoving = false
      this.presenting[who] = null
      bossAt[who].nextAt = Date.now() + between(BOSS_STAY_MS)
    })
  }

  // The Office Manager goes up to my cubicle: to the lift, out of sight while it rides, to my desk
  // on the second floor, the words, and the same way back. Nothing else moves it meanwhile.
  tellMe(c, text) {
    const token = (c.idleToken = (c.idleToken || 0) + 1)
    const still = () => c.idleToken === token
    const lift = { x: liftSpot.x - 4, y: liftSpot.y - 16 }
    const toFloor = isUp => {
      c.node.classList.toggle('ho-f2', isUp)
      c.bubble.classList.toggle('ho-f2', isUp)
      c.node.classList.remove('is-riding')
    }
    c.idling = true
    c.meetingUntil = Date.now() + 9600
    c.node.classList.add('is-walking')
    place(c.node, lift.x, lift.y)
    this.later(1100, () => { if (still()) c.node.classList.add('is-riding') })
    this.later(1500, () => {
      if (!still()) return
      toFloor(true)
      place(c.node, meVisitSpot.x, meVisitSpot.y)
      this.moveBubble(c, meVisitSpot)
    })
    this.later(2700, () => {
      if (!still()) return
      c.node.classList.remove('is-walking')
      this.say(c, text, 3800)
    })
    this.later(6800, () => {
      if (!still()) return
      c.node.classList.add('is-walking')
      place(c.node, lift.x, lift.y)
    })
    this.later(7900, () => { if (still()) c.node.classList.add('is-riding') })
    this.later(8300, () => {
      if (!still()) return
      toFloor(false)
      place(c.node, c.home.x, c.home.y)
      this.moveBubble(c, c.home)
    })
    this.later(9500, () => {
      if (!still()) return
      c.node.classList.remove('is-walking')
      c.idling = false
      c.meetingUntil = 0
    })
  }

  showSan(c) {
    const san = Math.round(sanOf(c.key))
    c.san.textContent = `SAN ${san}`
    c.san.classList.toggle('is-low', san <= SAN.low)
  }

  // Off to a boss: walk there, greet with a word for it, walk back. A greeting to the duck brings the SAN
  // back. isNeeded: the SAN is low, so the agent stays until it is full and work that arrives waits.
  greet(c, who, isNeeded, ms = 0) {
    const token = (c.idleToken = (c.idleToken || 0) + 1)
    const still = () => c.idleToken === token
    const stay = isNeeded ? Math.max(3000, ((SAN.max - sanOf(c.key)) / SAN.perSecondGreeting) * 1000 + 600) : ms
    const cls = who === 'bear' ? 'is-idle-greet-r' : 'is-idle-greet'
    const spot = greetSpot[who]
    c.idling = true
    this.greetUsers[who] = c
    if (isNeeded) c.meetingUntil = Date.now() + 1100 + stay
    c.node.classList.add('is-walking')
    place(c.node, spot.x, spot.y)
    this.moveBubble(c, spot)
    this.later(1100, () => {
      if (!still()) return
      c.node.classList.remove('is-walking')
      c.node.classList.add(cls)
      this.say(c, isNeeded ? sanTalk() : greetTalk(who), 2600, true)
      // The boss answers, with a nod.
      this.later(1300, () => {
        if (!still()) return
        const boss = this.bosses[who]
        this.moveBubble(boss, { x: bossSpot[who].x - 4, y: bossSpot[who].y - 8 })
        boss.bubble.classList.remove('ho-f2')
        this.say(boss, replyTalk(who, isNeeded), 2600, true)
        boss.node.classList.add('is-replying')
        this.later(2600, () => boss.node.classList.remove('is-replying'))
      })
    })
    if (who === 'duck') {
      for (let at = 1500; at < 1100 + stay; at += 400) {
        this.later(at, () => { if (still()) { addSan(c.key, SAN.perSecondGreeting * 0.4); this.showSan(c) } })
      }
    }
    this.later(1100 + stay, () => {
      if (!still()) return
      c.node.classList.remove(cls)
      c.node.classList.add('is-walking')
      this.greetUsers[who] = null
      c.meetingUntil = 0
      this.moveBubble(c, c.home)
      place(c.node, c.home.x, c.home.y)
    })
    this.later(2200 + stay, () => {
      if (!still()) return
      c.node.classList.remove('is-walking')
      c.idling = false
      c.nextIdleAt = Date.now() + between([6000, 16000])
    })
  }

  // Work has come, or a folder has to be carried: whatever the agent was doing with its free time
  // ends and it is back at its desk.
  // An agent that is being told something real (meet with `said`) hears it out first, unless forced.
  recall(c, force = false) {
    if (!c.idling) return
    if (!force && (c.meetingUntil || 0) > Date.now()) return
    c.idleToken = (c.idleToken || 0) + 1
    c.idling = false
    c.meetingUntil = 0
    c.nextIdleAt = Date.now() + between([8000, 16000])
    c.node.classList.remove('is-walking', 'is-riding', 'ho-f2', ...IDLE_CLASSES)
    c.bubble.classList.remove('ho-f2')
    const spot = this.breakSpots.indexOf(c)
    if (spot >= 0) this.breakSpots[spot] = null
    for (const who of Object.keys(this.greetUsers)) if (this.greetUsers[who] === c) this.greetUsers[who] = null
    place(c.node, c.home.x, c.home.y)
    this.moveBubble(c, c.home)
    if (c.bubble.classList.contains('is-chat')) c.bubble.classList.remove('is-shown')
    // Nobody is left talking to an empty chair.
    if (this.talkUsers.includes(c)) {
      const rest = this.talkUsers.filter(o => o !== c)
      this.talkUsers = []
      for (const o of rest) this.recall(o, true)
    }
  }

  carry(folder, from, to, slot) {
    const c = this.chars.get(from)
    if (c) this.recall(c)
    const now = Date.now()
    // Sent back for rework: from a checker, or from READY, to the Builder. A G1 approval is not one.
    folder.node.classList.toggle('is-returned', to === 'builder' && ['tester', 'security', 'reviewer', 'ready'].includes(from))
    // A folder moved again before the last walk ended belongs to the newer move only.
    const trip = (folder.trip = (folder.trip || 0) + 1)
    // An agent that is away at the duck for its SAN does not carry: the folder goes by itself.
    if (!c || c.busyUntil > now || c.idling) {
      folder.node.classList.remove('is-carried')
      place(folder.node, slot.x, slot.y)
      return
    }
    c.busyUntil = now + 2300
    folder.node.classList.add('is-carried')
    c.node.classList.add('is-walking')
    // Pick it up at the desk, then walk: the folder rides just in front of the character.
    place(folder.node, c.home.x - 6, c.home.y + 52)
    this.later(260, () => {
      place(c.node, slot.x + 4, slot.y - 62)
      if (folder.trip === trip) place(folder.node, slot.x, slot.y)
    })
    this.later(1300, () => {
      if (folder.trip === trip) folder.node.classList.remove('is-carried')
      place(c.node, c.home.x, c.home.y)
    })
    this.later(2300, () => c.node.classList.remove('is-walking'))
  }

  destroy() {
    clearInterval(this.idleTimer)
    for (const t of this.timers) clearTimeout(t)
    for (const c of [...this.chars.values(), ...Object.values(this.bosses)]) clearTimeout(c.bubbleTimer)
    clearTimeout(this.meetingTalk.bubbleTimer)
    this.timers.clear()
    this.host.textContent = ''
    this.host.classList.remove('ho-host')
  }
}

// ---------------------------------------------------------------------------------------------
// Obsidian

if (obsidian) {
  const { Plugin, ItemView, PluginSettingTab, Setting, Notice } = obsidian

  class OfficeView extends ItemView {
    constructor(leaf, plugin) {
      super(leaf)
      this.plugin = plugin
    }
    getViewType() { return VIEW }
    getDisplayText() { return 'Huddle 辦公室' }
    getIcon() { return 'users' }

    async onOpen() {
      this.mount()
      this.resize = new ResizeObserver(() => this.scene && this.scene.fit())
      this.resize.observe(this.contentEl)
      this.registerInterval(window.setInterval(() => this.tick(), POLL_MS))
    }

    // Draws the view the settings name, in place of the one that is there. The free-camera view
    // needs its two files; when they cannot be loaded it says so and the tilted view stays.
    mount() {
      const { plugin } = this
      const { settings } = plugin
      const save = change => {
        Object.assign(settings, change)
        plugin.saveData(settings)
      }
      const on = {
        // A discussion of the meeting room is its note; a work item is its page.
        openItem: id => plugin.openNote(f => (id.startsWith('team/') ? f.path === `${id}.md` : f.path.startsWith(`work/${id}`))),
        openAgent: name => plugin.openNote(f => f.path === `offices/${name}/${name}.md`),
        setMode: is3d => save({ is3d }),
        openThree: () => { save({ isThree: true }); this.mount() },
        leave: is3d => { save({ isThree: false, is3d }); this.mount() },
        // A note I acknowledged stays acknowledged: kept with the plugin's own settings.
        ackNote: key => save({ ackedNotes: [...new Set([...(settings.ackedNotes || []), key])].slice(-300) }),
        openUrl: url => { if (/^https:\/\//.test(url)) window.open(url) },
      }
      if (this.scene) this.scene.destroy()
      this.scene = null
      if (settings.isThree) {
        try {
          const three = plugin.loadThree()
          this.scene = new three.view.ThreeScene(this.contentEl, on, { THREE: three.THREE, api })
        } catch (e) {
          console.error('Huddle office: the free-camera view could not start', e)
          new Notice(`Huddle 辦公室：自由視角無法啟動（${e.message}）`)
          this.contentEl.textContent = ''
          save({ isThree: false })
        }
      }
      if (!this.scene) this.scene = new Scene(this.contentEl, on, settings.is3d)
      this.tick()
    }

    // Nothing is read while the view is out of sight.
    tick() {
      if (!this.scene || !this.contentEl.isConnected || this.contentEl.offsetParent === null) return
      const root = this.plugin.settings.officeRoot
      const model = root ? readOffice(root) : { items: [], error: '請到設定 → Huddle office 填入 office 資料夾的路徑' }
      model.bossNotes = root ? readBossNotes(root) : []
      model.assigned = root ? readAssigned(root, model.taken) : null
      const watchHome = watchdogHome()
      model.watchdog = watchHome ? readWatchdog(watchHome) : null
      model.items.push(...readTeam(this.plugin.app.vault.adapter.getBasePath()))
      // Where the team-live mod writes: the home folder's .claude, as Claude Code itself finds it.
      const home = process.env.USERPROFILE || process.env.HOME
      model.team = home ? readTeamLive(path.join(home, '.claude', 'team-live')) : null
      // The command that tries the Office Manager's trip up to me: a pretended decision, for a while.
      if (Date.now() < (this.plugin.demoUntil || 0)) model.items.push(demoItem())
      this.scene.update(model)
    }

    async onClose() {
      if (this.resize) this.resize.disconnect()
      if (this.scene) this.scene.destroy()
      this.scene = null
    }
  }

  class OfficeSettings extends PluginSettingTab {
    constructor(app, plugin) {
      super(app, plugin)
      this.plugin = plugin
    }
    display() {
      this.containerEl.empty()
      new Setting(this.containerEl)
        .setName('Office 資料夾')
        .setDesc('Huddle 的 office 資料夾完整路徑，例如 C:\\Users\\me\\Supervisor-Agent\\office。只讀取，不寫入。')
        .addText(t => t.setPlaceholder('C:\\...\\office').setValue(this.plugin.settings.officeRoot).onChange(async v => {
          this.plugin.settings.officeRoot = v.trim()
          await this.plugin.saveData(this.plugin.settings)
        }))
    }
  }

  module.exports = class HuddleOffice extends Plugin {
    async onload() {
      this.settings = Object.assign({ officeRoot: '', is3d: true, isThree: false, ackedNotes: [] }, await this.loadData())
      for (const key of this.settings.ackedNotes || []) noteAcks.add(key)
      this.loadCharacters()
      this.registerView(VIEW, leaf => new OfficeView(leaf, this))
      this.addRibbonIcon('users', 'Huddle 辦公室', () => this.open())
      this.addCommand({ id: 'open', name: '開啟辦公室', callback: () => this.open() })
      this.addCommand({
        id: 'try-tell-me',
        name: '測試：假裝有一件案件等我裁決（Office Manager 會上樓通知）',
        callback: async () => {
          await this.open()
          this.demoUntil = Date.now() + DEMO_MS
          new Notice(`測試案件會出現 ${DEMO_MS / 1000} 秒，不會寫入任何檔案。切到 2F 可以看到 Office Manager 上樓。`)
        },
      })
      this.addSettingTab(new OfficeSettings(this.app, this))
    }

    async open() {
      const { workspace } = this.app
      const leaf = workspace.getLeavesOfType(VIEW)[0] || workspace.getLeaf('tab')
      await leaf.setViewState({ type: VIEW, active: true })
      workspace.revealLeaf(leaf)
    }

    // three.js and the view drawn with it, read from the plugin's own folder the first time the
    // free-camera view is opened and kept from then on. Throws when a file is missing.
    loadThree() {
      if (this.three) return this.three
      const dir = path.join(this.app.vault.adapter.getBasePath(), this.manifest.dir)
      const load = name => {
        const file = path.join(dir, name)
        if (!fs.existsSync(file)) throw new Error(`缺少 ${name}，請重跑 install-obsidian-plugin.ps1`)
        const m = { exports: {} }
        new Function('module', 'exports', fs.readFileSync(file, 'utf8'))(m, m.exports)
        return m.exports
      }
      return (this.three = { THREE: load('three.lib.js'), view: load('three-view.js') })
    }

    // My own characters, when the plugin's folder has a characters.js. A file that does not load is
    // said once and the plain figures stay.
    loadCharacters() {
      const file = path.join(this.app.vault.adapter.getBasePath(), this.manifest.dir, 'characters.js')
      if (!fs.existsSync(file)) return
      try {
        readCharacters(file)
      } catch (e) {
        new Notice(`characters.js 讀不進來，改用預設造型：${e.message}`)
      }
    }

    // Opens the first note the test accepts, in a new tab so the office stays open.
    openNote(test) {
      const file = this.app.vault.getMarkdownFiles().find(test)
      if (file) this.app.workspace.getLeaf('tab').openFile(file)
    }
  }
}

// Outside Obsidian (tests, the previews): the characters.js beside this file, if there is one.
if (!obsidian && typeof __dirname === 'string' && fs.existsSync(path.join(__dirname, 'characters.js'))) readCharacters(path.join(__dirname, 'characters.js'))

const api = { Scene, CHARACTERS, useCharacters, smallTalk, greetTalk, replyTalk, sanTalk, readBossNotes, readWatchdog, watchdogHome, watchLine, fillWatch, readAssigned, fillInbox, VERDICT, workItemId, teamPlaces, teammateLine, deskPosture, unreadNotes, noteAcks, noteText, noteSpot, NOTES_SHOWN, breakSpot, talkSpot, bossSpot, greetSpot, bossHome, liftSpot, councilSpot, meSpot, meText, ME, meNotice, shouldTell, tellText, meVisitSpot, demoItem, bossAt, bossFloorWanted, BOSS_STAY_MS, floorOf, FLOOR_NAME, BOSS, SAN, sanity, sanOf, sanAfter, addSan, readOffice, readTeam, readTeamLive, frontMatter, lineupOf, seatsOf, TEAM_ROLE, TEAM_OTHER, roomOf, liveOf, postureOf, workOf, captionOf, folderText, clip, lastThreadEntry, lastEventOf, lastTestMinutes, ROOMS, STAGE, AGENT_NAME, THREAD_ROLE }
if (obsidian) Object.assign(module.exports, { __huddle: api })
else if (typeof module !== 'undefined') module.exports = api
