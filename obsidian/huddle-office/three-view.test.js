// node --test obsidian/huddle-office/three-view.test.js   (run by tests/obsidian-plugin.Tests.ps1)
// The floor plan and the ways through it; the drawing itself needs a browser (dev/three-preview.html).
'use strict'
const test = require('node:test')
const assert = require('node:assert/strict')
const { ROOMS, captionOf, folderText } = require('./main.js')
const { layout, slotOf, roomAt, routeFrom, bossesOf, inLanes, HALL, LANE } = require('./three-view.js')

// The first floor: the one that is walked on.
const plan = layout(ROOMS).filter(r => r.floor === 1)
const room = Object.fromEntries(plan.map(r => [r.key, r]))
const inCorridor = p => Math.abs(p.z) <= HALL
const isDoorOf = (r, p) => Math.abs(p.x - r.cx) < 0.01 && Math.abs(p.z - r.doorZ) < 0.01

test('layout gives every room a door on the corridor and every agent a seat in its own room', () => {
  assert.equal(layout(ROOMS).length, ROOMS.length)
  for (const r of plan) {
    assert.equal(Math.abs(r.doorZ), HALL, r.key)
    assert.ok(r.x0 < r.x1 && r.z0 < r.z1, r.key)
    if (r.hasAgent) assert.equal(roomAt(plan, r.seat), r, r.key)
    if (!r.isSocial) assert.equal(roomAt(plan, r.stand), r, r.key)
  }
  assert.deepEqual(plan.filter(r => r.kind === 'social').map(r => r.key), ['lounge', 'break', 'lift'])
  assert.equal(roomAt(plan, { x: 0, z: 0 }), null)
})

test('slotOf gives each folder a place of its own inside the room, however many there are', () => {
  for (const r of plan.filter(r => !r.isSocial)) {
    const seen = new Set()
    for (let i = 0; i < 14; i++) {
      const s = slotOf(r, i)
      assert.equal(roomAt(plan, s), r, `${r.key} ${i}`)
      seen.add([s.x, s.y, s.z].map(n => n.toFixed(3)).join())
    }
    assert.equal(seen.size, 14, r.key)
  }
})

test('routeFrom never crosses a wall: a room is left and entered only through its door', () => {
  const places = []
  for (const r of plan) {
    if (r.hasAgent) places.push([r, r.seat])
    places.push([r, r.isSocial ? { x: r.cx + 0.4, z: r.cz } : r.stand])
  }
  places.push([null, { x: 1.3, z: 0.2 }])   // somebody recalled half way down the corridor
  for (const [, from] of places) {
    for (const [to, pos] of places) {
      const path = [from, ...routeFrom(plan, from, to, pos)]
      assert.deepEqual(path[path.length - 1], pos)
      for (let i = 1; i < path.length; i++) {
        const [a, b] = [path[i - 1], path[i]]
        const [ra, rb] = [roomAt(plan, a), roomAt(plan, b)]
        const where = `${JSON.stringify(a)} -> ${JSON.stringify(b)}`
        if (ra && rb) assert.equal(ra, rb, where)
        else if (ra || rb) assert.ok(isDoorOf(ra || rb, ra ? a : b) && inCorridor(ra ? b : a) && a.x === b.x, where)
        else assert.ok(inCorridor(a) && inCorridor(b), where)
      }
    }
  }
})

test('inLanes keeps everybody to one side of the corridor, the side by the way it goes, so two who meet pass', () => {
  const east = inLanes(routeFrom(plan, room.intake.seat, room.reviewer, room.reviewer.seat))
  const west = inLanes(routeFrom(plan, room.reviewer.seat, room.intake, room.intake.seat))
  const along = path => path.filter((p, i) => path.some((q, j) => Math.abs(i - j) === 1 && q.z === p.z && q.x !== p.x && Math.abs(p.z) === LANE))
  assert.equal(along(east).length, 2)
  assert.equal(along(west).length, 2)
  assert.ok(along(east)[0].z === -along(west)[0].z && LANE * 2 > 0.4 && LANE < HALL - 0.2)
  // Nothing but the stretch along the corridor moves, and the way given is left as it was.
  const way = routeFrom(plan, room.intake.seat, room.reviewer, room.reviewer.seat)
  const laned = inLanes(way)
  assert.ok(way.every((p, i) => p.x === laned[i].x && (p.z === laned[i].z || p.z === 0)))
  assert.ok(way.some(p => p.z === 0) && laned.every(p => p.z !== 0))
  assert.deepEqual(inLanes([{ x: 1, z: 2 }, { x: 1, z: 0 }, { x: 1, z: -2 }]), [{ x: 1, z: 2 }, { x: 1, z: 0 }, { x: 1, z: -2 }])
})

