import { expect, test } from 'claude-code/testing'

import {
  backgroundAfter, canonical, classify, errorClass, finalOf, fingerprints, itemFrom, liveTick, normalizeError, officeCall, parseThread, redact, sha256,
  shownSeat,
} from './register'

const PANE = {
  plugin: 'huddle-board',
  component: 'Pane',
  requestId: 'huddle-board',
  props: {
    title: 'Huddle office',
    isFocused: false,
    bodyColumns: 120,
    placement: 'dock',
    scroll: { offset: 0, bodyRows: 40 },
    view: {},
  },
} as const

test('classify maps tools to actions', async () => {
  expect(classify('Edit', { file_path: 'C:\\Users\\x\\huddle-workspace\\worktrees\\a-1\\src\\a.ts' })).toEqual({
    action: '寫程式', target: 'src/a.ts', isTest: false,
  })
  expect(classify('Bash', { command: 'cd frontend && npx vitest run a.test.ts' }).action).toBe('測試中')
  expect(classify('Bash', { command: 'git -C /w commit -m "x"' }).action).toBe('commit')
  expect(classify('Read', { file_path: '/r/Supervisor-Agent/plan.md' }).target).toBe('plan.md')
})

test('classify shows a command that only waits for background work as waiting', async () => {
  const waiting = { action: '等待', target: '背景工作的結果', isTest: false }
  expect(classify('Bash', { command: `timeout 175 bash -c 'until [ -s "C:/tmp/tasks/x.output" ]; do sleep 2; done'` })).toEqual(waiting)
  expect(classify('Bash', { command: 'until [ -s "C:/tmp/pytest.output" ]; do sleep 5; done; tail -n 5 x' })).toEqual(waiting)
  expect(classify('Bash', { command: 'sleep 1; echo waiting' })).toEqual(waiting)
  expect(classify('Bash', { command: 'while kill -0 123; do sleep 1; done' })).toEqual(waiting)
  // A real command that happens to mention one of the words is not a wait.
  expect(classify('Bash', { command: 'npx vitest run src/until.test.ts' }).action).toBe('測試中')
  expect(classify('Bash', { command: 'git -C /w log --oneline' }).action).toBe('看 diff')
})

test('classify names Huddle\'s test runner by what it runs', async () => {
  const run = (rest: string) => classify('Bash', { command: `pwsh -NoProfile -File 'C:\\Users\\x\\Supervisor-Agent\\scripts\\run-tests.ps1' -Id 'a-1' ${rest}` })
  expect(run('-Tier full')).toEqual({ action: '測試中', target: '全量測試', isTest: true })
  expect(run("-Tier 'fast'").target).toBe('快速驗證')
  expect(run('-Baseline').target).toBe('基準測試')
})

test('a command moved to the background is what the seat waits for, until a wait on it comes back', async () => {
  const tests = { action: '測試中', target: '全量測試', isTest: true }
  const wait = { action: '等待', target: '背景工作的結果', isTest: false }
  const started = Date.parse('2026-12-18T08:00:00.000Z')
  // The engine moved the test run to the background after it ran past its time.
  const bg = backgroundAfter(null, tests, 'pwsh run-tests.ps1', { result: { backgroundTaskId: 'bt0n7ev' } }, true, started).background
  expect(bg).toEqual({ id: 'bt0n7ev', action: '測試中', target: '全量測試', since: '2026-12-18T08:00:00.000Z' })
  if (!bg) return
  // Polling that times out, a wait that is itself moved to the background, a wait on something else: still running.
  expect(backgroundAfter(bg, wait, 'timeout 170 bash -c \'until [ -s "t/tasks/bt0n7ev.output" ]; do sleep 2; done\'', { result: {} }, false, 0)).toEqual({})
  expect(backgroundAfter(bg, wait, 'until [ -s "t/tasks/bt0n7ev.output" ]; do sleep 2; done', { result: { backgroundTaskId: 'b9a416t' } }, true, 0)).toEqual({})
  expect(backgroundAfter(bg, wait, 'sleep 170; ls test-runs', { result: {} }, true, 0)).toEqual({})
  // An ordinary command in between changes nothing either.
  expect(backgroundAfter(bg, { action: '閱讀', target: 'x', isTest: false }, '', { result: {} }, true, 0)).toEqual({})
  // The wait that names the task came back by itself: it is over.
  expect(backgroundAfter(bg, wait, 'until [ -s "t/tasks/bt0n7ev.output" ]; do sleep 2; done', { result: {} }, true, 0)).toEqual({ background: null })

  const seat = { role: 'tester', item: 'a-1', status: 'working', action: '等待', target: '背景工作的結果', isDebugging: false, since: '2026-12-18T08:12:30.000Z', summary: '', background: bg } as const
  expect(shownSeat(seat)).toEqual({ ...seat, target: '全量測試', since: '2026-12-18T08:00:00.000Z' })
  expect(shownSeat({ ...seat, status: 'waiting', action: '等背景工作' }).target).toBe('全量測試')
  // Doing something else meanwhile: that is what shows.
  expect(shownSeat({ ...seat, action: '閱讀', target: 'log' }).target).toBe('log')
  expect(shownSeat({ ...seat, background: null }).since).toBe('2026-12-18T08:12:30.000Z')
})

