import { expect, test } from 'claude-code/testing'

import { errorReport, finalReport, outcomeLines, retryArgs, roleOfType, rowTitle, waitCommand } from '../../hooks/mod/register.js'

// Stubs shared by the event tests: a Map-backed store, agent registration, a spawn that
// answers with agentId and cwd, and a delegate.sh whose replies the test scripts.
function setup(on, opts: { listCwd?: string; status?: object; start?: object; retry?: object; processThrows?: boolean; fail?: { op: string; exitCode: number; stderr?: string }; storeThrows?: boolean; policy?: object | null } = {}) {
  const saved = new Map()
  const runs: { argv: string[] }[] = []
  const configs: { argv: string[] }[] = []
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
    if (e.argv[2] === 'config') {
      configs.push({ argv: e.argv })
      const policy = opts.policy === undefined ? { value: 'explicit', source: 'default' } : opts.policy
      if (policy === null) return { value: { exitCode: 1, stdout: '', stderr: 'boom' } }
      return { value: { exitCode: 0, stdout: JSON.stringify({ OPENCODE_SUBAGENT_DELEGATION_POLICY: policy }), stderr: '' } }
    }
    runs.push({ argv: e.argv })
    if (opts.processThrows) return { deny: 'spawn failed' }
    const op = e.argv[2]
    if (opts.fail && opts.fail.op === op) return { value: { exitCode: opts.fail.exitCode, stdout: '', stderr: opts.fail.stderr ?? 'boom' } }
    const body = op === 'start'
      ? (opts.start ?? { task_id: 'task_1', state: 'running', model: 'oc/cheap', elapsed_seconds: 0 })
      : op === 'retry' || op === 'cancel'
      ? (opts.retry ?? { task_id: 'task_1', state: op === 'cancel' ? 'cancelled' : 'running', model: 'oc/cheap', elapsed_seconds: 0 })
      : (opts.status ?? { task_id: 'task_1', state: 'running', model: 'oc/cheap', elapsed_seconds: 75, activity: 'edit src/a.ts' })
    return { value: { exitCode: 0, stdout: JSON.stringify(body), stderr: '' } }
  })
  on('turn.step', async function* ($, e) {
    yield { kind: 'text', index: 0, text: 'model' }
    return { turnId: e.turnId, index: e.index, answer: 'model', toolUses: [], stopReason: 'end_turn', usage: null }
  })
  on('turn.complete', () => ({ text: '' }))
  on('tool.call', () => ({ result: 'ran' }))
  on('tool.check', () => ({ decision: 'allow' }))
  return { saved, runs, configs }
}

async function step($, agentId?: string) {
  const stream = $.turn.step({ turnId: 't', index: 0, model: 'claude-test', messageCount: 1, agentId })
  let s = await stream.next()
  while (s.done !== true) s = await stream.next()
  return s.value
}

