// Claude Code mod: OpenCode workers as native subagents (issue #27, proof of concept).
//
// It registers two subagent types, opencode-worker and opencode-researcher. When Claude
// starts one with the Agent tool, this module answers the subagent's model requests
// (turn.step) itself, so no Claude model does the work:
//   first step   runs `delegate.sh start --json` with the type's role and the subagent's cwd,
//                then answers with a Bash row running that Task's `wait`;
//   middle steps answer with one Bash row: `wait TASK --poll-timeout 50 --json`, so no
//                request is silent for long; tool.call/tool.check allow exactly that command;
//   last step    once the Attempt is no longer running, hands the report back through one
//                SubagentHandback call (Claude Code drops a subagent's closing text); a step
//                after that (no such tool, or the call refused) answers the same report as text.
// Lifecycle: a SendMessage resume (agent.spawn with e.resume) stores the message, and the next
// step runs `retry TASK --json --reason <first line> -- <message>` on the same Session; a resume
// while the Attempt still runs is denied. An aborted turn (stop) runs `cancel --keep-task`.
// Records live in the store, so a reload continues the same Task.
// Guards: plan mode refuses opencode-worker; an effective policy of off (or an unreadable one)
// refuses both types, read from `delegate.sh config --json --cwd <spawn cwd>`.
// delegate.sh stays the engine: Tasks, verification and decisions are unchanged.
//
// Auto mode: the final report is handed back through one Haiku call told to copy it unchanged,
// so Claude Code's auto-mode review sees model output; only a character-exact copy is used, and
// any other reply, a failed call, or a report over HANDBACK_MAX characters falls back to the
// report the mod says itself. No model is called in any other mode.
// Setup: /opencode-setup reports the mod, Claude Code version, opencode-delegate, policy, models
// and routing hooks in one place.
//
// Failure isolation: every hook falls back to next(e) for anything that is not one of these
// subagents; for one of them, an error ends the turn with an error report.

export const PLUGIN = 'opencode-mod'
// Before #50 the mod shipped in the workflow-skills plugin; its prefix still maps.
export const PREFIXES = [PLUGIN, 'workflow-skills']
export const ROLES = { 'opencode-worker': 'worker', 'opencode-researcher': 'researcher' }
export const POLL_SECONDS = 50
const KEY = id => `opencode-mod:${id}`

const SHARED =
  'It runs as an opencode-delegate Task: the result names the Task id and Session id and is the worker\'s claim, not a verified fact. ' +
  'Verify it yourself with `opencode-delegate verify TASK -- <cmd>`, then record your decision with `opencode-delegate decide TASK accept|retry|reject|take_over --reason ...`. ' +
  'The worker sees only the prompt, never this conversation: give it the goal, the paths, what must not change and how success is checked.'

const RELAY =
  'This agent type is run by the opencode-mod plugin, which answers every turn of this conversation itself. ' +
  'The Bash rows are its progress rows. If you are ever called, use no tool and reply only: ' +
  '"The opencode-mod plugin did not run this turn. Check that the plugin is enabled; the transcript names any error."'

export const AGENT_SPECS = [
  {
    name: 'opencode-worker',
    description:
      'Hands a bounded, already-designed implementation task (edits, tests, mechanical refactors) to a cheap OpenCode worker model. ' +
      'Pick it when the design is settled and success is mechanically checkable. Not for research or review: use opencode-researcher. ' +
      SHARED,
    prompt: RELAY,
  },
  {
    name: 'opencode-researcher',
    description:
      'Hands read-only research or code review to an OpenCode researcher (web search and fetch, read-only shell allowlist, no edits). ' +
      'Pick it for investigation, docs or API lookups and diff reviews. Not for edits: use opencode-worker. ' +
      SHARED,
    prompt: RELAY,
  },
]

/** The role for a subagent type, plugin-prefixed or bare; undefined for any other type. */
export function roleOfType(type) {
  if (typeof type !== 'string') return undefined
  const prefix = PREFIXES.find(p => type.startsWith(`${p}:`))
  const bare = prefix ? type.slice(prefix.length + 1) : type
  return Object.prototype.hasOwnProperty.call(ROLES, bare) ? ROLES[bare] : undefined
}

