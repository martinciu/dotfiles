import { expect, test } from 'claude-code/testing'

const LINE = {
  plugin: 'tmux-bar-toggle',
  surface: 'terminal',
  component: 'StatusLine',
  props: { text: null, isManaged: false, isWorking: false, maxRows: 5, columns: 46 },
} as const

type World = {
  pane?: string
  // The bar's state at each reading; tmux stops answering after the last.
  bars?: string[]
  settings?: Record<string, unknown>
}

// Stands for the engine, tmux and ccstatusline; returns what the last was fed.
const world = (on: any, { pane, bars = ['on'], settings = {} }: World = {}) => {
  const fed: any[] = []
  const state = { model: 'claude-opus-5-6', asked: 0, fed }
  on('env.get', () => ({ value: pane }))
  on('session.start', (_: unknown, e: { cwd: string }) => ({ cwd: e.cwd }))
  on('session.id', () => ({ value: 'abc' }))
  on('session.cwd', () => ({ value: '/work' }))
  on('session.model', () => ({ value: state.model }))
  on('session.info', () => ({ value: { transcriptPath: '/t.jsonl' } }))
  on('session.usage', () => ({
    value: {
      startedAt: 0,
      context: { window: 1_000_000, tokens: 171_000 },
      rateLimits: [{ kind: 'seven_day', percentUsed: 2, resetsAt: '2027-01-03T09:00:00.000Z' }],
    },
  }))
  on('settings.read', () => ({ value: { autoCompactWindow: 900_000, effortLevel: 'xhigh', ...settings } }))
  on('command.run', () => ({ text: '' }))
  on('process.run', (_: unknown, e: any) => {
    const isTmux = e.argv[0] === 'tmux'
    if (!isTmux) fed.push(JSON.parse(e.init.stdin))
    const stdout = isTmux ? `${bars[state.asked++]}\n` : `chips ${fed.length}\n`
    return { value: { exitCode: 0, stdout, stderr: '' } }
  })
  on('process.spawn', async function* () {
    return { value: { code: state.asked < bars.length ? 0 : 1, signal: null } }
  })
  on('ui.render', ($: any, e: any) => {
    const { Text } = $.ui.resolve(e)
    return <Text>{e.props.text ?? 'nothing'}</Text>
  })
  return state
}

const start = ($: any, isInteractive = true) =>
  $.session.start({ cwd: '/', surface: 'terminal', isInteractive })

const drawn = async ($: any, text: string | null = null) => {
  const ui = await $.ui.mount({ ...LINE, props: { ...LINE.props, text } })
  const row = await ui.find({ type: 'Text' })
  await ui.unmount()
  return row?.text
}

test('the line is drawn from what Claude Code would have piped', async ($, on) => {
  const { fed } = world(on)
  await start($)
  expect(await drawn($)).toBe('chips 1')
  expect(fed[0]).toEqual({
    session_id: 'abc',
    transcript_path: '/t.jsonl',
    cwd: '/work',
    model: { id: 'claude-opus-5-6', display_name: 'Opus 5.6' },
    effort: { level: 'xhigh' },
    // 171k of the 900k compaction window, not of the full 1M.
    context_window: { context_window_size: 1_000_000, total_input_tokens: 171_000, used_percentage: 19 },
    rate_limits: { seven_day: { used_percentage: 2, resets_at: 1798966800 } },
  })
})

test('a hidden bar leaves no row, a signal brings it back', async ($, on) => {
  world(on, { pane: '%1', bars: ['off'] })
  await start($)
  expect(await drawn($)).toBe(undefined)
})

test('a signal reads the bar again', async ($, on) => {
  const state = world(on, { pane: '%1', bars: ['off', 'on'] })
  await start($)
  expect(await drawn($)).toBe('chips 1')
  expect(state.asked).toBe(2)
})

test('outside tmux the line is drawn and tmux is not asked', async ($, on) => {
  const state = world(on, { bars: ['off'] })
  await start($)
  expect(await drawn($)).toBe('chips 1')
  expect(state.asked).toBe(0)
})

test('a line from settings.json is left alone', async ($, on) => {
  world(on)
  await start($)
  expect(await drawn($, 'from settings')).toBe('from settings')
})

test('a headless run draws nothing', async ($, on) => {
  const { fed } = world(on)
  await start($, false)
  expect(fed.length).toBe(0)
})

test('/effort and /model move the chips', async ($, on) => {
  const state = world(on, { settings: { modelSettings: { 'claude-sonnet-5-6': { effortLevel: 'high' } } } })
  const run = async (command: string, args: string) => {
    await $.command.run({ command, args, origin: { kind: 'composer' } } as any)
    // The line is refreshed unawaited; a drawing waits for it.
    await drawn($)
  }
  await start($)
  await run('effort', 'max')
  expect(state.fed.at(-1).effort).toEqual({ level: 'max' })

  state.model = 'claude-sonnet-5-6'
  await run('model', 'sonnet')
  expect(state.fed.at(-1).model.display_name).toBe('Sonnet 5.6')
  expect(state.fed.at(-1).effort).toEqual({ level: 'high' })
})
