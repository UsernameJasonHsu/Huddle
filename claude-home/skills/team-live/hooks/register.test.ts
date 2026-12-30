import { expect, test } from 'claude-code/testing'

import { classify, clip, memberOf, messageText, redact, shownOf, teammatesOf } from './register'
import type { Listed } from './register'

const mate = (o: Partial<Listed>): Listed => ({ id: 'a1', kind: 'in_process_teammate', status: 'running', type: 'team-skeptic', name: 'skeptic', description: 'd', startTime: 1000, ...o })

test('classify names a tool call in the words the office view reads', async () => {
  expect(classify('Read', { file_path: 'C:\\Users\\x\\repo\\docs\\SPEC.md' })).toEqual({ action: '閱讀', target: 'docs/SPEC.md' })
  expect(classify('Grep', { pattern: 'maxAutoRounds' })).toEqual({ action: '搜尋', target: 'maxAutoRounds' })
  expect(classify('Edit', { file_path: '/r/src/a.ts' })).toEqual({ action: '寫程式', target: 'src/a.ts' })
  expect(classify('Bash', { command: 'cd x && npx vitest run' }).action).toBe('測試中')
  expect(classify('PowerShell', { command: 'git log --oneline' })).toEqual({ action: '執行', target: 'git log --oneline' })
  expect(classify('SendMessage', { to: 'architect', message: 'hi' })).toEqual({ action: '討論', target: '→ architect' })
  expect(classify('TaskUpdate', { taskId: '3' })).toEqual({ action: '任務清單', target: '3' })
  expect(classify('WebFetch', {})).toEqual({ action: 'WebFetch', target: '' })
})

test('a secret never reaches the file: commands and messages are redacted and clipped', async () => {
  expect(classify('Bash', { command: 'curl https://x.test/hook?key=abc123 -H "Authorization: Bearer zzz"' }).target).toBe('curl https://x.test/hook?… -H "Authorization: Bearer ***')
  expect(redact('API_TOKEN=abc password: "p w"')).toBe('API_TOKEN=*** password: ***')
  expect(messageText({ message: 'the token=abc123 leaks\n\nin  SPEC.md:140' })).toBe('the token=*** leaks in SPEC.md:140')
  expect(messageText({ message: 'x'.repeat(300) }).length).toBe(140)
  expect(clip('abcdef', 4)).toBe('abc…')
})

test('messageText takes the plain message, else the summary, else nothing', async () => {
  expect(messageText({ message: 'hello', summary: 's' })).toBe('hello')
  expect(messageText({ message: { type: 'shutdown_request' }, summary: 'asks to stop' })).toBe('asks to stop')
  expect(messageText({ message: { type: 'shutdown_request' } })).toBe('')
})

test('teammatesOf keeps the teammates that are still there, in the order they joined', async () => {
  const list = [
    mate({ id: 'b', name: 'verifier', startTime: 3000 }),
    mate({ id: 's', kind: 'local_agent', name: 'explorer' }),
    mate({ id: 'a', name: 'architect', startTime: 2000, status: 'idle' }),
    mate({ id: 'c', name: 'gone', status: 'completed' }),
    mate({ id: 'd', name: 'stopped', status: 'killed' }),
  ]
  expect(teammatesOf(list).map(a => a.name)).toEqual(['architect', 'verifier'])
  expect(teammatesOf([])).toEqual([])
})

test('memberOf shows what a working teammate does, and nothing for one that waits for a message', async () => {
  const doing = { action: '閱讀', target: 'docs/SPEC.md', since: '2026-12-22T08:00:00.000Z' }
  expect(memberOf(mate({}), doing, '2026-12-22T08:01:00.000Z')).toEqual({ name: 'skeptic', role: 'team-skeptic', status: 'working', ...doing })
  expect(memberOf(mate({ status: 'idle' }), doing, '2026-12-22T08:01:00.000Z')).toEqual({ name: 'skeptic', role: 'team-skeptic', status: 'idle', action: '', target: '', since: doing.since })
  // Nothing seen of it yet: it has worked since it started; with no name it goes by its type.
  expect(memberOf(mate({ name: undefined, startTime: Date.parse('2026-12-22T07:59:00.000Z') }), undefined, '2026-12-22T08:01:00.000Z')).toEqual({
    name: 'team-skeptic', role: 'team-skeptic', status: 'working', action: '', target: '', since: '2026-12-22T07:59:00.000Z',
  })
})

test('shownOf ignores the beat, so an unchanged team is not written again at once', async () => {
  const live = { beat: 'a', session: 's', cwd: '/', topic: 't', members: [], messages: [] }
  expect(shownOf(live)).toBe(shownOf({ ...live, beat: 'b' }))
  expect(shownOf(live)).not.toBe(shownOf({ ...live, topic: 'other' }))
})