const quote = s => `'${String(s).replace(/'/g, `'\\''`)}'`

/**
 * Finds the engine, printing its absolute path: the checkout's own delegate.sh when this plugin
 * is loaded from a workflow-skills checkout (install.sh's ~/.claude/skills/opencode-mod symlink,
 * or --plugin-dir), so the mod and the engine come from one tree; else opencode-delegate on
 * PATH (a marketplace copy of this plugin carries no engine). `cd` + `pwd -P` resolves the
 * symlink portably (no realpath -e on macOS). Exits 127 when neither exists.
 */
export const RESOLVE_SCRIPT =
  'd="$1/../../skills/opencode-subagent/scripts"; ' +
  'if [ -f "$d/delegate.sh" ] && d=$(cd "$d" && pwd -P); then printf "%s\\n" "$d/delegate.sh"; ' +
  'elif p=$(command -v opencode-delegate); then printf "%s\\n" "$p"; else exit 127; fi'

export const NO_ENGINE =
  'opencode-delegate was not found: neither a workflow-skills checkout beside this plugin nor opencode-delegate on PATH. ' +
  'Run bash scripts/install.sh in the workflow-skills checkout.'

let engine // Promise of the engine's path, once per module load; a failure is retried next call.

/** The engine's absolute path, or throws (exit 127) with the install fix. */
export async function delegatePath($) {
  if (!engine) {
    engine = $.process.run(['bash', '-c', RESOLVE_SCRIPT, 'resolve', $.plugin.root], { timeoutMs: 10_000 }).then(r => {
      const path = r && r.exitCode === 0 ? String(r.stdout || '').trim() : ''
      if (path) return path
      const err = new Error(NO_ENGINE)
      err.exitCode = 127
      throw err
    })
    engine.catch(() => { engine = undefined })
  }
  return engine
}

/** For tests: forget the resolved engine. */
export function resetEngine() {
  engine = undefined
}

/** The one command a mod subagent may run: its Task's wait. */
export function waitCommand(delegate, taskId) {
  return `bash ${quote(delegate)} wait ${taskId} --poll-timeout ${POLL_SECONDS} --json`
}

export function elapsed(seconds) {
  const s = Math.max(0, Math.round(Number(seconds) || 0))
  return s < 60 ? `${s}s` : `${Math.floor(s / 60)}m${String(s % 60).padStart(2, '0')}s`
}

/** The row title: the worker's model, elapsed time and last progress. */
export function rowTitle(status) {
  const act = typeof status.activity === 'string' && status.activity.trim() !== '' ? status.activity.trim() : 'working'
  const line = act.split('\n')[0].slice(0, 80)
  return `${status.model || 'opencode'} · ${elapsed(status.elapsed_seconds)} · ${line}`
}

/** The final report Claude reads when the Attempt is no longer running. */
export function finalReport(role, s) {
  const files = Array.isArray(s.changed_files) && s.changed_files.length ? s.changed_files.map(f => `- ${f}`).join('\n') : '(none)'
  const worker = s.outcome && s.outcome.worker ? s.outcome.worker : 'unknown'
  return [
    `[opencode-${role}] ${s.state} · worker=${worker} · ${s.model || 'unknown model'} · ${elapsed(s.elapsed_seconds)}`,
    '',
    'Report:',
    typeof s.report === 'string' && s.report.trim() !== '' ? s.report.trim() : '(no report)',
    '',
    'Changed files:',
    files,
    '',
    `Task: ${s.task_id}`,
    `Session: ${s.session_id || 'unknown'}`,
    `Recommended action: ${s.recommended_action || 'inspect'}`,
    ...outcomeLines(s),
    '',
    `This is the worker's claim. Verify it (opencode-delegate verify ${s.task_id} -- <cmd>), then decide (opencode-delegate decide ${s.task_id} accept|retry|reject|take_over --reason ...).`,
  ].join('\n')
}

const DOCTOR = 'opencode-delegate needs OpenCode 2.x on PATH. Diagnose the install: bash scripts/install.sh --doctor (in the workflow-skills checkout), then spawn the subagent again.'