test('after a reload, a tool call still says which item it is for, and a wait still shows something runs', async () => {
  expect(itemFrom({ file_path: 'C:\\Users\\x\\Supervisor-Agent\\office\\work\\acme-supportdesk-653\\brief.md' })).toBe('acme-supportdesk-653')
  expect(itemFrom({ command: 'git -C "C:/Users/x/huddle-workspace/worktrees/corp-ops-inv-payment-ingest-6" rev-parse HEAD' })).toBe('corp-ops-inv-payment-ingest-6')
  expect(itemFrom({ command: 'tail -n 5 office/work/a-1/test-runs/x.log' })).toBe('a-1')
  expect(itemFrom({ command: 'ls office/work' })).toBe(null)
  expect(itemFrom({ pattern: 'worktrees/a-1' })).toBe(null)

  const wait = { action: '等待', target: '背景工作的結果', isTest: false }
  const cmd = 'timeout 170 bash -c \'until [ -s "C:/t/tasks/bt0n7ev.output" ]; do sleep 2; done\''
  const started = Date.parse('2026-12-18T08:40:00.000Z')
  // Still running when the wait gave up, or when the wait was itself moved to the background.
  expect(backgroundAfter(null, wait, cmd, { result: {} }, false, started).background).toEqual({ id: 'bt0n7ev', action: '執行', target: '背景工作', since: '2026-12-18T08:40:00.000Z' })
  expect(backgroundAfter(null, wait, cmd, { result: { backgroundTaskId: 'zz' } }, true, started).background?.id).toBe('bt0n7ev')
  // It came back by itself: the task is over already, and a plain sleep names no task.
  expect(backgroundAfter(null, wait, cmd, { result: {} }, true, started)).toEqual({})
  expect(backgroundAfter(null, wait, 'sleep 30', { result: {} }, false, started)).toEqual({})
})

test('redact hides tokens and URL queries', async () => {
  expect(redact('curl https://h/x?sig=abc&k=1')).toBe('curl https://h/x?…')
  expect(redact('TEAMS_WEBHOOK=https://secret')).toBe('TEAMS_WEBHOOK=***')
  expect(redact('-H "Authorization: Bearer abc"')).toContain('Bearer ***')
})

test('officeCall finds the script and the work item', async () => {
  expect(officeCall('pwsh -NoProfile -File scripts/loop-complete.ps1 -Id acme-supportdesk-476 -Agent tester')).toEqual({
    script: 'loop-complete', item: 'acme-supportdesk-476',
  })
  expect(officeCall('pwsh -NoProfile -File scripts/huddle-take.ps1 -Ref "acme/SupportDesk#477"')).toEqual({
    script: 'huddle-take', item: 'acme-supportdesk-477',
  })
  expect(officeCall('git status')).toBe(null)
})

test('parseThread reads entries and drops refs lines', async () => {
  const t = '# t\n\n### [2026-11-16 11:53] reviewer → office-manager · done\n必須修 0 項\nrefs: review-report.md\n\n### [2026-11-16 11:53] office-manager → user · state\nREVIEW -> READY\n'
  const out = parseThread(t)
  expect(out.length).toBe(2)
  expect(out[0]).toEqual({ at: '2026-11-16 11:53', from: 'reviewer', to: 'office-manager', kind: 'done', text: '必須修 0 項' })
  expect(out[1]?.text).toBe('REVIEW -> READY')
})

