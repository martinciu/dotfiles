import { expect, test } from 'claude-code/testing'

const LINE = {
  plugin: 'tmux-bar-toggle',
  surface: 'terminal',
  component: 'StatusLine',
  props: { text: 'Opus 19%', isManaged: false, isWorking: false, maxRows: 5, columns: 46 },
} as const

// Stands for tmux: each display-message answers the next of `bars`, each
// wait-for returns at once, and the one after the last bar fails.
const tmux = (on: any, pane: string | undefined, bars: string[]) => {
  let asked = 0
  on('env.get', () => ({ value: pane }))
  on('session.start', (_: unknown, e: { cwd: string }) => ({ cwd: e.cwd }))
  on('process.run', () => ({ value: { exitCode: 0, stdout: `${bars[asked++]}\n`, stderr: '' } }))
  on('process.spawn', async function* () {
    return { value: { code: asked < bars.length ? 0 : 1, signal: null } }
  })
  on('ui.render', ($: any, e: any) => {
    const { Text } = $.ui.resolve(e)
    return <Text>{e.props.text}</Text>
  })
  return () => asked
}

const isDrawn = async ($: any) => {
  const ui = await $.ui.mount(LINE)
  const row = await ui.find({ type: 'Text', text: /Opus/ })
  await ui.unmount()
  return row !== undefined
}

const start = ($: any) => $.session.start({ cwd: '/', surface: 'terminal', isInteractive: true })

test('a visible bar leaves the status line alone', async ($, on) => {
  tmux(on, '%1', ['on'])
  await start($)
  expect(await isDrawn($)).toBe(true)
})

test('a hidden bar hides the status line', async ($, on) => {
  tmux(on, '%1', ['off'])
  await start($)
  expect(await isDrawn($)).toBe(false)
})

test('a signal reads the bar again', async ($, on) => {
  const asked = tmux(on, '%1', ['off', 'on'])
  await start($)
  expect(await isDrawn($)).toBe(true)
  expect(asked()).toBe(2)
})

test('outside tmux nothing is asked', async ($, on) => {
  const asked = tmux(on, undefined, ['off'])
  await start($)
  expect(await isDrawn($)).toBe(true)
  expect(asked()).toBe(0)
})
