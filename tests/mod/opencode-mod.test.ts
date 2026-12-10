import { expect, test } from 'claude-code/testing'

import { finalReport, roleOfType, rowTitle, waitCommand } from '../../hooks/mod/register.js'

// Stubs shared by the event tests: a Map-backed store, agent registration, a spawn that
// answers with agentId and cwd, and a delegate.sh whose replies the test scripts.
function setup(on, opts: { listCwd?: string; status?: object; start?: object; processThrows?: boolean; storeThrows?: boolean } = {}) {
  const saved = new Map()
  const runs: { argv: string[] }[] = []
  on('store.get', ($, e) => (opts.storeThrows ? { deny: 'store down' } : { value: saved.get(e.key) }))
  on('store.set', ($, e) => {
    saved.set(e.key, e.value)
    return { value: undefined }
  })
  on('agent.register', () => ({ value: undefined }))
  on('session.start', () => ({ cwd: '/work' }))
  on('agent.spawn', ($, e) => ({ model: 'claude-haiku', agentId: e.description === 'native' ? 'native1' : 'oc1' }))
  on('agent.list', () => ({ value: opts.listCwd ? [{ id: 'oc1', type: 'workflow-skills:opencode-worker', cwd: opts.listCwd }] : [] }))
  on('process.run', ($, e) => {
    runs.push({ argv: e.argv })
    if (opts.processThrows) return { deny: 'spawn failed' }
    const op = e.argv[2]
    const body = op === 'start'
      ? (opts.start ?? { task_id: 'task_1', state: 'running', model: 'oc/cheap', elapsed_seconds: 0 })
      : (opts.status ?? { task_id: 'task_1', state: 'running', model: 'oc/cheap', elapsed_seconds: 75, activity: 'edit src/a.ts' })
    return { value: { exitCode: 0, stdout: JSON.stringify(body), stderr: '' } }
  })
  on('turn.step', async function* ($, e) {
    yield { kind: 'text', index: 0, text: 'model' }
    return { turnId: e.turnId, index: e.index, answer: 'model', toolUses: [], stopReason: 'end_turn', usage: null }
  })
  on('tool.call', () => ({ result: 'ran' }))
  on('tool.check', () => ({ decision: 'allow' }))
  return { saved, runs }
}

async function step($, agentId?: string) {
  const stream = $.turn.step({ turnId: 't', index: 0, model: 'claude-test', messageCount: 1, agentId })
  let s = await stream.next()
  while (s.done !== true) s = await stream.next()
  return s.value
}

async function spawn($, subagentType: string, description = 'do it', cwd = '/work') {
  await $.session.start({ surface: 'terminal', isInteractive: true, cwd: '/work' })
  return $.agent.spawn({ subagentType, prompt: 'Fix the bug in src/a.ts', description, cwd })
}

test('the agent types map to roles, plugin-prefixed or bare, and nothing else', async () => {
  expect(roleOfType('workflow-skills:opencode-worker')).toBe('worker')
  expect(roleOfType('opencode-researcher')).toBe('researcher')
  expect(roleOfType('other:opencode-worker')).toBe(undefined)
  expect(roleOfType('general-purpose')).toBe(undefined)
  expect(roleOfType('constructor')).toBe(undefined)
})

for (const [type, role] of [['workflow-skills:opencode-worker', 'worker'], ['workflow-skills:opencode-researcher', 'researcher']]) {
  test(`${type} starts a Task with role ${role} in the subagent's cwd, then answers with its wait row`, async ($, on) => {
    const { runs, saved } = setup(on)
    await spawn($, type, 'do it', '/work/repo')
    const r = await step($, 'oc1')
    const argv = runs[0].argv
    expect(argv[2]).toBe('start')
    expect(argv.slice(3)).toEqual(['--json', '--role', role, '--cwd', '/work/repo', '--launched-by', 'claude-mod', '--agent-id', 'oc1', '--', 'Fix the bug in src/a.ts'])
    expect(saved.get('opencode-mod:oc1').taskId).toBe('task_1')
    expect(r.stopReason).toBe('tool_use')
    expect(r.toolUses[0].name).toBe('Bash')
    expect(r.toolUses[0].input.command).toBe(`bash '${argv[1]}' wait task_1 --poll-timeout 50 --json`)
  })
}

test('under isolation: worktree the Task runs in the worktree the spawn reports', async ($, on) => {
  const { runs } = setup(on, { listCwd: '/work/repo/.claude/worktrees/agent-1' })
  await spawn($, 'workflow-skills:opencode-worker')
  await step($, 'oc1')
  expect(runs[0].argv[runs[0].argv.indexOf('--cwd') + 1]).toBe('/work/repo/.claude/worktrees/agent-1')
})