test('finalOf reads the summary and a blocked outcome', async () => {
  expect(finalOf('x\n```yaml\noutcome: blocked\nsummary: "no node_modules"\n```')).toEqual({ summary: 'no node_modules', isBlocked: true, isFinal: true })
  expect(finalOf('outcome: done\nsummary: ok').isBlocked).toBe(false)
})

test('the board shows a builder writing code', async ($, on) => {
  const files: Record<string, string> = {
    'office/work/a-1/status.json': '{"state":"BUILDING","title":"Fix tests"}',
  }
  let draws = 0
  on('process.run', (_, e) => {
    if (e.argv.join(' ') === 'pwsh -NoProfile -File scripts/vault-live.ps1') draws++

    return { value: { exitCode: 0, stdout: '', stderr: '', isStdoutTruncated: false, isStderrTruncated: false } }
  })
  on('command.register', () => ({ value: { command: 'huddle-board' } }))
  on('ui.open', () => ({ value: { isPlaced: true } }))
  on('clock.after', () => ({ value: undefined }))
  on('clock.every', () => ({ value: undefined }))
  // The engine hands the path on resolved against the working directory.
  const rel = (p: string) => p.split('\\').join('/').replace(/^.*?(?=office\/)/, '')
  on('fs.exists', (_, e) => {
    const p = rel(e.path)

    return { value: p === 'office/work' || p === 'office/work/a-1' || p in files }
  })
  on('fs.read', (_, e) => ({ value: files[rel(e.path)] ?? '' }))
  on('fs.write', (_, e) => {
    files[rel(e.path)] = e.text

    return { value: undefined }
  })
  on('fs.list', () => ({ value: [] }))
  on('agent.list', () => ({ value: [] }))
  on('session.start', (_, e) => ({ cwd: e.cwd }))
  on('agent.spawn', () => ({ model: 'm', agentId: 'ag1' }))
  on('tool.call', () => ({ result: {} }))

  await $.session.start({ cwd: '/', surface: 'terminal', isInteractive: true })
  await $.agent.spawn({ prompt: '{ "id": "a-1", "builderMode": "implement" }', subagentType: 'builder', description: 'Implement #1' } as never)
  await $.tool.call({ tool: 'Edit', file_path: 'src/a.ts', old_string: 'a', new_string: 'b', agentId: 'ag1' })

  const ui = await $.ui.mount({ ...PANE, surface: 'terminal' })
  expect((await ui.find({ type: 'Text', text: /Builder/ }))?.text).toContain('寫程式')
  expect((await ui.find({ type: 'Text', text: /^a-1/ }))?.text).toContain('a-1')
  await ui.unmount()

  expect(files['office/work/a-1/events.jsonl']?.split('\n').filter(Boolean).length).toBe(2)

  // The live line for the vault: one file per item and one redraw per tick while an agent works.
  await liveTick($ as never)
  const live = JSON.parse(files['office/work/a-1/live.json'] ?? '{}') as Record<string, unknown>
  expect(live.role).toBe('builder')
  expect(live.status).toBe('working')
  expect(live.action).toBe('寫程式')
  expect(live.target).toBe('src/a.ts')
  expect(typeof live.beat).toBe('string')
  expect(draws).toBe(1)
  // Nothing a card says changed: the file is refreshed, the overview is not redrawn.
  await liveTick($ as never)
  expect(draws).toBe(1)
})

test('finalOf tells a hand-back from a pause', async () => {
  expect(finalOf('outcome: done\nsummary: ok').isFinal).toBe(true)
  expect(finalOf('Waiting for the full test run in the background.').isFinal).toBe(false)
})

