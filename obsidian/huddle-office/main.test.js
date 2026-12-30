// node --test obsidian/huddle-office/main.test.js   (run by tests/obsidian-plugin.Tests.ps1)
'use strict'
const test = require('node:test')
const assert = require('node:assert/strict')
const fs = require('node:fs')
const os = require('node:os')
const path = require('node:path')
const { readOffice, readTeam, readTeamLive, frontMatter, lineupOf, seatsOf, folderText, roomOf, liveOf, postureOf, workOf, captionOf, lastThreadEntry, lastTestMinutes, smallTalk, greetTalk, sanTalk, bossSpot, greetSpot, BOSS, SAN, sanAfter, ROOMS, STAGE, floorOf, FLOOR_NAME, bossHome, liftSpot, bossFloorWanted, BOSS_STAY_MS, councilSpot, TEAM_ROLE, meSpot, meText, shouldTell, tellText, meVisitSpot, demoItem, talkSpot, breakSpot, replyTalk, readBossNotes, unreadNotes, noteText, noteSpot, readWatchdog, watchdogHome, watchLine, readAssigned, fillInbox, VERDICT, workItemId, teamPlaces, deskPosture, teammateLine } = require('./main.js')

const NOW = Date.parse('2026-12-18T08:00:00.000Z')
const live = o => JSON.stringify({ role: 'builder', status: 'working', action: '寫程式', target: 'src/a.ts', isDebugging: false, since: '2026-12-18T07:53:20.000Z', beat: '2026-12-18T07:59:50.000Z', ...o })

function office(items) {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'huddle-office-'))
  for (const [id, files] of Object.entries(items)) {
    const dir = path.join(root, 'work', id)
    fs.mkdirSync(dir, { recursive: true })
    for (const [name, text] of Object.entries(files)) fs.writeFileSync(path.join(dir, name), text)
  }
  return root
}
const status = o => JSON.stringify({ project: 'grp/proj', iid: 7, title: 't', state: 'BUILDING', round: 0, pendingDecision: null, ...o })

test('roomOf follows the canvases: the state decides, a pending decision goes to the Office Manager', () => {
  assert.equal(roomOf({ state: 'BUILDING', pendingDecision: null }), 'builder')
  assert.equal(roomOf({ state: 'BRIEFED' }), 'builder')
  assert.equal(roomOf({ state: 'TESTING', pendingDecision: 3 }), 'office')
  assert.equal(roomOf({ state: 'PARKED', pendingDecision: 3 }), 'parked')
  assert.equal(roomOf({ state: 'READY' }), 'ready')
  assert.equal(roomOf({ state: 'WHATEVER' }), null)
})

test('liveOf gives the line only while someone works and the last write is fresh', () => {
  assert.deepEqual(liveOf(live({}), NOW), { role: 'builder', status: 'working', action: '寫程式', target: 'src/a.ts', isDebugging: false, minutes: 6, background: null })
  assert.equal(liveOf(live({ status: 'done' }), NOW), null)
  assert.equal(liveOf(live({ beat: '2026-12-18T07:58:00.000Z' }), NOW), null)
  assert.equal(liveOf(live({ role: 'nobody' }), NOW), null)
  assert.equal(liveOf('{ "role": "bui', NOW), null)
  assert.equal(liveOf(live({ status: 'waiting' }), NOW).status, 'waiting')
  // A turn that ended for background work nobody saw start still shows that something runs.
  assert.deepEqual(liveOf(live({ status: 'waiting', action: '等背景工作', target: '' }), NOW).background, { action: '執行', target: '背景工作', minutes: 6, expected: null })
  assert.equal(postureOf(liveOf(live({ status: 'waiting', action: '等背景工作', target: '' }), NOW)), 'watching')
})

test('postureOf maps what the mod calls an action to a posture', () => {
  const p = (action, o) => postureOf({ status: 'working', action, ...o })
  assert.equal(postureOf(null), 'idle')
  assert.equal(p('寫程式'), 'coding')
  assert.equal(p('commit'), 'coding')
  assert.equal(p('閱讀'), 'reading')
  assert.equal(p('搜尋'), 'reading')
  assert.equal(p('測試中'), 'testing')
  assert.equal(p('執行'), 'running')
  assert.equal(p('寫程式', { status: 'waiting' }), 'waiting')
  assert.equal(p('等待'), 'waiting')
  assert.equal(p('等待', { background: { target: '全量測試' } }), 'watching')
  assert.equal(p('閱讀', { background: { target: '全量測試' } }), 'reading')
})

test('lastThreadEntry reads the newest entry and skips its refs line', () => {
  const t = '# Thread\n\n### [2026-12-09 09:26] builder → office-manager · done\nT1 一個 commit\n\n### [2026-12-09 09:27] tester → office-manager · done\n\nrefs: test-report.md\n全部測試通過\n'
  const e = lastThreadEntry(t)
  assert.equal(e.from, 'tester')
  assert.equal(e.kind, 'done')
  assert.equal(e.text, '全部測試通過')
  assert.equal(lastThreadEntry('# Thread\n'), null)
  assert.notEqual(lastThreadEntry(t).key, lastThreadEntry(t + '\n### [2026-12-09 09:27] tester → office-manager · done\nagain\n').key)
})

