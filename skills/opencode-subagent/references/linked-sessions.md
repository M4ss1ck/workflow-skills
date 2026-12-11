# Linked Sessions

## When a Task is linked

At launch, under the effective `OPENCODE_SUBAGENT_LINK` (global `subagents.conf`, overridden by the repo's `.workflow-skills/subagents.conf`, shown by `opencode-delegate config` with its source, removed with `config --repo unset OPENCODE_SUBAGENT_LINK`):

| Setting | Condition | Result | `link_fallback_reason` |
|---|---|---|---|
| `off` | any | standalone, no link attempted, no event | `null` |
| `auto` | OpenCode older than 2.4 (or its version is unreadable) | standalone | `unsupported_opencode` |
| `auto` | `OPENCODE_SESSION_ID` unset | standalone | `no_parent_env` |
| `auto` | no host server found (below) | standalone | `host_not_found` |
| `auto` | the host server answers `session.get` with an HTTP error (404, 400) | standalone | `parent_not_found` |
| `auto` | `session.get` gets no HTTP reply (server down, refused) | standalone | `service_unreachable` |
| `auto` | the host server is older than 2.4 | standalone | `unsupported_opencode` |
| `auto` | `session.create` fails | standalone, with a stderr warning | `create_failed` |
| `auto` | parent found, child created | linked | `null` |

The checks run in that order; the first that fails names the reason. Each fallback writes `link_fallback_reason` on the Task and a `link_fallback` event.

**Per-launch flags.** `--link` and `--no-link` override the key for one launch: `start`, `run`, and `retry --new-session`.

- `--no-link`: standalone, nothing attempted, no fallback recorded (same as `off`).
- `--link`: linked even under `off`. When nothing is linkable (`unsupported_opencode`, `no_parent_env`, `parent_not_found`, `service_unreachable`) it is a usage error, exit 2, naming the reason, and no Task is created. `create_failed` happens after the Task exists, so it still falls back, recorded and warned.
- Both are usage errors with `--resume` (a resumed Session keeps its server) and on a `retry` without `--new-session`.
- `retry --new-session --link` turns a standalone Task linked; its old standalone Session is archived through `--standalone`. `retry --new-session --no-link` turns a linked Task standalone; its linked Sessions stay in `linked_sessions` on the Task and are never archived.

A Session resumed into a new Task keeps the server of the Task that owned it.

## Will a launch here link?

`opencode-delegate link-status [--json] [--link|--no-link]` answers before you launch: the verdict and its reason, the key's value and source (`default` or the conf file), any flag, whether `OPENCODE_SESSION_ID` is set, service reachability (`reachable`, `reachable_parent_not_found`, `unreachable`, or `not_checked` under `off` or an unsupported CLI) and the OpenCode version against the 2.4 minimum. JSON fields: `key`, `value`, `source`, `flag`, `parent_env`, `service`, `opencode_version`, `min_version`, `version_ok`, `would_link`, `reason` (a fallback reason, `off`, or `null`). `route doctor` carries the same object under `link`, and `scripts/install.sh --doctor` prints it as its `link` line.

## The host server

Every OpenCode server on a machine shares one session database, so any of them answers `session.get` for the parent. Only the server that **hosts** the chat wakes it when the child finishes and shows the child live in its sidebar. OpenChamber runs its own server beside the background service (`opencode serve --service`, which `opencode api` and `opencode run` reach by default), so a child created and run on the background service is parented correctly in the database yet never appears or wakes the chat.

`delegate.sh` therefore finds the host: OpenCode runs the bash tool inside the server process, so the host is the nearest ancestor of the delegating shell that listens on a TCP port (`ss -ltnp`, else `lsof`) and answers `session.get` for `OPENCODE_SESSION_ID`. `OPENCODE_SUBAGENT_SERVER=<url>` names it instead. The URL is recorded as `server_url` on the Task, and every call for a linked Session (create, move, run, export, archive, interrupt, liveness probes) passes `--server <url>`; the CLI authenticates with the `OPENCODE_PASSWORD` the host injects. The host's version, read from the CLI's version-mismatch warning, must be 2.4 or newer. `link-status` shows the host and its version. Tasks linked before `server_url` existed keep using the background service.

## What a linked launch does

1. `opencode api --server <host> session.create` (no `--standalone`) with `parentID`, the Task/Attempt title, the role's agent, the model, `permissions: []` (always: a child otherwise inherits the parent session's rules) and `metadata.workflow_skills.task_id`. The id is written to the Task before launch.
2. `session.move` into the Task's working tree, then `session.get` to read it back. A mismatch fails the Attempt as infrastructure (`failure_class: session_move_failed`), launches no worker, and archives the stray child on the service.
3. `opencode run --server <host> --session <id> --format json --agent ... --model ...` without `--standalone`. Export and archive calls also go through the host.