test('a middle step is one Bash wait row titled with model, elapsed time and last progress; only that command is allowed', async ($, on) => {
  const { runs } = setup(on)
  await spawn($, 'workflow-skills:opencode-worker')
  await step($, 'oc1')
  const r = await step($, 'oc1')
  expect(runs[1].argv.slice(2)).toEqual(['status', 'task_1', '--json'])
  const input = r.toolUses[0].input
  expect(input.description).toBe('oc/cheap · 1m15s · edit src/a.ts')
  const cmd = waitCommand(runs[0].argv[1].replace(/\/skills\/opencode-subagent\/scripts\/delegate\.sh$/, ''), 'task_1')
  expect(input.command).toBe(cmd)
  expect(await $.tool.check({ tool: 'Bash', input: { command: cmd }, agentId: 'oc1' })).toEqual({ decision: 'allow', reason: "The opencode subagent's own wait on its Task." })
  expect((await $.tool.check({ tool: 'Bash', input: { command: 'rm -rf /' }, agentId: 'oc1' })).decision).toBe('deny')
  expect(await $.tool.call({ tool: 'Bash', command: cmd, agentId: 'oc1' })).toEqual({ result: 'ran' })
  expect('deny' in (await $.tool.call({ tool: 'Bash', command: cmd + '; ls', agentId: 'oc1' }))).toBe(true)
  expect('deny' in (await $.tool.call({ tool: 'Read', file_path: '/etc/passwd', agentId: 'oc1' }))).toBe(true)
})

test('when the Attempt is no longer running the final answer carries the full report', async ($, on) => {
  setup(on, {
    status: {
      task_id: 'task_1', session_id: 'ses_9', state: 'completed', model: 'oc/cheap', elapsed_seconds: 42,
      outcome: { worker: 'done' }, report: 'STATUS: done\nFixed it.', changed_files: ['src/a.ts'], recommended_action: 'verify',
    },
  })
  await spawn($, 'workflow-skills:opencode-worker')
  await step($, 'oc1')
  const r = await step($, 'oc1')
  expect(r.stopReason).toBe('end_turn')
  const text = r.answer
  expect(text.split('\n')[0]).toBe('[opencode-worker] completed · worker=done · oc/cheap · 42s')
  for (const part of ['Fixed it.', '- src/a.ts', 'Task: task_1', 'Session: ses_9', 'Recommended action: verify', 'opencode-delegate verify task_1', 'opencode-delegate decide task_1']) {
    expect(text.includes(part)).toBe(true)
  }
})

test('the main conversation and other agents pass through untouched', async ($, on) => {
  const { runs } = setup(on)
  await spawn($, 'general-purpose', 'native')
  expect((await step($)).answer).toBe('model')
  expect((await step($, 'native1')).answer).toBe('model')
  expect(await $.tool.call({ tool: 'Bash', command: 'ls', agentId: 'native1' })).toEqual({ result: 'ran' })
  expect(await $.tool.call({ tool: 'Bash', command: 'ls' })).toEqual({ result: 'ran' })
  expect(await $.tool.check({ tool: 'Bash', input: { command: 'ls' }, agentId: 'native1' })).toEqual({ decision: 'allow' })
  expect(runs.length).toBe(0)
})

test('a throwing process call ends the mod subagent with an error report', async ($, on) => {
  setup(on, { processThrows: true })
  await spawn($, 'workflow-skills:opencode-worker')
  const r = await step($, 'oc1')
  expect(r.stopReason).toBe('end_turn')
  expect(r.answer.startsWith('[opencode-worker] error · ')).toBe(true)
  expect(r.answer.includes('No Task was started.')).toBe(true)
})

test('a throwing store call falls back for other agents and ends a mod subagent with an error report', async ($, on) => {
  setup(on, { storeThrows: true })
  await spawn($, 'workflow-skills:opencode-worker')
  expect((await step($, 'native1')).answer).toBe('model')
  expect(await $.tool.call({ tool: 'Bash', command: 'ls', agentId: 'native1' })).toEqual({ result: 'ran' })
  const r = await step($, 'oc1')
  expect(r.answer.startsWith('[opencode-worker] error · ')).toBe(true)
})

test('pure helpers: row title and report fallbacks', async () => {
  expect(rowTitle({ elapsed_seconds: 3 })).toBe('opencode · 3s · working')
  const t = finalReport('researcher', { task_id: 't', state: 'failed', elapsed_seconds: 0 })
  expect(t.includes('(no report)') && t.includes('(none)') && t.includes('Session: unknown')).toBe(true)
})