/** Outcome and recovery for an exit code of delegate.sh or of the Attempt; undefined for success or unknown codes. */
export function recovery(code, taskId) {
  const t = taskId || 'TASK'
  switch (Number(code)) {
    case 127: return ['missing or unsupported OpenCode CLI', DOCTOR]
    case 124: return ['the Attempt hit its timeout', `inspect the diff (opencode-delegate show ${t}), then opencode-delegate retry ${t} --reason ... or decide ${t} take_over --reason ...`]
    case 5: return ['the Attempt is still running but stalled', `opencode-delegate wait ${t} to keep waiting, or cancel ${t} --keep-task then retry ${t} --reason ..., or decide ${t} take_over --reason ...`]
    case 4: return ['the provider turn ended incomplete', `opencode-delegate retry ${t} --reason ... (resumes the same Session), or SendMessage to this subagent`]
    case 130: return ['the Attempt was cancelled', `opencode-delegate retry ${t} --reason ... to run it again, or decide ${t} take_over --reason ...`]
    case 2: return ['usage or configuration error', `check opencode-delegate config --json${taskId ? ` and opencode-delegate status ${t}` : ''}, fix it, then spawn again`]
    default: return undefined
  }
}

/** Outcome and Next lines for a Task status that did not end in a worker report. */
export function outcomeLines(s) {
  const t = s.task_id
  const worker = s.outcome && s.outcome.worker
  const stalled = s.state === 'running' && s.liveness && s.liveness.possibly_stalled
  const r = recovery(stalled ? 5 : s.exit_code, t)
  if (r) return [`Outcome: ${r[0]} (exit ${stalled ? 5 : s.exit_code}).`, `Next: ${r[1]}`]
  if (worker === 'no_report' || (s.state !== 'running' && !(typeof s.report === 'string' && s.report.trim()))) {
    return ['Outcome: the worker ended without a final report (no_report).',
      `Next: opencode-delegate recover --reports-only (restores a report present in the stream), else opencode-delegate retry ${t} --reason ... or SendMessage to this subagent.`]
  }
  return []
}

export function errorReport(role, what, taskId, code) {
  const r = recovery(code, taskId)
  return [
    `[opencode-${role || 'worker'}] error · ${what}`,
    taskId ? `Task: ${taskId} (still on record: opencode-delegate status ${taskId}; reconcile with opencode-delegate recover, then retry ${taskId} or decide ${taskId} take_over)` : 'No Task was started.',
    ...(r ? [`Outcome: ${r[0]} (exit ${code}).`, `Next: ${r[1]}`] : []),
  ].join('\n')
}

function newToolUseId() {
  const bytes = crypto.getRandomValues(new Uint8Array(12))
  return `toolu_ocm${Array.from(bytes, b => b.toString(16).padStart(2, '0')).join('')}`
}

async function* say(e, text) {
  yield { kind: 'text', index: 0, text }
  yield { kind: 'stop', stopReason: 'end_turn', usage: null }
  return { turnId: e.turnId, index: e.index, answer: text, toolUses: [], stopReason: 'end_turn', usage: null }
}

async function* toolRow(e, name, input) {
  yield { kind: 'tool', index: 0, id: newToolUseId(), name }
  yield { kind: 'input', index: 0, json: JSON.stringify(input) }
  yield { kind: 'stop', stopReason: 'tool_use', usage: null }
  return { turnId: e.turnId, index: e.index, answer: '', toolUses: [{ name, input }], stopReason: 'tool_use', usage: null }
}

function bashRow(e, command, description) {
  return toolRow(e, 'Bash', { command, description, timeout: (POLL_SECONDS + 70) * 1000 })
}

export const HANDBACK_TOOL = 'SubagentHandback'

/**
 * Deliver a final report. Claude Code hands a subagent's report to its caller only through a
 * SubagentHandback call, so the first delivery of an Attempt is that call. A step that still
 * arrives after it (a Claude Code without the tool, or a refused call) gets the report as text,
 * which older versions deliver; never a second call, so a re-prompt cannot loop.
 */