Retries stay nested under the chat that launched the Task. A same-Session `retry` or `resume` continues the existing child on the service (no new `session.create`, never `--standalone`), so the new Attempt wakes the same parent. `retry --new-session` creates a new linked child under the same parent, with the same create contract as the first launch (`permissions: []`, moved into the Task tree). If that parent no longer exists, the new child nests under the current caller when it is linkable; otherwise the retry runs standalone with `link_fallback_reason: parent_not_found`. Either way a `link_parent_gone` event names the old and new parent, and the superseded linked Session is not archived. Linked Sessions are never archived (terminal decisions, `--new-session`, the `archive` sweep): each skip is a `session_archive_skipped` event.

Task fields: `link` (`linked`|`standalone`), `parent_session_id`, `linked_sessions` (every linked child the Task created), `link_fallback_reason`, `server` (`service`|`standalone`). `show` prints a `LINK:` line; the `--json` flat view carries `link` and `parent_session_id`. Events: `session_linked`, `link_fallback`, `session_moved`.

## Stopping a linked worker

Cancel and the hard timeout kill the runner's process group as for any Task, then call `opencode api session.interrupt --param sessionID=<id>` on the service, since a killed client does not always end the turn there. `recover`, finding a linked runner dead while the service still knows its Session, interrupts it the same way. The result is a `session_interrupted` event (`interrupted: true|false`, `reason: cancel|timeout|recover`); `false` just means nothing was running. A failed call warns on stderr and records `session_interrupt_failed`; it never changes the stop's outcome or exit code. Standalone Tasks never call it.

If the service dies or restarts while a linked Attempt runs, the runner notices on its next poll (each poll probes `session.get`), or from the client's connection error, and ends the Attempt with `failure_class: service_unavailable` and `recommended_action: retry_new_session`, plus a `service_lost` event, instead of waiting for the stall timer. `recover` classifies a dead linked runner whose service is unreachable the same way. Run `delegate.sh link-status` before retrying.

## Live smoke check (after an OpenCode upgrade)

Run against the host server with throwaway sessions only: `S` is the `server` `link-status --json` reports from inside the chat, and every `opencode` call below takes `--server $S`. `P` is a parent you create for the check, never a real chat.

```bash
S=$(opencode-delegate link-status --json | jq -r .server)
P=$(opencode api --server $S session.create --data '{"title":"smoke parent"}' | jq -r .data.id)
```

1. **A child on the service wakes its parent.** Create `C` with `{"parentID":"'$P'","permissions":[]}`, run `opencode run --session $C "reply OK"` (no `--standalone`), then `opencode session export $P`: the parent holds a `background-result` message and its last assistant message has `finish: "stop"`.
2. **Permission inheritance.** Set a rule on `P` (`session.update` with `permissions`), create one child without `permissions` and one with `[]`, and `session.get` both: only the first carries the parent's rules.
3. **`session.move` keeps `parentID`.** `session.move` a child to another directory, `session.get` it: the new `location.directory` and the same `parentID`.
4. **`--standalone` aborts the parent.** Run a fresh child with `opencode run --standalone --session $C2 "reply OK"`: the parent's woken turn ends with `finish: "error"` (Step interrupted). This is why linked Tasks never use `--standalone`.
5. **Killing the client aborts the turn, and `session.interrupt` reports it.** Start `opencode run --session $C3 "count slowly to 200, one number per line"` (no `--standalone`) and `kill -9` it after a few seconds. Then `opencode api session.interrupt --param sessionID=$C3`: it returns `true` if the turn was still running, `false` if the kill already ended it. Wait a few seconds and export `C3`: no new parts after the interrupt, and the last assistant message is finished. If the call fails or its output is not a boolean (bare or under `data`, or `{interrupted: bool}`), `provider_interrupt_session` in `delegate.sh` needs updating.

Clean up: archive every child and `P` (`opencode api patch /api/session/<id> --data '{"archived":true}'`) or delete them in the app.