test('a builder that stops for its own background work is waiting, not done', async ($, on) => {
  const files: Record<string, string> = {
    'office/work/a-1/status.json': '{"state":"BUILDING","title":"Fix tests"}',
  }
  on('command.register', () => ({ value: { command: 'huddle-board' } }))
  on('ui.open', () => ({ value: { isPlaced: true } }))
  on('clock.after', () => ({ value: undefined }))
  on('clock.every', () => ({ value: undefined }))
  const rel = (p: string) => p.split('\\').join('/').replace(/^.*?(?=office\/)/, '')
  on('fs.exists', (_, e) => {
    const p = rel(e.path)

    return { value: p === 'office/work' || p === 'office/work/a-1' || p in files }
  })
  on('fs.read', (_, e) => ({ value: files[rel(e.path)] ?? '' }))
  on('fs.write', (_, e) => {
    files[rel(e.path)] = e.text

    return { value: undefined }
  })
  on('fs.list', () => ({ value: [] }))
  on('agent.list', () => ({ value: [] }))
  on('session.start', (_, e) => ({ cwd: e.cwd }))
  on('agent.spawn', () => ({ model: 'm', agentId: 'ag1' }))
  on('turn.complete', (_, e) => ({ text: e.answer }))

  await $.session.start({ cwd: '/', surface: 'terminal', isInteractive: true })
  await $.agent.spawn({ prompt: '{ "id": "a-1", "builderMode": "implement" }', subagentType: 'builder', description: 'Implement #1' } as never)
  await $.turn.complete({ answer: 'The suite runs in the background; I will continue when it ends.', durationMs: 5, isAborted: false, turnId: 't1', agentId: 'ag1', reason: 'answer' })

  let ui = await $.ui.mount({ ...PANE, surface: 'terminal' })
  const builder = (await ui.find({ type: 'Text', text: /Builder/ }))?.text ?? ''
  expect(builder).toContain('等背景工作')
  expect(builder).not.toContain('完成')
  await ui.unmount()

  await $.turn.complete({ answer: '```yaml\noutcome: done\nsummary: "all green"\n```', durationMs: 5, isAborted: false, turnId: 't2', agentId: 'ag1', reason: 'answer' })
  ui = await $.ui.mount({ ...PANE, surface: 'terminal' })
  expect((await ui.find({ type: 'Text', text: /Builder/ }))?.text).toContain('完成')
  await ui.unmount()

  const kinds = (files['office/work/a-1/events.jsonl'] ?? '').split('\n').filter(Boolean).map(l => JSON.parse(l).kind)
  expect(kinds).toEqual(['spawn', 'pause', 'done'])
})

test('two builders at once each keep their own line: one handing back does not wipe out the other', async ($, on) => {
  const files: Record<string, string> = {
    'office/work/a-1/status.json': '{"state":"BUILDING","title":"One"}',
    'office/work/b-2/status.json': '{"state":"BUILDING","title":"Two"}',
  }
  on('command.register', () => ({ value: { command: 'huddle-board' } }))
  on('ui.open', () => ({ value: { isPlaced: true } }))
  on('clock.after', () => ({ value: undefined }))
  on('clock.every', () => ({ value: undefined }))
  on('process.run', () => ({ value: { code: 0, stdout: '', stderr: '' } }))
  const rel = (p: string) => p.split('\\').join('/').replace(/^.*?(?=office\/)/, '')
  on('fs.exists', (_, e) => {
    const p = rel(e.path)

    return { value: ['office/work', 'office/work/a-1', 'office/work/b-2'].includes(p) || p in files }
  })
  on('fs.read', (_, e) => ({ value: files[rel(e.path)] ?? '' }))
  on('fs.write', (_, e) => {
    files[rel(e.path)] = e.text

    return { value: undefined }
  })
  on('fs.list', () => ({ value: [] }))
  on('agent.list', () => ({ value: [] }))
  on('session.start', (_, e) => ({ cwd: e.cwd }))
  let spawned = 0
  on('agent.spawn', () => ({ model: 'm', agentId: `ag${++spawned}` }))
  on('turn.complete', (_, e) => ({ text: e.answer }))
  const live = (id: string) => JSON.parse(files[`office/work/${id}/live.json`] ?? '{}') as Record<string, unknown>
  const turn = (agentId: string, answer: string) =>
    $.turn.complete({ answer, durationMs: 5, isAborted: false, turnId: `t-${agentId}-${answer.length}`, agentId, reason: 'answer' })

  await $.session.start({ cwd: '/', surface: 'terminal', isInteractive: true })
  await $.agent.spawn({ prompt: '{ "id": "a-1" }', subagentType: 'builder', description: 'Rework #1' } as never)
  await $.agent.spawn({ prompt: '{ "id": "b-2" }', subagentType: 'builder', description: 'Rework #2' } as never)
  // The second one stops for the test run it left in the background; then the first hands back.
  await turn('ag2', 'The suite runs in the background; I will continue when it ends.')
  await turn('ag1', '```yaml\noutcome: done\nsummary: "all green"\n```')
  // The seat on the board still shows the one that is not finished. (The pane is mounted first: the
  // test's $ can read the state only after that.)
  const ui = await $.ui.mount({ ...PANE, surface: 'terminal' })
  expect((await ui.find({ type: 'Text', text: /Builder/ }))?.text).toContain('等背景工作')
  await ui.unmount()
  await liveTick($ as never)
  expect(live('a-1').status).toBe('done')
  expect(live('b-2')).toMatchObject({ role: 'builder', status: 'waiting', action: '等背景工作' })

  // A later tick still writes the waiting one, and no longer touches the item that was handed back.
  const before = files['office/work/a-1/live.json']
  files['office/work/b-2/live.json'] = '{}'
  await (await $.ui.mount({ ...PANE, surface: 'terminal' })).unmount()
  await liveTick($ as never)
  expect(live('b-2').status).toBe('waiting')
  expect(files['office/work/a-1/live.json']).toBe(before)

  await turn('ag2', '```yaml\noutcome: done\nsummary: "done too"\n```')
  await (await $.ui.mount({ ...PANE, surface: 'terminal' })).unmount()
  await liveTick($ as never)
  expect(live('b-2').status).toBe('done')
})