test('readOffice lists the open items in order, with who works on each, and never throws', () => {
  const root = office({
    'grp-proj-10': { 'status.json': status({ iid: 10, state: 'TESTING' }), 'live.json': live({ role: 'tester', action: '測試中', beat: new Date(NOW - 5000).toISOString() }), 'thread.md': '### [2026-12-18 15:59] builder → office-manager · done\nok\n' },
    'grp-proj-9': { 'status.json': '\uFEFF' + status({ iid: 9, state: 'PLANNED', pendingDecision: 1 }) },
    'grp-proj-8': { 'status.json': status({ iid: 8, state: 'DELIVERED' }) },
    'grp-proj-7': { 'status.json': status({ iid: 7, state: 'PARKED', abandonedAt: '2026-12-18T10:32:18+08:00' }) },
    'grp-proj-6': { 'status.json': '{ broken' },
    'grp-proj-5': { 'status.json': status({ iid: 5, state: 'BUILDING' }), 'live.json': live({ beat: new Date(NOW - 200000).toISOString() }) },
    'no-status': { 'thread.md': 'x' },
  })
  try {
    const m = readOffice(root, NOW)
    assert.equal(m.error, null)
    assert.deepEqual(m.items.map(i => [i.ref, i.room, i.live && i.live.role]), [['proj#5', 'builder', null], ['proj#9', 'office', null], ['proj#10', 'tester', 'tester']])
    assert.equal(m.items[2].said.from, 'builder')
    assert.equal(m.items[1].pending, 1)
    assert.deepEqual([m.items[2].project, m.items[2].num], ['proj', '#10'])
    assert.deepEqual(readOffice(path.join(root, 'nowhere'), NOW).items, [])
    assert.match(readOffice(path.join(root, 'nowhere'), NOW).error, /找不到/)
    assert.deepEqual(readOffice('', NOW).items, [])
  } finally { fs.rmSync(root, { recursive: true, force: true }) }
})

test('a background command comes with its own time, and a test run with how long the last one took', () => {
  const bg = { action: '測試中', target: '全量測試', since: '2026-12-18T07:41:00.000Z' }
  const l = liveOf(live({ role: 'tester', action: '等待', target: '全量測試', since: bg.since, background: bg }), NOW)
  assert.deepEqual(l.background, { action: '測試中', target: '全量測試', minutes: 19, expected: null })
  assert.equal(l.minutes, 19)
  const run = (min, o) => JSON.stringify({ startedAt: '2026-12-17T10:00:00+08:00', finishedAt: `2026-12-17T10:${String(min).padStart(2, '0')}:00+08:00`, ...o })
  const root = office({
    'grp-proj-10': {
      'status.json': status({ iid: 10, state: 'TESTING' }),
      'live.json': live({ role: 'tester', action: '等待', target: '全量測試', beat: new Date(NOW - 5000).toISOString(), background: bg }),
    },
    'grp-proj-11': { 'status.json': status({ iid: 11, state: 'BUILDING' }), 'live.json': live({ beat: new Date(NOW - 5000).toISOString(), background: { action: '執行', target: 'npm run build', since: bg.since } }) },
  })
  try {
    const runs = path.join(root, 'work', 'grp-proj-10', 'test-runs')
    fs.mkdirSync(runs)
    fs.writeFileSync(path.join(runs, 'aaaaaaaa-full.json'), run(41))
    fs.writeFileSync(path.join(runs, 'aaaaaaaa-fast.json'), run(5))
    fs.writeFileSync(path.join(runs, 'bbbbbbbb-full-uncached.json'), run(9))
    fs.utimesSync(path.join(runs, 'aaaaaaaa-full.json'), new Date(NOW - 9e6), new Date(NOW - 9e6))
    fs.writeFileSync(path.join(runs, 'cccccccc-full.json'), run(0))   // every part skipped: newest, but says nothing
    assert.equal(lastTestMinutes(path.join(root, 'work', 'grp-proj-10'), 'full'), 41)
    assert.equal(lastTestMinutes(path.join(root, 'work', 'grp-proj-10'), 'fast'), 5)
    assert.equal(lastTestMinutes(path.join(root, 'work', 'grp-proj-11'), 'full'), null)
    const m = readOffice(root, NOW)
    assert.equal(m.items[0].live.background.expected, 41)
    assert.equal(m.items[1].live.background.expected, null)   // not a test run: nothing to go by
  } finally { fs.rmSync(root, { recursive: true, force: true }) }
})

