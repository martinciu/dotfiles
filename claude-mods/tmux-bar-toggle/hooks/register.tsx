import type { Register } from 'claude-code'

// `bind b` in .config/tmux/tmux.conf signals this channel after flipping the
// bar. Keep the two names equal; scripts/test-tmux-conf-shape.sh checks it.
const CHANNEL = 'claude-status-bar'

export const register: Register = on => {
  let isHidden = false
  let isFollowing = false

  on('session.start', async ($, e, next) => {
    const started = await next(e)
    const pane = await $.env.get('TMUX_PANE')
    // `session.start` runs again after /clear; one follower is enough.
    if (!pane || isFollowing) return started
    isFollowing = true

    // False once tmux no longer answers for this pane.
    const sync = async () => {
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

    const follow = async () => {
      while (await sync()) {
        // Blocks until the binding signals, so nothing polls.
        const signal = $.process.spawn({ argv: ['tmux', 'wait-for', CHANNEL] })
        for await (const _ of signal) { /* wait-for prints nothing */ }
        if ((await signal.result).code !== 0) return
      }
    }
    // On any failure the status line just stays as it was.
    void follow().catch(() => {})

    return started
  })

  on('ui.render', { component: 'StatusLine' }, ($, e, next) => {
    if (!isHidden) return next(e)
    const { Box } = $.ui.resolve(e)
    return <Box />
  })
}
