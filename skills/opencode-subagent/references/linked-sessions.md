# Linked Sessions

## When a Task is linked

At launch, under the effective `OPENCODE_SUBAGENT_LINK` (global `subagents.conf`, overridden by the repo's `.workflow-skills/subagents.conf`, shown by `opencode-delegate config` with its source, removed with `config --repo unset OPENCODE_SUBAGENT_LINK`):

| Setting | Condition | Result | `link_fallback_reason` |
|---|---|---|---|
| `off` | any | standalone, no link attempted, no event | `null` |
| `auto` | `OPENCODE_SESSION_ID` unset | standalone | `no_parent_env` |
| `auto` | `session.get` on the background service fails | standalone | `parent_not_found` |
| `auto` | `session.create` fails | standalone | `create_failed` |
| `auto` | parent found, child created | linked | `null` |

A Session resumed into a new Task keeps the server of the Task that owned it.

## What a linked launch does

1. `opencode api session.create` (no `--standalone`) with `parentID`, the Task/Attempt title, the role's agent, the model, `permissions: []` (always: a child otherwise inherits the parent session's rules) and `metadata.workflow_skills.task_id`. The id is written to the Task before launch.
2. `session.move` into the Task's working tree, then `session.get` to read it back. A mismatch fails the Attempt as infrastructure (`failure_class: session_move_failed`), launches no worker, and archives the stray child on the service.
3. `opencode run --session <id> --format json --agent ... --model ...` without `--standalone`. Export and archive calls also go through the service.

`retry --new-session` creates a new linked child under the same parent. Linked Sessions are never archived (terminal decisions, `--new-session`, the `archive` sweep): each skip is a `session_archive_skipped` event.

Task fields: `link` (`linked`|`standalone`), `parent_session_id`, `link_fallback_reason`, `server` (`service`|`standalone`). `show` prints a `LINK:` line; the `--json` flat view carries `link` and `parent_session_id`. Events: `session_linked`, `link_fallback`, `session_moved`.

## Live smoke check (after an OpenCode upgrade)

Run against the background service with throwaway sessions only. `P` is a parent you create for the check, never a real chat.

```bash
P=$(opencode api session.create --data '{"title":"smoke parent"}' | jq -r .data.id)
```

1. **A child on the service wakes its parent.** Create `C` with `{"parentID":"'$P'","permissions":[]}`, run `opencode run --session $C "reply OK"` (no `--standalone`), then `opencode session export $P`: the parent holds a `background-result` message and its last assistant message has `finish: "stop"`.
2. **Permission inheritance.** Set a rule on `P` (`session.update` with `permissions`), create one child without `permissions` and one with `[]`, and `session.get` both: only the first carries the parent's rules.
3. **`session.move` keeps `parentID`.** `session.move` a child to another directory, `session.get` it: the new `location.directory` and the same `parentID`.
4. **`--standalone` aborts the parent.** Run a fresh child with `opencode run --standalone --session $C2 "reply OK"`: the parent's woken turn ends with `finish: "error"` (Step interrupted). This is why linked Tasks never use `--standalone`.

Clean up: archive every child and `P` (`opencode api patch /api/session/<id> --data '{"archived":true}'`) or delete them in the app.