test('small talk is a few alternating lines, and only names an item the speaker really dealt with', () => {
  for (let i = 0; i < 200; i++) {
    const hour = i % 24
    const last = i % 2 ? { tester: '#653' } : {}
    const lines = smallTalk(['tester', 'builder'], last, hour)
    assert.ok(lines.length >= 4 && lines.length <= 6 && lines.length % 2 === 0, `lines: ${lines.length}`)
    for (const [who, text] of lines) {
      assert.ok(who === 0 || who === 1)
      assert.ok(typeof text === 'string' && text.length > 0 && text.length <= 24, text)
    }
    lines.forEach(([who], n) => { if (n % 2) assert.notEqual(who, lines[n - 1][0]) })   // an answer comes from the other one
    const numbered = lines.filter(([, text]) => /#\d+/.test(text))
    for (const [who, text] of numbered) {
      assert.equal(who, 0)                // only the tester has an item to speak of
      assert.match(text, /#653/)
    }
    if (!last.tester) assert.equal(numbered.length, 0)
  }
})

test('the plugin folder is what Obsidian needs: a manifest whose id is the folder name, and a main.js that needs nothing else to load', () => {
  const m = JSON.parse(fs.readFileSync(path.join(__dirname, 'manifest.json'), 'utf8'))
  assert.equal(m.id, path.basename(__dirname))
  assert.equal(m.isDesktopOnly, true)
  assert.ok(fs.existsSync(path.join(__dirname, 'styles.css')))
  const required = [...fs.readFileSync(path.join(__dirname, 'main.js'), 'utf8').matchAll(/require\('([^']+)'\)/g)].map(x => x[1]).sort()
  assert.deepEqual(required, ['fs', 'obsidian', 'path'])
  // The free-camera view's two files are read on demand; three.lib.js is three.js as dev/three-entry.js lists it.
  const lib = require('./three.lib.js')
  for (const name of [...fs.readFileSync(path.join(__dirname, 'three-view.js'), 'utf8').matchAll(/\bT\.([A-Z]\w+)/g)].map(x => x[1])) {
    assert.ok(lib[name], `three.lib.js has no ${name}: add it to dev/three-entry.js and build again`)
  }
})

test('an item no agent works on says whether it is being handed on or how long it has been still', () => {
  const event = (ago, role) => JSON.stringify({ ts: new Date(NOW - ago).toISOString(), item: 'x', role, kind: 'tool' })
  const root = office({
    'grp-proj-1': { 'status.json': status({ iid: 1 }), 'events.jsonl': `${event(400000, 'builder')}\n${event(40000, 'office')}\n` },
    'grp-proj-2': { 'status.json': status({ iid: 2, state: 'TESTING' }), 'events.jsonl': `{"ts":"cut off\n${event(39 * 60000 + 5000, 'reviewer')}\n` },
    'grp-proj-3': { 'status.json': status({ iid: 3, state: 'SEC_REVIEW' }) },
    'grp-proj-4': { 'status.json': status({ iid: 4, state: 'REVIEW' }), 'live.json': live({ role: 'reviewer', beat: new Date(NOW - 5000).toISOString() }), 'events.jsonl': `${event(1000, 'reviewer')}\n` },
  })
  try {
    const items = readOffice(root, NOW).items
    assert.deepEqual(items.map(i => i.quiet), [{ ms: 40000, role: 'office' }, { ms: 39 * 60000 + 5000, role: 'reviewer' }, null, null])
    const of = (key, i) => captionOf(key, undefined, [items[i]])
    assert.deepEqual([of('builder', 0).main, of('builder', 0).sub], ['#1 · 交接中', 'Office Manager 處理中'])
    assert.deepEqual([of('tester', 1).main, of('tester', 1).sub], ['#2 · 待命', '目前沒有 agent 在執行 · 已 39 分'])
    assert.deepEqual([of('security', 2).main, of('security', 2).sub], ['#3 · 待命', '目前沒有 agent 在執行'])
    // Two in the room, one of them moving: the line is about that one.
    assert.equal(captionOf('builder', undefined, [items[1], items[0]]).main, '#1 等 2 件 · 交接中')
  } finally { fs.rmSync(root, { recursive: true, force: true }) }
})

test('two agents of a role at once: the character shows the one at work, and says there is another', () => {
  const waiting = liveOf(live({ status: 'waiting', action: '等背景工作', target: '' }), NOW)
  const coding = liveOf(live({}), NOW)
  const items = [{ num: '#6', ref: 'proj#6', live: waiting }, { num: '#4', ref: 'proj#4', live: coding }, { num: '#9', ref: 'proj#9', live: null }]
  const { it, more, bg } = workOf(items, 'builder')
  assert.equal(it.num, '#4')
  assert.equal(more, 1)
  // The machine still runs for the one that waits.
  assert.deepEqual(bg, { action: '執行', target: '背景工作', minutes: 6, expected: null, num: '#6' })
  assert.equal(captionOf('builder', it, items, more).main, '#4 · 寫程式 · 6 分　＋1')
  assert.equal(workOf(items.slice(0, 1), 'builder').it, items[0])
  assert.equal(workOf(items.slice(0, 1), 'builder').more, 0)
  assert.equal(captionOf('builder', items[0], items, 0).main, '#6 · 等待 · 6 分')
  assert.equal(captionOf('builder', items[0], items, 0).sub, '背景工作')
  assert.deepEqual(workOf(items, 'tester'), { it: undefined, more: 0, bg: null })
})

test('frontMatter reads key: value lines, a quoted value as the string it is, and null without front matter', () => {
  assert.deepEqual(frontMatter('---\ntype: team-session\ntopic: "a: \\"b\\" #c"\nfindings: 3\nmembers: ["x", "y"]\n---\n\n# t\n'), { type: 'team-session', topic: 'a: "b" #c', findings: '3', members: '["x", "y"]' })
  assert.deepEqual(frontMatter('\uFEFF---\r\ntype: x\r\n---\r\nbody'), { type: 'x' })
  assert.equal(frontMatter('# no front matter\n---\ntype: x\n---\n'), null)
  assert.equal(frontMatter('---\ntype: x\nnever closed'), null)
})

test('readTeam gives the newest discussions of the vault as folders of the meeting room, and never throws', () => {
  const vault = fs.mkdtempSync(path.join(os.tmpdir(), 'huddle-vault-'))
  const note = o => `---\ntype: team-session\ntopic: "${o.topic}"\ndate: ${o.date}\nmembers: ["architect", "reviewer-2"]\nlineup: ["architect:team-architect", "reviewer-2:"]\nfindings: ${o.findings}\nsurvived: 1\ndropped: ${o.dropped}\nchallenges: 2\n---\n\n# ${o.topic}\n`
  try {
    assert.deepEqual(readTeam(vault), [])
    const dir = path.join(vault, 'team')
    fs.mkdirSync(path.join(dir, 'roles'), { recursive: true })
    for (const [name, text] of Object.entries({
      '2026-12-20-舊的.md': note({ topic: '舊的', date: '2026-12-20', findings: 1, dropped: 0 }),
      '2026-12-21-查 bug.md': note({ topic: '查 bug: 少幾筆', date: '2026-12-21', findings: 4, dropped: 1 }),
      '2026-12-22-審 SPEC.md': note({ topic: '審 SPEC', date: '2026-12-22', findings: 3, dropped: 3 }),
      '2026-12-22-評估角色.md': note({ topic: '評估角色', date: '2026-12-22', findings: 2, dropped: 0 }),
      '2026-12-23-不是討論.md': '---\ntype: note\n---\nmine\n',
      '2026-12-23-沒有屬性.md': '# just a note\n',
      '團隊討論.md': '---\ntype: team-index\n---\n',
      '2026-12-23-畫布.canvas': '{}',
    })) fs.writeFileSync(path.join(dir, name), text)
    fs.writeFileSync(path.join(dir, 'roles', '2026-12-24-role.md'), note({ topic: 'in a subfolder', date: '2026-12-24', findings: 1, dropped: 0 }))

    assert.deepEqual(readTeam(vault).map(i => i.num), ['12-22', '12-22', '12-21', '12-20'])
    const items = readTeam(vault, 3)
    assert.deepEqual(items.map(i => [i.id, i.num, i.state]), [
      ['team/2026-12-22-評估角色', '12-22', '成立 2 · 推翻 0'],
      ['team/2026-12-22-審 SPEC', '12-22', '成立 0 · 推翻 3'],
      ['team/2026-12-21-查 bug', '12-21', '成立 3 · 推翻 1'],
    ])
    assert.ok(items.every(i => i.isSession && i.room === 'meeting' && i.live === null && i.said === null && i.pending === null))
    assert.equal(items[2].title, '查 bug: 少幾筆')
    assert.deepEqual(folderText(items[2]), { proj: '查 bug: 少幾筆', num: '12-21', state: '成立 3 · 推翻 1', title: '團隊討論 2026-12-21　查 bug: 少幾筆\n成立 3 · 推翻 1' })
    assert.deepEqual(items[0].seats, [{ name: 'architect', role: 'team-architect' }, { name: 'reviewer-2', role: null }])
    assert.equal(readTeam(vault, 1).length, 1)
    assert.deepEqual(readTeam(path.join(vault, 'nowhere')), [])
    assert.deepEqual(readTeam(''), [])
  } finally { fs.rmSync(vault, { recursive: true, force: true }) }
})

test('the rooms lie inside the stage and none overlaps another of its floor', () => {
  for (const r of ROOMS) assert.ok(r.x >= 0 && r.y >= 0 && r.x + r.w <= STAGE.w && r.y + r.h <= STAGE.h, r.key)
  for (const a of ROOMS) for (const b of ROOMS) {
    if (a === b || floorOf(a) !== floorOf(b)) continue
    assert.ok(a.x + a.w <= b.x || b.x + b.w <= a.x || a.y + a.h <= b.y || b.y + b.h <= a.y, `${a.key} and ${b.key}`)
  }
  assert.equal(ROOMS.filter(r => r.key === 'meeting').length, 1)
})

test('lineupOf reads who took part, and seatsOf spreads them over the five chairs', () => {
  assert.deepEqual(lineupOf({ lineup: '["a:team-skeptic", "b:", "c"]' }), [{ name: 'a', role: 'team-skeptic' }, { name: 'b', role: null }, { name: 'c', role: null }])
  assert.deepEqual(lineupOf({ members: '["x", "y"]' }), [{ name: 'x', role: null }, { name: 'y', role: null }])
  assert.deepEqual(lineupOf({ lineup: 'not json', members: '{"a":1}' }), [])
  assert.equal(lineupOf({ lineup: JSON.stringify(['1:', '2:', '3:', '4:', '5:', '6:', '7:']) }).length, 5)
  assert.deepEqual([0, 1, 2, 3, 4, 5, 9].map(n => seatsOf(n).length), [0, 1, 2, 3, 4, 5, 5])
  for (let n = 1; n <= 5; n++) assert.equal(new Set(seatsOf(n)).size, n)
})

test('readTeamLive gives the agent team at work now: the freshest file, and none once its beat is old', () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'team-live-'))
  const at = ms => new Date(NOW - ms).toISOString()
  const file = o => JSON.stringify({ beat: at(5000), session: 's1', cwd: 'C:/x', topic: '審 SPEC', members: [
    { name: 'architect', role: 'team-architect', status: 'working', action: '閱讀', target: 'docs/SPEC.md', since: at(125000) },
    { name: 'skeptic', role: 'team-skeptic', status: 'idle', action: '', target: '', since: at(20000) },
  ], messages: [{ at: at(60000), from: 'lead', to: 'architect', text: 'first' }, { at: at(9000), from: 'skeptic', to: 'architect', text: 'SPEC.md:140 says otherwise' }], ...o })
  try {
    assert.equal(readTeamLive(dir, NOW), null)
    assert.equal(readTeamLive(path.join(dir, 'nowhere'), NOW), null)
    fs.writeFileSync(path.join(dir, 's1.json'), file({}))
    fs.writeFileSync(path.join(dir, 'old.json'), file({ session: 'old', beat: at(200000) }))
    fs.writeFileSync(path.join(dir, 'older.json'), file({ session: 'older', beat: at(30000) }))
    fs.writeFileSync(path.join(dir, 'empty.json'), file({ session: 'empty', beat: at(1000), members: [] }))
    fs.writeFileSync(path.join(dir, 'broken.json'), '{ broken')
    fs.writeFileSync(path.join(dir, 'notes.txt'), 'x')
    const team = readTeamLive(dir, NOW)
    assert.equal(team.id, 's1')
    assert.equal(team.topic, '審 SPEC')
    assert.deepEqual(team.members, [
      { name: 'architect', role: 'team-architect', status: 'working', action: '閱讀', target: 'docs/SPEC.md', minutes: 2 },
      { name: 'skeptic', role: 'team-skeptic', status: 'idle', action: '', target: '', minutes: 0 },
    ])
    assert.deepEqual(team.said, { key: `${at(9000)}|skeptic|architect`, from: 'skeptic', to: 'architect', text: 'SPEC.md:140 says otherwise' })
    // Its session ended without removing the file: 90 seconds later nobody is shown.
    assert.equal(readTeamLive(dir, NOW + 100000), null)
    fs.writeFileSync(path.join(dir, 's1.json'), file({ messages: [], members: [{ name: 'a' }, { nothing: 1 }, null, { name: 'b' }, { name: 'c' }, { name: 'd' }, { name: 'e' }, { name: 'f' }] }))
    const many = readTeamLive(dir, NOW)
    assert.equal(many.said, null)
    assert.deepEqual(many.members.map(m => [m.name, m.status, m.minutes]), [['a', 'working', null], ['b', 'working', null], ['c', 'working', null], ['d', 'working', null], ['e', 'working', null]])
  } finally { fs.rmSync(dir, { recursive: true, force: true }) }
})