async function* deliver($, e, rec, report) {
  if (rec && rec.handback == null) {
    const next = { ...rec, handback: report }
    ours.set(e.agentId, next)
    await $.store.set(KEY(e.agentId), next).catch(() => {})
    return yield* toolRow(e, HANDBACK_TOOL, { message: report })
  }
  return yield* say(e, report)
}

/** Run delegate.sh with --json; resolves to the parsed object or throws with the reason. */
async function delegateJson($, args) {
  const run = await $.process.run(['bash', await delegatePath($), ...args], { timeoutMs: 120_000 })
  let parsed
  try {
    parsed = JSON.parse(run.stdout)
  } catch {
    const why = (run.stderr || run.stdout || '').trim().split('\n').slice(-3).join(' ')
    const err = new Error(`opencode-delegate ${args[0]} exited ${run.exitCode}: ${why || 'no output'}`)
    err.exitCode = run.exitCode
    throw err
  }
  if (parsed && typeof parsed === 'object' && parsed.exit_code == null && recovery(run.exitCode)) parsed.exit_code = run.exitCode
  return parsed
}

// Records of this module's subagents by agentId, so a failure of the store is still known as ours.
const ours = new Map()

async function recordOf($, agentId) {
  if (agentId === undefined) return undefined
  const stored = await $.store.get(KEY(agentId))
  const rec = stored && typeof stored === 'object' && stored.role ? stored : ours.get(agentId)
  if (rec !== undefined) ours.set(agentId, rec)
  return rec
}

/** `retry` arguments for a SendMessage follow-up: first line as the reason, the whole message as the fix. */
export function retryArgs(taskId, message) {
  const text = String(message || '').trim() || 'Continue.'
  const reason = text.split('\n')[0].slice(0, 200)
  return ['retry', taskId, '--json', '--reason', reason, '--', text]
}

export const RUNNING_REFUSAL = taskId =>
  `its OpenCode Attempt on Task ${taskId} is still running, so the message would not reach the worker. ` +
  'Wait for the completion notice and send it then, or stop the subagent first (that cancels the Attempt and keeps the Task).'

async function save($, agentId, rec) {
  ours.set(agentId, rec)
  await $.store.set(KEY(agentId), rec)
}

export const HANDBACK_MAX = 20_000
export const HANDBACK_SYSTEM =
  'Reply with the user message exactly as given, character for character. Change nothing, add nothing, remove nothing.'

/** Auto mode as the step (or, failing that, the spawn) reports it. */
export function inAutoMode(e, rec) {
  const mode = e.permissionMode ?? e.mode ?? (rec && rec.permissionMode)
  return mode === 'auto'
}

function replyText(r) {
  const v = r && typeof r === 'object' && 'value' in r && !('text' in r) ? r.value : r
  if (typeof v === 'string') return v
  if (!v || typeof v !== 'object') return undefined
  if (typeof v.text === 'string') return v.text
  if (typeof v.answer === 'string') return v.answer
  const blocks = Array.isArray(v.content) ? v.content : undefined
  return blocks ? blocks.map(b => (b && typeof b.text === 'string' ? b.text : '')).join('') : undefined
}

/** The final report: in auto mode, a Haiku exact copy when it is one; otherwise the mod's own. */
async function* handBack($, e, rec, report) {
  if (rec && rec.handback != null) return yield* say(e, rec.handback)
  if (!inAutoMode(e, rec) || report.length > HANDBACK_MAX) return yield* deliver($, e, rec, report)
  let copy
  try {
    copy = replyText(await $.model.complete({
      model: 'haiku', system: HANDBACK_SYSTEM, prompt: report,
      maxTokens: Math.min(32_000, Math.ceil(report.length / 2) + 256), timeoutMs: 60_000,
    }))
  } catch {
    copy = undefined
  }
  return yield* deliver($, e, rec, copy === report ? copy : report)
}