test('routeFrom goes round the desk of an agent office, by the aisle', () => {
  const b = room.builder
  const path = routeFrom(plan, b.seat, room.tester, room.tester.stand)
  assert.deepEqual(path.slice(0, 3), [{ x: b.aisle.x, z: b.seat.z }, b.aisle, { x: b.cx, z: b.doorZ }])
  assert.deepEqual(routeFrom(plan, b.stand, b, b.seat), [b.seat])
  assert.equal(routeFrom(plan, { x: b.cx, z: b.doorZ }, b, b.seat).length, 3)
})

test('captionOf and folderText say the same in every view', () => {
  const it = { num: '#7', ref: 'proj#7', title: 't', project: 'proj', state: 'TESTING', round: 2, pending: null }
  const live = { status: 'working', action: '寫程式', target: 'src/a.ts', isDebugging: true, minutes: 6, background: null }
  assert.deepEqual(captionOf('builder', { ...it, live }, [it]), { main: '#7 · 寫程式（除錯中） · 6 分', sub: 'src/a.ts', title: 'proj#7　src/a.ts' })
  const waiting = { status: 'waiting', action: '等待', target: 'sleep 30', isDebugging: false, minutes: 0, background: { action: '測試中', target: '全量測試', minutes: 12, expected: 40 } }
  assert.deepEqual(captionOf('tester', { ...it, live: waiting }, [it]), { main: '#7 · 等待 · 12 分', sub: '全量測試 · 上次 40 分', title: 'proj#7　全量測試 · 上次 40 分' })
  assert.deepEqual(captionOf('office', undefined, [it, it]), { main: '2 件等你', sub: null, title: '' })
  assert.equal(captionOf('office', undefined, []).main, '沒有待辦')
  assert.deepEqual(captionOf('tester', undefined, [it, { ...it, num: '#8', ref: 'proj#8' }]), { main: '#7 等 2 件 · 待命', sub: '目前沒有 agent 在執行', title: 'proj#7、proj#8' })
  assert.equal(captionOf('tester', undefined, []), null)
  assert.deepEqual(folderText(it), { proj: 'proj', num: '#7', state: 'TESTING · R2', title: 'proj#7　t\nTESTING\n返工 2 輪' })
  assert.equal(folderText({ ...it, round: 0, pending: 3 }).state, '等裁決 #3')
})

test('the second floor is laid out like the first, in the same place: its rooms overlap none of their own floor', () => {
  const up = layout(ROOMS).filter(r => r.floor === 2)
  assert.deepEqual(up.map(r => r.key), ['bearRoom', 'duckRoom', 'myRoom', 'council', 'meeting', 'lift2'])
  for (const a of up) for (const b of up) if (a !== b) assert.ok(a.x1 <= b.x0 || b.x1 <= a.x0 || a.z1 <= b.z0 || b.z1 <= a.z0, `${a.key} and ${b.key}`)
  // The lift is at the same place on both floors, and the meeting room has its table.
  const [l1, l2] = ['lift', 'lift2'].map(k => layout(ROOMS).find(r => r.key === k))
  assert.deepEqual([l2.x0, l2.x1, l2.z0, l2.z1], [l1.x0, l1.x1, l1.z0, l1.z1])
  assert.equal(up.find(r => r.key === 'meeting').kind, 'table')
})

test('bossesOf puts the two bosses at the far end of the lounge, side by side, each faced by its place to greet before it', () => {
  const { mid, bosses, stands, door } = bossesOf(plan)
  assert.equal(mid, room.lounge.cx)
  assert.ok(isDoorOf(room.lounge, door))
  assert.ok(bosses.bear.x < mid && mid < bosses.duck.x)
  for (const who of ['bear', 'duck']) {
    const [i, s] = [bosses[who], stands[who]]
    assert.equal(roomAt(plan, i), room.lounge, who)
    assert.equal(roomAt(plan, s), room.lounge, who)
    // The boss is by the far wall; whoever greets it stands between it and the door.
    assert.ok(Math.abs(i.z - room.lounge.farZ) < 0.6 && s.x === i.x, who)
    assert.ok(Math.abs(s.z - room.lounge.doorZ) < Math.abs(i.z - room.lounge.doorZ) - 0.5, who)
    assert.ok(Math.abs(Math.atan2(i.x - s.x, i.z - s.z) - s.face) < 1e-9, who)
    // Whoever comes in by the door to greet passes clear of both bosses.
    for (const other of ['bear', 'duck']) {
      const b = bosses[other]
      const k = Math.max(0, Math.min(1, ((b.x - door.x) * (s.x - door.x) + (b.z - door.z) * (s.z - door.z)) / ((s.x - door.x) ** 2 + (s.z - door.z) ** 2)))
      assert.ok(Math.hypot(door.x + k * (s.x - door.x) - b.x, door.z + k * (s.z - door.z) - b.z) > 0.3, `${who} past ${other}`)
    }
    for (const r of plan.filter(x => x.seat)) {
      const path = routeFrom(plan, r.seat, room.lounge, s)
      assert.deepEqual(path[path.length - 1], s)
      assert.ok(path.some(p => isDoorOf(room.lounge, p)), r.key)
    }
  }
})