test('downstairs the two bosses sit side by side at the far end of the lounge, each with a place to greet before it; agents talk in the break room', () => {
  const [l, b] = ['lounge', 'break'].map(k => ROOMS.find(r => r.key === k))
  const inside = (p, w, h, r) => p.x >= r.x && p.y >= r.y && p.x + w <= r.x + r.w && p.y + h <= r.y + r.h
  assert.ok(bossSpot.bear.x + 64 <= bossSpot.duck.x)
  const greeters = ['bear', 'duck'].map(who => greetSpot[who])
  assert.ok(greeters[0].x + 72 <= greeters[1].x)
  for (const who of ['bear', 'duck']) {
    assert.ok(inside(bossSpot[who], 64, 80, l), who)
    assert.ok(inside(greetSpot[who], 72, 96, l), who)
    // The boss sits at the far end; whoever greets it stands before it, nearer the door on the corridor above.
    assert.ok(greetSpot[who].y + 96 <= bossSpot[who].y + 8 && bossSpot[who].y > l.y + l.h / 2, who)
    assert.ok(greetTalk(who).includes(BOSS[who].name))
    // It answers, and has other words for somebody whose SAN is low.
    assert.ok(BOSS[who].reply.includes(replyTalk(who, false)) && replyTalk(who, true) && !BOSS[who].reply.includes(replyTalk(who, true)), who)
  }
  // The two who talk stand apart in the break room, below those who drink.
  const [t0, t1] = [talkSpot(0), talkSpot(1)]
  assert.ok(inside(t0, 72, 96, b) && inside(t1, 72, 96, b) && t0.x + 72 <= t1.x)
  for (let i = 0; i < 3; i++) assert.ok(inside(breakSpot(i), 72, 96, b) && breakSpot(i).y < t0.y, String(i))
  assert.ok(sanTalk().includes('鴨總'))
})