async function* modStep($, e, rec) {
  const root = await delegatePath($)
  const done = report => handBack($, e, rec, report)
  // A step after the hand-back (no SubagentHandback tool, or the call refused): the same report as text.
  if (rec.handback != null && rec.pending == null) return yield* say(e, rec.handback)
  if (rec.taskId && rec.pending != null) {
    // A SendMessage follow-up: the next Attempt of the same Task, on the same Session.
    const retried = await delegateJson($, retryArgs(rec.taskId, rec.pending))
    rec = { ...rec, pending: null, done: false, handback: null }
    await save($, e.agentId, rec)
    if (retried.state !== 'running') return yield* done(finalReport(rec.role, { task_id: rec.taskId, ...retried }))
    return yield* bashRow(e, waitCommand(root, rec.taskId), rowTitle(retried))
  }
  if (!rec.taskId) {
    // The subagent's own directory: its worktree under isolation: worktree, else the session's.
    const info = await $.agent.list().then(list => list.find(a => a.id === e.agentId), () => undefined)
    const cwd = (info && info.cwd) || rec.cwd || '.'
    const started = await delegateJson($, [
      'start', '--json', '--role', rec.role, '--cwd', cwd,
      '--launched-by', 'claude-mod', '--agent-id', e.agentId, '--', rec.prompt,
    ])
    if (!started.task_id) throw new Error('opencode-delegate start returned no task id')
    rec = { ...rec, taskId: started.task_id }
    ours.set(e.agentId, rec)
    await $.store.set(KEY(e.agentId), rec)
    if (started.state !== 'running') return yield* done(finalReport(rec.role, started))
    return yield* bashRow(e, waitCommand(root, rec.taskId), rowTitle(started))
  }
  const status = await delegateJson($, ['status', rec.taskId, '--json'])
  if (status.state === 'running' && !(status.liveness && status.liveness.possibly_stalled)) return yield* bashRow(e, waitCommand(root, rec.taskId), rowTitle(status))
  rec = { ...rec, done: true }
  await save($, e.agentId, rec)
  return yield* done(finalReport(rec.role, status))
}

export const POLICY_KEY = 'OPENCODE_SUBAGENT_DELEGATION_POLICY'

export const PLAN_REFUSAL =
  'Plan mode is on, and opencode-worker edits files. Use opencode-researcher for read-only work, or leave plan mode first.'

export const POLICY_REFUSAL = source =>
  `The delegation policy for this directory is off${source ? ` (set in ${source})` : ''}, so no work goes to OpenCode. ` +
  'Do the task yourself, or change the policy with opencode-delegate policy.'

/** Plan mode as the spawn event reports it (permissionMode, the mod name of hooks' permission_mode). */
export function inPlanMode(e) {
  return e.permissionMode === 'plan' || e.mode === 'plan'
}

/** Why a new spawn of a mod type must not start, or undefined. Unreadable policy refuses: off must hold. */
async function spawnRefusal($, e, role) {
  if (role === 'worker' && inPlanMode(e)) return PLAN_REFUSAL
  let conf
  try {
    conf = await delegateJson($, ['config', '--json', ...(e.cwd ? ['--cwd', e.cwd] : [])])
  } catch (err) {
    return `The delegation policy could not be read, so nothing was started (${(err && err.message) || err}).`
  }
  const policy = conf && conf[POLICY_KEY]
  if (policy && policy.value === 'off') return POLICY_REFUSAL(policy.source)
  return undefined
}

export const SETUP_COMMAND = 'opencode-setup'
export const MIN_CLAUDE = '2.1.341'

/** -1, 0 or 1 comparing dotted versions numerically; NaN when either is unreadable. */
export function compareVersions(a, b) {
  const pa = String(a).match(/\d+(\.\d+)*/), pb = String(b).match(/\d+(\.\d+)*/)
  if (!pa || !pb) return NaN
  const x = pa[0].split('.').map(Number), y = pb[0].split('.').map(Number)
  for (let i = 0; i < Math.max(x.length, y.length); i++) {
    const d = (x[i] || 0) - (y[i] || 0)
    if (d) return Math.sign(d)
  }
  return 0
}

/**
 * The setup report from already-gathered facts (pure, for tests):
 * { version, delegatePath, config, doctor } where config is `config --json`, doctor is
 * `route doctor --json`, each undefined when it could not be read.
 */
