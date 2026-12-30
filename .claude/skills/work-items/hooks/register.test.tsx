import { expect, test } from 'claude-code/testing'

const PANE = {
  plugin: 'work-items',
  component: 'Pane',
  requestId: 'work-items',
  props: {
    title: 'Work items',
    isFocused: false,
    bodyColumns: 100,
    placement: 'dock',
    scroll: { offset: 0, bodyRows: 40 },
    view: {},
  },
} as const

const item = (reference: string, title: string, openMrs: { iid: number; draft: boolean }[]) => ({
  reference,
  project: reference.split('#')[0],
  title,
  severitySource: 'priority::medium (fallback)',
  idleDays: 3,
  dueDate: null,
  webUrl: `https://gitlab.example/${reference}`,
  openMrs: openMrs.map(m => ({ ...m, webUrl: `https://gitlab.example/mr/${m.iid}` })),
})

// What brief-json.ps1 prints; the hooks here stand for the engine beneath the mod.
const start = async ($: any, on: any, brief: unknown) => {
  const statuses: string[] = []
  on('command.register', () => ({ value: { command: 'work-items' } }))
  on('ui.open', () => ({ value: { isPlaced: true } }))
  on('ui.status', (_: unknown, e: { text?: string }) => {
    if (e.text) statuses.push(e.text)

    return { value: undefined }
  })
  on('clock.after', () => ({ value: undefined }))
  on('clock.every', () => ({ value: undefined }))
  on('session.start', (_: unknown, e: { cwd: string }) => ({ cwd: e.cwd }))
  on('process.run', () => ({
    value: { exitCode: 0, stdout: JSON.stringify(brief), stderr: '' },
  }))

  await $.session.start({ cwd: '/', surface: 'terminal', isInteractive: true })
  await $.command.run({ command: 'work-items', args: '' })
  // The command starts the refresh without waiting for it.
  for (let i = 0; i < 50 && !statuses.some(s => !s.includes('loading')); i++) {
    await new Promise(resolve => setTimeout(resolve, 10))
  }

  return statuses
}