test('the second floor holds the council; the bosses have a place on each floor and take the lift between them', () => {
  const key = Object.fromEntries(ROOMS.map(r => [r.key, r]))
  assert.deepEqual(ROOMS.filter(r => floorOf(r) === 2).map(r => r.key), ['bearRoom', 'duckRoom', 'myRoom', 'council', 'meeting', 'lift2'])
  // Every agent, and so every work item, is on the first floor.
  assert.ok(ROOMS.filter(r => r.hasAgent).every(r => floorOf(r) === 1))
  for (const k of ['x', 'y', 'w', 'h']) assert.equal(key.lift2[k], key.lift[k], k)
  const inside = (p, r) => p.x >= r.x && p.y >= r.y && p.x + 64 <= r.x + r.w && p.y + 80 <= r.y + r.h
  assert.ok(inside(liftSpot, key.lift))
  assert.ok(inside(bossHome[2].bear, key.bearRoom) && inside(bossHome[2].duck, key.duckRoom))
  assert.deepEqual(bossHome[1], bossSpot)
  // My cubicle is a desk wide, beside the bosses' offices, and I am in it.
  assert.ok(key.myRoom.w < key.bearRoom.w / 2 && key.duckRoom.x + key.duckRoom.w <= key.myRoom.x)
  assert.ok(meSpot.x >= key.myRoom.x && meSpot.x + 72 <= key.myRoom.x + key.myRoom.w && meSpot.y >= key.myRoom.y && meSpot.y + 96 <= key.myRoom.y + key.myRoom.h)
  // The Office Manager comes up only when more waits for me than it last told me of, and stands in my cubicle.
  assert.ok(shouldTell(1, 0) && shouldTell(3, 2) && !shouldTell(2, 2) && !shouldTell(0, 0) && !shouldTell(1, 2))
  assert.ok(tellText(3).includes('3'))
  assert.ok(meVisitSpot.x >= key.myRoom.x && meVisitSpot.x + 72 <= key.myRoom.x + key.myRoom.w && meVisitSpot.y >= key.myRoom.y && meVisitSpot.y + 96 <= key.myRoom.y + key.myRoom.h)
  // The pretended item of the test command waits for me like a real decision, and says it is not real.
  assert.equal(demoItem().room, 'office')
  assert.ok(demoItem().isDemo && demoItem().pending != null && demoItem().title.includes('不是真的'))
  assert.equal(meText(0), '')
  assert.ok(meText(2).includes('2'))
  // The bosses' offices are as wide as each other; the roles of the roster each have a place of their own in the council's office.
  assert.equal(key.bearRoom.w, key.duckRoom.w)
  assert.ok(key.bearRoom.x + key.bearRoom.w <= key.duckRoom.x)
  const spots = Object.keys(TEAM_ROLE).map((_, i) => councilSpot(i))
  spots.forEach((p, i) => {
    assert.ok(p.x >= key.council.x && p.x + 72 <= key.council.x + key.council.w && p.y >= key.council.y && p.y + 96 <= key.council.y + key.council.h, String(i))
    if (i) assert.ok(spots[i - 1].x + 72 <= p.x, String(i))
  })
  assert.deepEqual(Object.keys(FLOOR_NAME), ['1', '2'])
  // The bear sits in on a team at work, the duck comes down for a low SAN, else each moves when its stay is over.
  const no = { isTeamLive: false, isSanLow: false, isDue: false }
  for (const who of ['bear', 'duck']) for (const floor of [1, 2]) {
    assert.equal(bossFloorWanted(who, floor, no), floor)
    assert.equal(bossFloorWanted(who, floor, { ...no, isDue: true }), 3 - floor)
  }
  for (const floor of [1, 2]) for (const isDue of [false, true]) {
    assert.equal(bossFloorWanted('bear', floor, { ...no, isTeamLive: true, isDue }), 2)
    assert.equal(bossFloorWanted('duck', floor, { ...no, isSanLow: true, isDue }), 1)
  }
  assert.ok(BOSS_STAY_MS[0] > 0 && BOSS_STAY_MS[0] <= BOSS_STAY_MS[1])
})

