import { spawn } from 'node:child_process'
import { fileURLToPath } from 'node:url'

const helper = fileURLToPath(new URL('./agent-activity.py', import.meta.url))

/** One assertion per host. Task identities stay in memory and never reach Python. */
export function createActivity(label, { launch = spawn, warn = console.warn } = {}) {
  if (typeof label !== 'string' || !/^[\p{L}\p{N}][\p{L}\p{N} ._()+-]{0,63}$/u.test(label)) {
    throw new TypeError('Invalid harness name')
  }
  const active = new Set()
  let child, timer, disposed = false, backoff = 1000

  function reconcile() {
    if (disposed || !active.size) {
      clearTimeout(timer)
      timer = undefined
      backoff = 1000
      const old = child
      child = undefined
      old?.stdin?.end()
      return
    }
    if (child || timer || process.platform !== 'darwin') return

    function retry() {
      if (disposed || !active.size || timer) return
      timer = setTimeout(() => { timer = undefined; reconcile() }, backoff)
      timer.unref()
      backoff = Math.min(30000, backoff * 2)
      warn('LidSleep: assertion worker unavailable, retrying')
    }
    try {
      const worker = launch('/usr/bin/python3', ['-I', helper, 'stream', label], {
        stdio: ['pipe', 'ignore', 'ignore'], env: { PATH: '/usr/bin:/bin' }
      })
      child = worker
      const stopped = () => {
        if (child !== worker) return
        child = undefined
        retry()
      }
      worker.on('error', stopped)
      worker.once('exit', stopped)
      worker.stdin?.on('error', () => worker.stdin.destroy())
      worker.stdin?.unref()
      worker.unref()
    } catch { retry() }
  }

  return {
    set(id, running) {
      if (disposed || id == null) return
      if (running) active.add(id)
      else active.delete(id)
      reconcile()
    },
    dispose() {
      disposed = true
      active.clear()
      reconcile()
    }
  }
}
