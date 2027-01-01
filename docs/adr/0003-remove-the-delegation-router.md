# The delegation router is removed; OpenCode runs when the user asks

Hooks used to deny every native subagent call until the supervisor recorded a routing decision, so that settled work would go to the cheap OpenCode worker. One user's audit log from 2026-09-17 to 2027-01-01 shows it did not pay for itself: 516 denials, 514 of them only asking for a decision, and of 435 recorded decisions 374 (86%) went native anyway while 49 (11%) went to OpenCode. Each denial cost extra turns of a large context. The worker did not depend on it: 1,179 of 1,553 recorded Tasks were accepted, and at most 49 came from a routing decision.

So the router, its hooks, its tests and its evals are gone. The worker, the researcher, the policy values and the `opencode-mod` plugin are unchanged.

## Consequences

- Nothing enforces delegation. Under `explicit` the user asks for OpenCode; under `auto` only the skill text suggests it.
- Old hook entries outlive the code. `delegate.sh route hook` therefore stays a silent no-op: the shim older versions installed denies every native subagent when that command fails. Any other `route` command exits 2, so it cannot run as a legacy task prompt.
- A `--copy` install and an installed plugin run their own copy of the router, so they keep blocking until `install.sh --copy` is re-run or the plugin is updated. `install.sh` and `--doctor` warn about such a plugin.
- `scripts/install.sh` deletes the old entries, also under `--no-hooks`.
- The router's state in `$XDG_STATE_HOME/workflow-skills/routing/` is left for the user to delete.
- `OPENCODE_SUBAGENT_READONLY_AGENTS` has no effect. Config files that still set it get no warning.