test('what a boss wrote on GitLab is read from office/boss-notes.json and waits for me until I acknowledge it', () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'huddle-notes-'))
  try {
    assert.deepEqual(readBossNotes(dir), [])
    fs.writeFileSync(path.join(dir, 'boss-notes.json'), 'not json')
    assert.deepEqual(readBossNotes(dir), [])
    const note = (id, who, at, text = '看過了') => ({ who, ref: 'portal#421', id, at, text, url: 'https://gitlab.example/x#note_' + id })
    fs.writeFileSync(path.join(dir, 'boss-notes.json'), JSON.stringify({ notes: [note(1, 'duck', '2026-12-22T01:00:00Z'), note(2, 'somebody', '2026-12-23T02:00:00Z'), note(3, 'bear', '2026-12-23T09:55:00Z', '好'), note(4, 'duck', '2026-12-23T09:56:00Z', '')] }))
    const notes = readBossNotes(dir)
    assert.deepEqual(notes.map(n => [n.key, n.who]), [['portal#421/1', 'duck'], ['portal#421/3', 'bear']])
    assert.equal(noteText(notes[1]), 'portal#421：好')
    // A note waits until its key is acknowledged, however old it is; the others still wait.
    const acks = new Set()
    assert.deepEqual(unreadNotes(notes, acks).map(n => n.key), ['portal#421/1', 'portal#421/3'])
    acks.add('portal#421/1')
    assert.deepEqual(unreadNotes(notes, acks).map(n => n.key), ['portal#421/3'])
    acks.add('portal#421/3')
    assert.deepEqual(unreadNotes(notes, acks), [])
    // Whoever brings a note stands in my cubicle, the two side by side.
    const my = ROOMS.find(r => r.key === 'myRoom')
    for (const who of ['bear', 'duck']) assert.ok(noteSpot[who].x >= my.x && noteSpot[who].x + 64 <= my.x + my.w && noteSpot[who].y >= my.y && noteSpot[who].y + 80 <= my.y + my.h, who)
    assert.ok(noteSpot.bear.x + 64 <= noteSpot.duck.x)
  } finally { fs.rmSync(dir, { recursive: true, force: true }) }
})

