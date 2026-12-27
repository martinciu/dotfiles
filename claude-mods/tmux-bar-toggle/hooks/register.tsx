import type { EngineInterface, Register } from 'claude-code'

// Why the mod draws the line instead of settings.json's `statusLine`: in
// fullscreen Claude Code keeps a row for a configured command even while a mod
// hides it. With no command configured the row is only there when drawn.
const COMMAND = 'ccstatusline'
// `bind b` in .config/tmux/tmux.conf signals this channel after flipping the
// bar. Keep the two names equal; scripts/test-tmux-conf-shape.sh checks it.
const CHANNEL = 'claude-status-bar'
const LEVELS = ['low', 'medium', 'high', 'xhigh', 'max']

let isHidden = false
let isFollowing = false
let isRunning = false
let isStale = false
let columns = 0
let text: string | null = null
// What the last turn (or `/effort <level>`) used; settings fill in before it.
let last: { model: string; level: string } | undefined

// claude-opus-5-6 -> Opus 5.6, as Claude Code names it to a status line.
function displayName(id: string) {
  const [, family = '', major, minor] = /^claude-([a-z]+)-(\d+)(?:-(\d{1,2})(?!\d))?/.exec(id) ?? []
  if (!family) return id
  return `${family.charAt(0).toUpperCase()}${family.slice(1)} ${minor ? `${major}.${minor}` : major}`
}

// The part of Claude Code's status line JSON that our chips and ccpulse read.
async function payload($: EngineInterface) {
  const model = await $.session.model()
  const { context, rateLimits } = await $.session.usage()
  const { transcriptPath } = await $.session.info()
  const settings = (await $.settings.read()) as {
    autoCompactWindow?: number
    effortLevel?: string
    modelSettings?: Record<string, { effortLevel?: string }>
  }
  const level = last?.model === model
    ? last.level
    : settings.modelSettings?.[model.replace(/\[.*$/, '')]?.effortLevel ?? settings.effortLevel
  // Claude Code counts the percentage against the auto-compact window.
  const size = Math.min(context.window, settings.autoCompactWindow ?? context.window)

  return JSON.stringify({
    session_id: await $.session.id(),
    transcript_path: transcriptPath,
    cwd: await $.session.cwd(),
    model: { id: model, display_name: displayName(model) },
    ...(level && { effort: { level } }),
    context_window: {
      context_window_size: context.window,
      total_input_tokens: context.tokens ?? 0,
      used_percentage: Math.min(100, Math.round((100 * (context.tokens ?? 0)) / size)),
    },
    ...(rateLimits.length > 0 && {
      rate_limits: Object.fromEntries(rateLimits.map(limit => [limit.kind, {
        used_percentage: limit.percentUsed,
        ...(limit.resetsAt && { resets_at: Math.floor(Date.parse(limit.resetsAt) / 1000) }),
      }])),
    }),
  })
}

// One run at a time; calls that come in meanwhile fold into one more run.
async function refresh($: EngineInterface) {
  if (isRunning) {
    isStale = true
    return
  }
  isRunning = true
  try {
    do {
      isStale = false
      const { exitCode, stdout } = await $.process.run([COMMAND], {
        stdin: await payload($),
        timeoutMs: 10_000,
      })
      if (exitCode === 0) text = stdout.replace(/\n+$/, '')
      $.ui.invalidate('ui.render')
    } while (isStale)
  } catch {
    // The last good line stays.
  } finally {
    isRunning = false
  }
}

// Reads the bar's state for this pane; false once tmux no longer answers.
async function sync($: EngineInterface, pane: string) {
  const { exitCode, stdout } = await $.process.run([
    'tmux', 'display-message', '-p', '-t', pane, '#{status}',
  ])
  if (exitCode !== 0) return false
  const isOff = stdout.trim() === 'off'
  if (isOff !== isHidden) {
    isHidden = isOff
    $.ui.invalidate('ui.render')
  }
  return true
}

async function follow($: EngineInterface, pane: string) {
  while (await sync($, pane)) {
    // Blocks until the binding signals, so nothing polls.
    const signal = $.process.spawn({ argv: ['tmux', 'wait-for', CHANNEL] })
    for await (const _ of signal) { /* wait-for prints nothing */ }
    if ((await signal.result).code !== 0) return
  }
}

export const register: Register = on => {
  on('session.start', async ($, e, next) => {
    const started = await next(e)
    if (!e.isInteractive) return started
    void refresh($)

    const pane = await $.env.get('TMUX_PANE')
    // `session.start` runs again after /clear; one follower is enough.
    if (pane && !isFollowing) {
      isFollowing = true
      void follow($, pane).catch(() => {})
    }
    return started
  })

  // After each turn, and when a rate limit moves.
  on('session.measure', async ($, e, next) => {
    const measured = await next(e)
    void refresh($)
    return measured
  })

  on('classic.Stop', async ($, e, next) => {
    const model = await $.session.model()
    const level = e.effort?.level
    if (level && (last?.model !== model || last.level !== level)) {
      last = { model, level }
      void refresh($)
    }
    return next(e)
  })

  // /model, /effort, /clear and /compact all move a chip.
  on('command.run', async ($, e, next) => {
    const ran = await next(e)
    if (e.command === 'effort') {
      const level = e.args.trim()
      last = LEVELS.includes(level) ? { model: await $.session.model(), level } : undefined
    }
    void refresh($)
    return ran
  })

  on('ui.render', { component: 'StatusLine' }, ($, e, next) => {
    if (isHidden) {
      const { Box } = $.ui.resolve(e)
      return <Box />
    }
    // settings.json still names a command: leave its line alone.
    if (e.props.text !== null) return next(e)
    // ccstatusline fits its output to the terminal, so a resize runs it again.
    if (columns !== 0 && columns !== e.props.columns) void refresh($)
    columns = e.props.columns
    return next({ ...e, props: { ...e.props, text } })
  })
}
