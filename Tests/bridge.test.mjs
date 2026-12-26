import { test } from 'node:test'
import assert from 'node:assert/strict'
import { EventEmitter } from 'node:events'
import { createActivity } from '../integrations/bridge.mjs'

test('one worker across concurrent tasks, duplicate events and late exits', () => {
  const workers = []
  const a = createActivity('Example', {launch() {
    const worker = new EventEmitter()
    worker.unref = () => {}
    worker.stdin = Object.assign(new EventEmitter(), {
      unref() {}, end() { worker.closed = true }
    })
    workers.push(worker)
    return worker
  }})
  a.set(1, true)
  a.set(1, true)
  a.set(2, true)
  a.set(1, false)
  assert.equal(workers.length, 1)
  assert.ok(!workers[0].closed)
  a.set(2, false)
  assert.ok(workers[0].closed)
  a.set(3, true)
  workers[0].emit('exit')
  a.set(4, true)
  assert.equal(workers.length, 2)
  a.dispose()
  assert.ok(workers[1].closed)
  a.set(5, true)
  assert.equal(workers.length, 2)
})

test('harness name cannot inject newlines into assertions', () => {
  assert.throws(() => createActivity('fake\nlabel'))
})

test('DeepSeek: live registry, overlapping runs, idle, cancellation and unload', async (t) => {
  if (process.platform !== 'darwin') return t.skip('macOS only')
  const { apply } = await import('../integrations/deepseek.mjs')
  const { execFileSync } = await import('node:child_process')
  const { mkdtempSync, rmSync } = await import('node:fs')
  const { tmpdir } = await import('node:os')
  const { setTimeout: pause } = await import('node:timers/promises')
  const home = process.env.HOME
  const dir = mkdtempSync(tmpdir() + '/lidsleep-')
  process.env.HOME = dir
  const agents = [{status: 'running'}, {status: 'running'}]
  const handlers = {}
  let unload
  t.after(() => {
    unload?.()
    process.env.HOME = home
    rmSync(dir, {recursive: true, force: true})
  })
  async function expectCount(expected) {
    for (let i = 0; i < 35; ++i) {
      await pause(60)
      const children = execFileSync('ps', ['-ax', '-o', 'pid=,ppid='], {encoding: 'utf8'})
        .trim().split('\n').map(s => s.trim().split(/\s+/)).filter(pair => +pair[1] === process.pid)
      const lines = execFileSync('pmset', ['-g', 'assertions'], {encoding: 'utf8'}).split('\n')
      const count = children.filter(([id]) => lines.some(line =>
        line.includes('pid ' + id + '(') && line.includes('LidSleep Agent: DeepSeek Harness'))).length
      if (count === expected) return
    }
    assert.fail('expected ' + expected + ' assertions')
  }
  apply({ agents: {list: () => agents}, on: (key, cb) => {handlers[key] = cb}, effect: cb => {unload = cb()} })
  await expectCount(1)
  agents.pop()
  handlers['agent/disposed']()
  await expectCount(1)
  agents[0].status = 'idle'
  handlers['agent/status']()
  await expectCount(0)
  agents[0].status = 'running'
  handlers['agent/status']()
  await expectCount(1)
  unload()
  await expectCount(0)
})