test('SAN is worn down by work only, twice as fast by debugging, and never below nothing', () => {
  for (const posture of ['idle', 'waiting', 'watching']) assert.equal(sanAfter(80, posture, false, 600000), 80)
  assert.equal(sanAfter(100, 'coding', false, 60000), 100 - SAN.perMinute)
  assert.equal(sanAfter(100, 'testing', true, 60000), 100 - SAN.perMinuteDebugging)
  assert.equal(sanAfter(5, 'reading', false, 3600000), 0)
  assert.ok(SAN.low > 0 && SAN.low < SAN.max && SAN.perSecondGreeting > 0)
})

test('the watchdog summary: nothing without the file, the incidents as written, and a line that tells a late watchdog', () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'ho-watch-'))
  assert.equal(readWatchdog(dir), null)
  fs.writeFileSync(path.join(dir, 'summary.json'), '{ not json')
  assert.equal(readWatchdog(dir), null)
  fs.writeFileSync(path.join(dir, 'summary.json'), JSON.stringify({
    mode: 'shadow', lastScanAt: '2026-12-24T06:04:48.274Z',
    incidents: [
      { id: 'INC-00002', item: 'corp_portal-1', role: 'builder', rule: 'R02', level: 'HIGH_RISK', riskScore: 60, status: 'open', text: 'the same Bash call 6x' },
      { id: 'INC-00003', item: 'corp_portal-1', role: 'builder', rule: 'R08', level: 'made-up', riskScore: 15, text: 'x' },
      null,
    ],
  }))
  const w = readWatchdog(dir)
  assert.equal(w.at, Date.parse('2026-12-24T06:04:48.274Z'))
  assert.deepEqual(w.incidents, [{ id: 'INC-00002', item: 'corp_portal-1', role: 'builder', rule: 'R02', level: 'HIGH_RISK', score: 60, text: 'the same Bash call 6x' }])

  const fresh = watchLine(w, w.at + 4 * 60000)
  assert.equal(fresh.isLate, false)
  assert.match(fresh.text, /^看門狗 \d\d:\d\d · 警示 1$/)
  assert.match(watchLine({ at: w.at, incidents: [] }, w.at + 60000).text, /無警示$/)
  assert.deepEqual(watchLine(w, w.at + 23 * 60000), { text: '看門狗已 23 分鐘沒掃描', isLate: true })
  assert.deepEqual(watchLine({ at: 0, incidents: [] }, 5), { text: '看門狗還沒掃描過', isLate: true })

  assert.equal(watchdogHome({ HUDDLE_WATCHDOG_HOME: 'X:/w', LOCALAPPDATA: 'C:/l' }), 'X:/w')
  assert.equal(watchdogHome({ LOCALAPPDATA: 'C:/l' }), path.join('C:/l', 'huddle-watchdog'))
  assert.equal(watchdogHome({}), null)
})

