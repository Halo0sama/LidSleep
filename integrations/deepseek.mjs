import { mkdirSync, writeFileSync } from 'node:fs'
import { homedir } from 'node:os'
import { join } from 'node:path'
import { createActivity } from './bridge.mjs'

export const name = 'lidsleep'
export const inject = ['agents']

export function apply(ctx) {
  const activity = createActivity('DeepSeek Harness')
  let disposed = false, lastCount, check
  const dir = join(homedir(), 'Library/Application Support/LidSleep')
  const kind = process.versions.electron || process.execPath.includes('.app/') ? 'desktop' : 'cli'
  const loadedAt = new Date()

  // Read the live registry, including sessions started before hot reload.
  // Recheck while busy so a missed stop cannot strand an assertion.
  function sync() {
    if (disposed) return
    let count
    try {
      count = Array.from(ctx.agents.list()).filter(agent => agent.status === 'running').length
    } catch { return }
    if (count === lastCount) return
    lastCount = count
    activity.set('registry', count > 0)
    if (count && !check) {
      check = setInterval(sync, 10000)
      check.unref()
    } else if (!count) {
      clearInterval(check)
      check = undefined
    }
    // Last observation only, never used as a lock. No prompts, paths or session IDs.
    try {
      mkdirSync(dir, {recursive: true})
      writeFileSync(join(dir, `last-deepseek-${kind}.json`),
        JSON.stringify({pid: process.pid, loadedAt, observedAt: new Date(), running: count}), {mode: 0o600})
    } catch { /* optional diagnostics */ }
  }

  ctx.effect(() => () => {
    disposed = true
    clearInterval(check)
    activity.dispose()
  }, 'LidSleep activity')
  for (const event of ['agent/created', 'agent/status', 'agent/disposed']) {
    ctx.on(event, () => queueMicrotask(sync))
  }
  sync()
}