async function spawn($, subagentType: string, description = 'do it', cwd = '/work', extra: object = {}) {
  await $.session.start({ surface: 'terminal', isInteractive: true, cwd: '/work' })
  return $.agent.spawn({ subagentType, prompt: 'Fix the bug in src/a.ts', description, cwd, ...extra })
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

const DONE = { task_id: 'task_1', session_id: 'ses_9', state: 'completed', model: 'oc/cheap', elapsed_seconds: 5, report: 'STATUS: done' }

test('SendMessage to a finished subagent retries the same Task on the same Session', async ($, on) => {
  const { runs, saved } = setup(on, { status: DONE })
  await spawn($, 'workflow-skills:opencode-worker')
  await step($, 'oc1')
  expect((await step($, 'oc1')).stopReason).toBe('end_turn')
  const msg = 'Also fix src/b.ts\nKeep the API unchanged.'
  const r0 = await $.agent.spawn({ subagentType: 'workflow-skills:opencode-worker', prompt: msg, description: 'do it', resume: { agentId: 'oc1' } })
  expect('deny' in r0).toBe(false)
  const r = await step($, 'oc1')
  const retry = runs.find(x => x.argv[2] === 'retry')!
  expect(retry.argv.slice(2)).toEqual(['retry', 'task_1', '--json', '--reason', 'Also fix src/b.ts', '--', msg])
  expect(runs.filter(x => x.argv[2] === 'start').length).toBe(1)
  expect(r.stopReason).toBe('tool_use')
  expect(r.toolUses[0].input.command.endsWith('wait task_1 --poll-timeout 50 --json')).toBe(true)
  expect(saved.get('opencode-mod:oc1').pending).toBe(null)
})

test('SendMessage while the Attempt is still running is refused at agent.spawn', async ($, on) => {
  const { runs } = setup(on)
  await spawn($, 'workflow-skills:opencode-worker')
  await step($, 'oc1')
  const r = await $.agent.spawn({ subagentType: 'workflow-skills:opencode-worker', prompt: 'more', description: 'do it', resume: { agentId: 'oc1' } })
  expect(r.deny.includes('still running') && r.deny.includes('stop the subagent')).toBe(true)
  expect(runs.some(x => x.argv[2] === 'retry')).toBe(false)
})

test('an aborted turn cancels the Attempt and keeps the Task; a finished one cancels nothing', async ($, on) => {
  const { runs } = setup(on)
  await spawn($, 'workflow-skills:opencode-worker')
  await step($, 'oc1')
  await $.turn.complete({ agentId: 'oc1', isAborted: true, reason: 'aborted', answer: '', durationMs: 1, usage: null })
  expect(runs.filter(x => x.argv[2] === 'cancel').map(x => x.argv.slice(2))).toEqual([['cancel', 'task_1', '--keep-task', '--json']])
  await $.turn.complete({ agentId: 'oc1', isAborted: true, reason: 'aborted', answer: '', durationMs: 1, usage: null })
  await $.turn.complete({ agentId: 'native1', isAborted: true, reason: 'aborted', answer: '', durationMs: 1, usage: null })
  expect(runs.filter(x => x.argv[2] === 'cancel').length).toBe(1)
})

test('after a reload, stored state continues the same Task instead of starting a new one', async ($, on) => {
  const { runs, saved } = setup(on)
  saved.set('opencode-mod:oc9', { role: 'worker', cwd: '/work', prompt: 'p', taskId: 'task_1' })
  const r = await step($, 'oc9')
  expect(runs.map(x => x.argv[2])).toEqual(['status'])
  expect(r.toolUses[0].input.command.endsWith('wait task_1 --poll-timeout 50 --json')).toBe(true)
})

test('retryArgs falls back to a default message', () => {
  expect(retryArgs('t', '  ')).toEqual(['retry', 't', '--json', '--reason', 'Continue.', '--', 'Continue.'])
})

test('plan mode refuses opencode-worker with a reason and starts nothing', async ($, on) => {
  const { runs, saved } = setup(on)
  const r = await spawn($, 'workflow-skills:opencode-worker', 'do it', '/work', { permissionMode: 'plan' })
  expect(r.deny.includes('Plan mode') && r.deny.includes('opencode-researcher')).toBe(true)
  expect(runs.length).toBe(0)
  expect(saved.size).toBe(0)
})

test('plan mode allows opencode-researcher', async ($, on) => {
  const { runs } = setup(on)
  const r = await spawn($, 'workflow-skills:opencode-researcher', 'do it', '/work', { permissionMode: 'plan' })
  expect(r.agentId).toBe('oc1')
  await step($, 'oc1')
  expect(runs[0].argv.slice(2, 6)).toEqual(['start', '--json', '--role', 'researcher'])
})

for (const type of ['workflow-skills:opencode-worker', 'opencode-researcher']) {
  test(`${type}: policy off for the subagent's cwd refuses it, naming the policy`, async ($, on) => {
    const { runs, configs } = setup(on, { policy: { value: 'off', source: '/work/repo/.opencode-subagent.conf' } })
    const r = await spawn($, type, 'do it', '/work/repo')
    expect(r.deny.includes('policy for this directory is off') && r.deny.includes('/work/repo/.opencode-subagent.conf')).toBe(true)
    expect(configs[0].argv.slice(2)).toEqual(['config', '--json', '--cwd', '/work/repo'])
    expect(runs.length).toBe(0)
  })
}

test('an unreadable policy refuses the spawn; a native agent never reads it', async ($, on) => {
  const { configs } = setup(on, { policy: null })
  expect((await spawn($, 'workflow-skills:opencode-worker')).deny.includes('could not be read')).toBe(true)
  expect((await spawn($, 'general-purpose', 'native', '/work', { permissionMode: 'plan' })).agentId).toBe('native1')
  expect(configs.length).toBe(1)
})

test('tool.call refuses the wait of another Task or with other flags', async ($, on) => {
  const { runs } = setup(on)
  await spawn($, 'workflow-skills:opencode-worker')
  await step($, 'oc1')
  const root = `bash '${runs[0].argv[1]}'`
  expect(await $.tool.call({ tool: 'Bash', command: `${root} wait task_1 --poll-timeout 50 --json`, agentId: 'oc1' })).toEqual({ result: 'ran' })
  for (const bad of [`${root} wait task_2 --poll-timeout 50 --json`, `${root} wait task_1 --poll-timeout 5 --json`, `${root} wait task_1 --json`]) {
    expect('deny' in (await $.tool.call({ tool: 'Bash', command: bad, agentId: 'oc1' }))).toBe(true)
  }
})

test('exit 127 from start ends the subagent with the doctor fix and no wait row', async ($, on) => {
  setup(on, { fail: { op: 'start', exitCode: 127, stderr: 'opencode: command not found' } })
  await spawn($, 'workflow-skills:opencode-worker')
  const r = await step($, 'oc1')
  expect(r.stopReason).toBe('end_turn')
  expect(r.answer.includes('No Task was started.')).toBe(true)
  expect(r.answer.includes('Outcome: missing or unsupported OpenCode CLI (exit 127).')).toBe(true)
  expect(r.answer.includes('install.sh --doctor')).toBe(true)
})

test('exit 2 from status ends the subagent naming the Task and the config check', async ($, on) => {
  const { saved } = setup(on, { fail: { op: 'status', exitCode: 2 } })
  saved.set('opencode-mod:oc9', { role: 'worker', cwd: '/work', prompt: 'p', taskId: 'task_1' })
  const r = await step($, 'oc9')
  expect(r.stopReason).toBe('end_turn')
  expect(r.answer.includes('Task: task_1')).toBe(true)
  expect(r.answer.includes('Outcome: usage or configuration error (exit 2).')).toBe(true)
  expect(r.answer.includes('opencode-delegate config --json')).toBe(true)
})

test('a failing process call after the Task started names the Task and never waits again', async ($, on) => {
  const { saved } = setup(on, { processThrows: true })
  saved.set('opencode-mod:oc9', { role: 'researcher', cwd: '/work', prompt: 'p', taskId: 'task_7' })
  const r = await step($, 'oc9')
  expect(r.stopReason).toBe('end_turn')
  expect(r.toolUses).toEqual([])
  expect(r.answer.startsWith('[opencode-researcher] error · ')).toBe(true)
  expect(r.answer.includes('Task: task_7')).toBe(true)
  expect(r.answer.includes('opencode-delegate recover')).toBe(true)
})

for (const [code, outcome, next] of [
  [124, 'the Attempt hit its timeout (exit 124).', 'opencode-delegate show task_1'],
  [4, 'the provider turn ended incomplete (exit 4).', 'opencode-delegate retry task_1'],
  [130, 'the Attempt was cancelled (exit 130).', 'opencode-delegate retry task_1'],
] as const) {
  test(`an Attempt that ended with exit ${code} reports its outcome and recovery`, async ($, on) => {
    setup(on, { status: { task_id: 'task_1', state: 'failed', exit_code: code, model: 'm', elapsed_seconds: 9, outcome: { worker: 'no_report' } } })
    await spawn($, 'workflow-skills:opencode-worker')
    await step($, 'oc1')
    const r = await step($, 'oc1')
    expect(r.stopReason).toBe('end_turn')
    expect(r.answer.includes(`Outcome: ${outcome}`)).toBe(true)
    expect(r.answer.includes(next)).toBe(true)
    expect(r.answer.includes('Task: task_1')).toBe(true)
  })
}

test('a stalled running Attempt (exit 5) ends the subagent instead of waiting forever', async ($, on) => {
  setup(on, { status: { task_id: 'task_1', state: 'running', model: 'm', elapsed_seconds: 900, liveness: { possibly_stalled: true } } })
  await spawn($, 'workflow-skills:opencode-worker')
  await step($, 'oc1')
  const r = await step($, 'oc1')
  expect(r.stopReason).toBe('end_turn')
  expect(r.answer.includes('Outcome: the Attempt is still running but stalled (exit 5).')).toBe(true)
  expect(r.answer.includes('cancel task_1 --keep-task')).toBe(true)
})

test('a no_report result names recover --reports-only and retry', () => {
  const lines = outcomeLines({ task_id: 'task_1', state: 'completed', exit_code: 0, outcome: { worker: 'no_report' } })
  expect(lines[0]).toBe('Outcome: the worker ended without a final report (no_report).')
  expect(lines[1].includes('recover --reports-only')).toBe(true)
  expect(lines[1].includes('retry task_1')).toBe(true)
  expect(outcomeLines({ task_id: 'task_1', state: 'completed', exit_code: 0, report: 'ok', outcome: { worker: 'done' } })).toEqual([])
  expect(errorReport('worker', 'x', undefined, 1)).toBe('[opencode-worker] error · x\nNo Task was started.')
})