test('what is assigned to me and not taken: nothing without the file, and less what the office has', () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'ho-assigned-'))
  assert.equal(readAssigned(dir), null)
  fs.writeFileSync(path.join(dir, 'assigned.json'), '\uFEFF' + JSON.stringify({
    fetchedAt: '2026-12-24T15:00:00.0000000+08:00',
    items: [
      { id: '2833', reference: 'corp/portal/portal#1129', title: '[Bug] 按鈕沒有對齊', webUrl: 'https://gitlab.example/corp/portal/portal/-/work_items/1129' },
      { id: '2700', reference: 'acme/SupportDesk#669', title: 'taken already', webUrl: 'https://gitlab.example/x' },
      { id: '1', reference: 'no number here', title: 'x' },
      null,
    ],
  }))
  const a = readAssigned(dir, ['acme/SupportDesk#669'])
  assert.equal(a.at, Date.parse('2026-12-24T07:00:00Z'))
  assert.deepEqual(a.items, [{ ref: 'corp/portal/portal#1129', short: 'portal#1129', title: '[Bug] 按鈕沒有對齊', url: 'https://gitlab.example/corp/portal/portal/-/work_items/1129' }])
  assert.equal(readAssigned(dir).items.length, 2)

  // A note of the council's scout is shown with its item, until the issue changes after it.
  assert.equal(workItemId('corp/portal/portal', '1129'), 'corp-portal-portal-1129')
  assert.equal(workItemId('acme/SupportDesk', 595), 'acme-supportdesk-595')
  const two = { fetchedAt: '2026-12-28T11:00:00+08:00', items: [
    { reference: 'corp/portal/portal#1129', title: 'a', webUrl: 'https://gitlab.example/a', updatedAt: '2026-12-20T01:00:00.0000000+00:00' },
    { reference: 'acme/SupportDesk#595', title: 'b', webUrl: 'https://gitlab.example/b', updatedAt: '2026-12-27T01:00:00.0000000+00:00' },
  ] }
  fs.writeFileSync(path.join(dir, 'assigned.json'), JSON.stringify(two))
  fs.mkdirSync(path.join(dir, 'council'))
  fs.writeFileSync(path.join(dir, 'council', 'corp-portal-portal-1129.json'), JSON.stringify({ verdict: 'ask', summary: '先問清楚是哪一頁', route: 'line-full', issueUpdatedAt: '2026-12-20T01:00:00.0000000+00:00' }))
  fs.writeFileSync(path.join(dir, 'council', 'acme-supportdesk-595.json'), JSON.stringify({ verdict: 'take', summary: 'old', route: 'line', issueUpdatedAt: '2026-12-21T01:00:00.0000000+00:00' }))
  const noted = readAssigned(dir).items
  assert.deepEqual([noted[0].verdict, noted[0].summary, noted[0].route], ['ask', '先問清楚是哪一頁', 'line-full'])
  assert.equal(noted[1].verdict, undefined)
  fs.writeFileSync(path.join(dir, 'council', 'acme-supportdesk-595.json'), JSON.stringify({ verdict: 'build it now', summary: 'x', issueUpdatedAt: '2026-12-28T01:00:00Z' }))
  assert.equal(readAssigned(dir).items[1].verdict, undefined)
  assert.equal(VERDICT.ask, '要先問')

  // readOffice says what the office has: an abandoned work item is not taken any more.
  const office = fs.mkdtempSync(path.join(os.tmpdir(), 'ho-taken-'))
  const put = (id, s) => { fs.mkdirSync(path.join(office, 'work', id), { recursive: true }); fs.writeFileSync(path.join(office, 'work', id, 'status.json'), JSON.stringify(s)) }
  put('a-1', { project: 'g/a', iid: 1, state: 'DELIVERED' })
  put('a-2', { project: 'g/a', iid: 2, state: 'BUILDING' })
  put('a-3', { project: 'g/a', iid: 3, state: 'PARKED', abandonedAt: '2026-12-01T00:00:00Z' })
  assert.deepEqual(readOffice(office).taken.sort(), ['g/a#1', 'g/a#2'])
})

test('a team: who edits files works at its own desk, the others sit at the table', () => {
  const m = (name, role, status = 'working', action = '閱讀') => ({ name, role, status, action, target: 'a.js', minutes: 3 })
  const team = { id: 's', members: [m('architect', 'team-architect'), m('builder-frontend', 'team-builder', 'working', '寫程式'), m('verifier', 'team-verifier'), m('builder-backend', 'team-builder', 'idle'), m('guest', 'general-purpose')] }
  const { table, desks } = teamPlaces(team)
  assert.deepEqual(table.map(x => x.name), ['architect', 'verifier', 'guest'])
  assert.deepEqual(Object.keys(desks), ['team-builder'])
  assert.deepEqual(desks['team-builder'].map(x => x.name), ['builder-frontend', 'builder-backend'])
  assert.deepEqual(teamPlaces(null), { table: [], desks: {} })
  // Five chairs: a sixth who would sit has none, a builder needs none.
  const many = { members: [...'abcdef'].map(n => m(n, 'team-skeptic')).concat(m('b', 'team-builder')) }
  assert.equal(teamPlaces(many).table.length, 5)
  assert.equal(teamPlaces(many).desks['team-builder'].length, 1)

  assert.equal(deskPosture([]), 'idle')
  assert.equal(deskPosture([m('b', 'team-builder', 'idle')]), 'waiting')
  assert.equal(deskPosture([m('b1', 'team-builder', 'idle'), m('b2', 'team-builder', 'working', '寫程式')]), 'coding')
  assert.equal(teammateLine(m('builder-frontend', 'team-builder', 'working', '寫程式')), 'builder-frontend（開發者）\n寫程式 · a.js · 3 分')
  assert.equal(teammateLine(m('x', 'nobody', 'idle')), 'x（隊友）\n等訊息')
  assert.equal(TEAM_ROLE['team-builder'].atDesk, true)
})