test('items with an open MR are listed in a section of their own, keeping their rank', async ($, on) => {
  const statuses = await start($, on, {
    ok: true,
    fetchedAt: '2026-11-12 17:30',
    host: 'gitlab.example',
    mrLookupFailed: [],
    items: [
      item('g/SupportDesk#472', 'Fix widget', [{ iid: 558, draft: false }]),
      item('g/SupportDesk#477', 'Quota threshold', []),
      item('g/portal#407', 'PDF exports', [{ iid: 514, draft: true }]),
      item('g/portal#581', 'Log rotator', []),
    ],
  })

  expect(statuses[statuses.length - 1]).toBe('📋 2 to do · 2 in MR · top: SupportDesk#477 (medium, idle 3d)')

  const ui = await $.ui.mount({ ...PANE, surface: 'terminal' })
  const texts = (await ui.findAll({ type: 'Text' })).map(t => t.text ?? '')
  const at = (pattern: RegExp) => texts.findIndex(t => pattern.test(t))

  const todo = at(/To do, no open MR \(2\)/)
  const inMr = at(/MR open, waiting for review or merge \(2\)/)
  expect(todo).toBeGreaterThan(-1)
  expect(inMr).toBeGreaterThan(todo)
  // Rank numbers are the places in the one ranked list, so each section has gaps.
  expect(at(/^2\. SupportDesk#477/)).toBeGreaterThan(todo)
  expect(at(/^2\. SupportDesk#477/)).toBeLessThan(inMr)
  expect(at(/^4\. portal#581/)).toBeLessThan(inMr)
  expect(at(/^1\. SupportDesk#472.*MR !558$/)).toBeGreaterThan(inMr)
  expect(at(/^3\. portal#407.*MR !514 \(draft\)$/)).toBeGreaterThan(inMr)
  await ui.unmount()
})

test('with no open MR anywhere the pane is the single list it always was', async ($, on) => {
  const statuses = await start($, on, {
    ok: true,
    fetchedAt: '2026-11-12 17:30',
    host: 'gitlab.example',
    // A brief from before the MR lookup existed: no openMrs, no mrLookupFailed.
    items: [item('g/SupportDesk#477', 'Quota threshold', [])].map(({ openMrs, ...rest }) => rest),
  })

  expect(statuses[statuses.length - 1]).toBe('📋 1 open · top: SupportDesk#477 (medium, idle 3d)')

  const ui = await $.ui.mount({ ...PANE, surface: 'terminal' })
  const texts = (await ui.findAll({ type: 'Text' })).map(t => t.text ?? '')
  expect(texts.some(t => /To do, no open MR|MR open, waiting/.test(t))).toBe(false)
  expect(texts.some(t => /^1\. SupportDesk#477/.test(t))).toBe(true)
  await ui.unmount()
})

test('a failed MR lookup is said, not hidden', async ($, on) => {
  await start($, on, {
    ok: true,
    fetchedAt: '2026-11-12 17:30',
    host: 'gitlab.example',
    mrLookupFailed: ['g/portal#581'],
    items: [
      item('g/SupportDesk#472', 'Fix widget', [{ iid: 558, draft: false }]),
      item('g/portal#581', 'Log rotator', []),
    ],
  })

  const ui = await $.ui.mount({ ...PANE, surface: 'terminal' })
  const note = await ui.find({ type: 'Text', text: /MR lookup failed/ })
  expect(note?.text).toBe('MR lookup failed for portal#581; shown as having no open MR, not confirmed.')
  await ui.unmount()
})

test('items in my personal projects are listed last, in a section of their own', async ($, on) => {
  const statuses = await start($, on, {
    ok: true,
    fetchedAt: '2026-11-20 14:30',
    host: 'gitlab.example',
    mrLookupFailed: [],
    items: [
      item('g/SupportDesk#472', 'Fix widget', [{ iid: 558, draft: false }]),
      item('g/SupportDesk#477', 'Quota threshold', []),
      { ...item('me/sandbox#5', 'Median', []), lane: 'personal' },
      { ...item('me/sandbox#6', 'Variance', [{ iid: 4, draft: false }]), lane: 'personal' },
    ],
  })

  // The status line is about assigned work; personal items are only counted.
  expect(statuses[statuses.length - 1]).toBe(
    '📋 1 to do · 1 in MR · top: SupportDesk#477 (medium, idle 3d) · 2 personal',
  )

  const ui = await $.ui.mount({ ...PANE, surface: 'terminal' })
  const texts = (await ui.findAll({ type: 'Text' })).map(t => t.text ?? '')
  const at = (pattern: RegExp) => texts.findIndex(t => pattern.test(t))

  expect(at(/To do, no open MR \(1\)/)).toBeGreaterThan(-1)
  const inMr = at(/MR open, waiting for review or merge \(1\)/)
  const personal = at(/^Personal projects \(2\)$/)
  expect(personal).toBeGreaterThan(inMr)
  expect(at(/^1\. SupportDesk#472.*MR !558$/)).toBeLessThan(personal)
  expect(at(/^3\. sandbox#5 \[medium\] idle 3d$/)).toBeGreaterThan(personal)
  expect(at(/^4\. sandbox#6.*MR !4$/)).toBeGreaterThan(personal)
  await ui.unmount()
})

test('"every open ... has an open MR" covers assigned work only when personal items are listed', async ($, on) => {
  const statuses = await start($, on, {
    ok: true,
    fetchedAt: '2026-11-20 15:30',
    host: 'gitlab.example',
    mrLookupFailed: [],
    items: [
      item('g/SupportDesk#472', 'Fix widget', [{ iid: 558, draft: false }]),
      { ...item('me/sandbox#5', 'Median', []), lane: 'personal' },
    ],
  })

  expect(statuses[statuses.length - 1]).toBe('📋 0 to do · 1 in MR · 1 personal')

  const ui = await $.ui.mount({ ...PANE, surface: 'terminal' })
  const texts = (await ui.findAll({ type: 'Text' })).map(t => (t.text ?? '').trim())
  expect(texts).toContain('None: every open assigned work item already has an open MR.')
  await ui.unmount()
})

test('the personal section stays, empty, when personal projects are configured and none has an item', async ($, on) => {
  const statuses = await start($, on, {
    ok: true,
    fetchedAt: '2026-11-23 09:40',
    host: 'gitlab.example',
    personalLane: true,
    mrLookupFailed: [],
    items: [item('g/SupportDesk#472', 'Fix widget', [{ iid: 558, draft: false }])],
  })

  // Nothing personal to count, so the status line says nothing about it.
  expect(statuses[statuses.length - 1]).toBe('📋 0 to do · 1 in MR')

  const ui = await $.ui.mount({ ...PANE, surface: 'terminal' })
  const texts = (await ui.findAll({ type: 'Text' })).map(t => (t.text ?? '').trim())
  const personal = texts.indexOf('Personal projects (0)')
  expect(personal).toBeGreaterThan(texts.findIndex(t => /^1\. SupportDesk#472/.test(t)))
  expect(texts[personal + 1]).toBe('No open item in my personal projects is assigned to me.')
  expect(texts).toContain('None: every open work item already has an open MR.')
  await ui.unmount()
})

test('without personal projects configured there is no personal section', async ($, on) => {
  await start($, on, {
    ok: true,
    fetchedAt: '2026-11-23 09:40',
    host: 'gitlab.example',
    personalLane: false,
    mrLookupFailed: [],
    items: [item('g/SupportDesk#477', 'Quota threshold', [])],
  })

  const ui = await $.ui.mount({ ...PANE, surface: 'terminal' })
  const texts = (await ui.findAll({ type: 'Text' })).map(t => t.text ?? '')
  expect(texts.some(t => /Personal projects/.test(t))).toBe(false)
  await ui.unmount()
})

test('an item the Huddle office took shows a progress bar and its state', async ($, on) => {
  await start($, on, {
    ok: true,
    fetchedAt: '2026-11-20 16:00',
    host: 'gitlab.example',
    mrLookupFailed: [],
    items: [
      { ...item('g/SupportDesk#472', 'Fix widget', [{ iid: 558, draft: false }]), officeState: 'DELIVERED', officeStage: 'DELIVERED' },
      { ...item('g/SupportDesk#477', 'Quota threshold', []), officeState: 'BRIEFED', officeStage: 'BRIEFED' },
      { ...item('g/SupportDesk#480', 'Paused build', []), officeState: 'BLOCKED', officeStage: 'TESTING' },
      { ...item('g/SupportDesk#481', 'Just registered', []), officeState: 'NEW', officeStage: 'NEW' },
      // Never taken: no bar at all. `null` is what brief-json.ps1 prints for it.
      { ...item('g/portal#581', 'Log rotator', []), officeState: null, officeStage: null },
    ],
  })

  const ui = await $.ui.mount({ ...PANE, surface: 'terminal' })
  const texts = (await ui.findAll({ type: 'Text' })).map(t => t.text ?? '')
  const line = (ref: string) => texts.find(t => t.includes(ref)) ?? ''

  expect(line('SupportDesk#472')).toMatch(/MR !558 · █████ DELIVERED$/)
  expect(line('SupportDesk#477')).toMatch(/idle 3d · █░░░░ BRIEFED$/)
  // A held item keeps the bar of the stage it was held at and says that it is held.
  expect(line('SupportDesk#480')).toMatch(/ · ███░░ BLOCKED$/)
  expect(line('SupportDesk#481')).toMatch(/ · ░░░░░ NEW$/)
  expect(line('portal#581')).toMatch(/idle 3d$/)
  await ui.unmount()
})

test('Jira issues assigned to me are listed in a section of their own', async ($, on) => {
  const statuses = await start($, on, {
    ok: true,
    fetchedAt: '2026-11-18 10:30',
    host: 'gitlab.example',
    mrLookupFailed: [],
    items: [item('g/SupportDesk#477', 'Quota threshold', [])],
    jira: {
      host: 'jira.example',
      error: null,
      total: 2,
      issues: [
        {
          key: 'SUPDEV-110',
          title: 'Portal search',
          status: 'In Progress',
          priority: 'High',
          idleDays: 2,
          dueDate: null,
          webUrl: 'https://jira.example/browse/SUPDEV-110',
          gitlab: 'g/SupportDesk#477',
        },
        {
          key: 'SUPDEV-111',
          title: 'Report export',
          status: 'Open',
          priority: 'Medium',
          idleDays: 5,
          dueDate: '2026-12-01',
          webUrl: 'https://jira.example/browse/SUPDEV-111',
          gitlab: null,
        },
      ],
    },
  })

  expect(statuses[statuses.length - 1]).toBe('📋 1 open · top: SupportDesk#477 (medium, idle 3d) · Jira 2')

  const ui = await $.ui.mount({ ...PANE, surface: 'terminal' })
  const texts = (await ui.findAll({ type: 'Text' })).map(t => t.text ?? '')
  const at = (pattern: RegExp) => texts.findIndex(t => pattern.test(t))
  const jira = at(/^Jira, assigned to me \(2\)$/)
  expect(jira).toBeGreaterThan(at(/^1\. SupportDesk#477/))
  expect(at(/^SUPDEV-110 \[In Progress, High\] idle 2d · SupportDesk#477$/)).toBeGreaterThan(jira)
  expect(at(/^SUPDEV-111 \[Open, Medium\] idle 5d · due 2026-12-01$/)).toBeGreaterThan(jira)
  await ui.unmount()
})

test('a Jira read that failed is said, and the GitLab list stays', async ($, on) => {
  const statuses = await start($, on, {
    ok: true,
    fetchedAt: '2026-11-18 10:30',
    host: 'gitlab.example',
    items: [item('g/SupportDesk#477', 'Quota threshold', [])],
    jira: { host: 'jira.example', error: 'Environment variable X is not set.', total: 0, issues: [] },
  })

  expect(statuses[statuses.length - 1]).toBe('📋 1 open · top: SupportDesk#477 (medium, idle 3d) · Jira ?')

  const ui = await $.ui.mount({ ...PANE, surface: 'terminal' })
  const texts = (await ui.findAll({ type: 'Text' })).map(t => t.text ?? '')
  expect(texts.some(t => /^1\. SupportDesk#477/.test(t))).toBe(true)
  expect(texts).toContain('Environment variable X is not set.')
  expect(texts.some(t => /No unresolved Jira issue/.test(t))).toBe(false)
  await ui.unmount()
})