export function setupReport({ version, delegatePath: onPath, engine, config, doctor }) {
  const ok = b => (b ? 'ok  ' : 'MISSING')
  const lines = ['opencode-mod setup', `${ok(true)} mod loaded (opencode-worker, opencode-researcher registered)`]
  const cmp = version ? compareVersions(version, MIN_CLAUDE) : NaN
  lines.push(Number.isNaN(cmp)
    ? `MISSING Claude Code version unknown (tested minimum ${MIN_CLAUDE})`
    : `${cmp >= 0 ? 'ok  ' : 'OLD '} Claude Code ${version.trim()} (tested minimum ${MIN_CLAUDE})`)
  lines.push(onPath
    ? `${ok(true)} opencode-delegate at ${onPath.trim()}`
    : `${ok(false)} opencode-delegate not on PATH: run bash scripts/install.sh in the workflow-skills checkout`)
  if (engine !== null) lines.push(engine ? `${ok(true)} engine ${String(engine).trim()}` : `${ok(false)} engine: ${NO_ENGINE}`)
  if (config) {
    const v = k => (config[k] ? `${config[k].value} (${config[k].source})` : 'unset')
    lines.push(`${ok(true)} policy ${v(POLICY_KEY)}`)
    lines.push(`     worker model ${v('OPENCODE_SUBAGENT_MODEL')}`)
    lines.push(`     research model ${v('OPENCODE_SUBAGENT_RESEARCH_MODEL')}`)
  } else {
    lines.push(`${ok(false)} policy and models unreadable: run opencode-delegate config`)
  }
  const host = doctor && doctor.hosts && doctor.hosts.claude
  const regs = (host && host.registrations) || []
  const missing = regs.flatMap(r => r.missing_events || [])
  if (!doctor) lines.push(`${ok(false)} routing hooks unknown: run opencode-delegate route doctor`)
  else if (regs.length === 0) lines.push(`     routing hooks: none in settings (the workflow-skills plugin's hooks.json applies while it is enabled)`)
  else lines.push(`${missing.length ? 'PART' : 'ok  '} routing hooks registered in ${regs.map(r => r.path).join(', ')}${missing.length ? `; missing ${missing.join(', ')}` : ''}`)
  return lines.join('\n')
}

async function gatherSetup($, cwd) {
  const run = argv => $.process.run(argv, { timeoutMs: 30_000 }).then(r => (r && r.exitCode === 0 ? r.stdout : undefined), () => undefined)
  const json = s => { try { return s ? JSON.parse(s) : undefined } catch { return undefined } }
  const d = await delegatePath($).catch(() => undefined)
  const [version, onPath, config, doctor] = await Promise.all([
    run(['claude', '--version']),
    run(['bash', '-c', 'command -v opencode-delegate']),
    d ? run(['bash', d, 'config', '--json', ...(cwd ? ['--cwd', cwd] : [])]).then(json) : undefined,
    d ? run(['bash', d, 'route', 'doctor', '--json']).then(json) : undefined,
  ])
  return { version, delegatePath: onPath, engine: d, config, doctor }
}