test('canonical JSON does not depend on key order', async () => {
  expect(canonical({ b: 1, a: { d: [2, { y: 1, x: 2 }], c: 'x' } })).toBe('{"a":{"c":"x","d":[2,{"x":2,"y":1}]},"b":1}')
  expect(canonical({ a: undefined, b: null })).toBe('{"b":null}')
  expect(await sha256('abc')).toBe('ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad')
})

test('the same input gives the same fingerprint, whatever the envelope says', async () => {
  const one = await fingerprints('Read', { file_path: 'a.ts', tool: 'Read', tool_use_id: 'tu1', agentId: 'ag1' }, { text: 'x' })
  const two = await fingerprints('Read', { tool_use_id: 'tu2', file_path: 'a.ts' }, { text: 'x' })
  expect(one.inHash).toBe(two.inHash)
  expect(one.outHash).toBe(two.outHash)
  expect(one.callId).toBe('tu1')
  expect(one.errHash).toBeUndefined()
  // Another file, or another tool with the same input, is another call.
  expect((await fingerprints('Read', { file_path: 'b.ts' }, { text: 'x' })).inHash).not.toBe(one.inHash)
  expect((await fingerprints('Grep', { file_path: 'a.ts' }, { text: 'x' })).inHash).not.toBe(one.inHash)
  // A changed result is another result.
  expect((await fingerprints('Read', { file_path: 'a.ts' }, { text: 'y' })).outHash).not.toBe(one.outHash)
})

test('an error keeps its meaning and loses what changes from run to run', async () => {
  const a = await fingerprints('Bash', { command: 'pytest' }, { isError: true, text: 'Exit code 1\n2026-12-21T06:00:01Z FAILED tests/a.py::t - AssertionError at /tmp/pytest-12/x (0.52s) id 3f2a9c1e5b7d' })
  const b = await fingerprints('Bash', { command: 'pytest' }, { isError: true, text: 'Exit code 1\n2026-12-21T07:13:44Z FAILED tests/a.py::t - AssertionError at /tmp/pytest-99/x (1.2s) id 77aa00bb11cc' })
  const c = await fingerprints('Bash', { command: 'pytest' }, { isError: true, text: 'Exit code 1\n2026-12-21T07:13:44Z FAILED tests/b.py::t - AssertionError' })
  expect(a.errHash).toBe(b.errHash)
  expect(a.errHash).not.toBe(c.errHash)
  expect(a.errClass).toBe('assertion')
  expect(a.outHash).toBeUndefined()
  expect(normalizeError('at 12:01:02 took 340ms')).toBe('at <time> took <dur>')
  // A refused call is an error of its own kind.
  const denied = await fingerprints('Bash', { command: 'git push' }, { deny: 'G3 needs approval' })
  expect(denied.errClass).toBe('denied')
  expect(errorClass('HTTP 429 Too Many Requests', false)).toBe('rate_limit')
  expect(errorClass('Permission denied (publickey)', false)).toBe('permission')
  expect(errorClass('something odd', false)).toBe('unknown')
})