export function register(on) {
  on('session.start', async ($, e, next) => {
    await $.command.register({ name: SETUP_COMMAND, description: 'Check the workflow-skills OpenCode subagent setup' }).catch(() => {})
    for (const spec of AGENT_SPECS) {
      await $.agent.register({ ...spec, model: 'haiku', omitClaudeMd: true, tools: ['Bash', HANDBACK_TOOL] })
    }
    return next(e)
  }).catch(($, e, next) => next(e))

  on('command.run', { command: SETUP_COMMAND }, async ($, e) => ({ text: setupReport(await gatherSetup($, e.cwd)) }))
    .catch(($, e, next) => next(e))

  on('agent.spawn', async ($, e, next) => {
    if (e.resume && e.resume.agentId !== undefined) {
      const id = e.resume.agentId
      const rec = await recordOf($, id)
      if (rec === undefined) return next(e)
      if (!rec.taskId) {
        // Never started: the message becomes the prompt of the first Attempt.
        await save($, id, { ...rec, prompt: e.prompt || rec.prompt })
        return next(e)
      }
      const status = await delegateJson($, ['status', rec.taskId, '--json'])
      if (status.state === 'running') return { deny: RUNNING_REFUSAL(rec.taskId) }
      await save($, id, { ...rec, pending: e.prompt || '', done: false })
      return next(e)
    }
    const role = roleOfType(e.subagentType)
    if (role !== undefined && !e.resume) {
      const refusal = await spawnRefusal($, e, role)
      if (refusal) return { deny: refusal }
    }
    const spawned = await next(e)
    if (role === undefined || e.resume || !spawned || spawned.agentId === undefined) return spawned
    const rec = { role, cwd: e.cwd || null, prompt: e.prompt, taskId: null, permissionMode: e.permissionMode ?? e.mode ?? null }
    ours.set(spawned.agentId, rec)
    // The store keeps the record across a module reload; a failed write leaves the copy in memory.
    await $.store.set(KEY(spawned.agentId), rec).catch(() => {})
    return spawned
  }).catch(($, e, next) => next(e))

  on('turn.step', async function* ($, e, next) {
    if (e.agentId === undefined) return yield* next(e)
    let rec
    try {
      rec = await recordOf($, e.agentId)
    } catch (err) {
      if (!ours.has(e.agentId)) return yield* next(e)
      const known = ours.get(e.agentId)
      return yield* deliver($, e, known, errorReport(known.role, `the mod could not read its state (${err && err.message})`))
    }
    if (rec === undefined) return yield* next(e)
    try {
      return yield* modStep($, e, rec)
    } catch (err) {
      // A failed or timed-out process call ends the turn: never another wait row.
      const live = ours.get(e.agentId) || rec
      return yield* deliver($, e, live, errorReport(rec.role, String((err && err.message) || err), live.taskId || rec.taskId, err && err.exitCode))
    }
  }).catch(async function* ($, e, next) {
    if (e.agentId === undefined || !ours.has(e.agentId)) return yield* next(e)
    const known = ours.get(e.agentId)
    return yield* deliver($, e, known, errorReport(known.role, `the mod failed (${next.error ? next.error.kind : 'unknown'})`))
  })

  // Stopping the subagent cancels the running Attempt and keeps the Task for the supervisor.
  on('turn.complete', async ($, e, next) => {
    if (e.agentId === undefined || !(e.isAborted || e.reason === 'aborted')) return next(e)
    const rec = await recordOf($, e.agentId)
    if (rec !== undefined && rec.taskId && !rec.done) {
      await $.process.run(['bash', await delegatePath($), 'cancel', rec.taskId, '--keep-task', '--json'], { timeoutMs: 60_000 })
      await save($, e.agentId, { ...rec, pending: null, done: true })
    }
    return next(e)
  }).catch(($, e, next) => next(e))

  // A mod subagent runs its own Task's wait and nothing else.
  on('tool.call', async ($, e, next) => {
    if (e.agentId === undefined) return next(e)
    const rec = await recordOf($, e.agentId)
    if (rec === undefined) return next(e)
    if (e.tool === 'Bash' && rec.taskId && e.command === waitCommand(await delegatePath($), rec.taskId)) return next(e)
    if (e.tool === HANDBACK_TOOL && rec.handback != null) return next(e)
    return { deny: 'An opencode subagent runs only its own opencode-delegate wait and the hand-back of its report.' }
  }).catch(($, e, next) => (e.agentId !== undefined && ours.has(e.agentId) ? { deny: 'The opencode-mod plugin failed; nothing was run.' } : next(e)))

  on('tool.check', { tool: 'Bash' }, async ($, e, next) => {
    if (e.agentId === undefined) return next(e)
    const rec = await recordOf($, e.agentId)
    if (rec === undefined) return next(e)
    // tool.check carries the tool's arguments under e.input; tool.call carries them as fields.
    const command = e.input && typeof e.input === 'object' ? e.input.command : e.command
    return rec.taskId && command === waitCommand(await delegatePath($), rec.taskId)
      ? { decision: 'allow', reason: "The opencode subagent's own wait on its Task." }
      : { decision: 'deny', reason: 'An opencode subagent runs only its own opencode-delegate wait.' }
  }).catch(($, e, next) => next(e))
}
