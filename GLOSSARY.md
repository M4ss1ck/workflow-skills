# workflow-skills

Skills, hooks and plugins that shape how coding agents work across sessions and providers.

## Context watch

**Context size**:
The tokens the model re-read on its last call in a session; what every next turn pays for.
_Avoid_: Context usage, token count

**WARN**:
The first context-size threshold (200k by default), where the model finishes its step and stops.

**URGE**:
The second context-size threshold (400k by default), where the model stops at the next safe point, even mid-step.

**Handoff file**:
A Markdown file the model writes so a different session can pick up the current work cold.
_Avoid_: Handoff doc, session summary

**Handoff prompt**:
Text the user can paste unmodified into a new session to continue the current work; it points at the handoff file, or carries its full contents when the file could not be written.
_Avoid_: Continuation prompt, resume prompt

## OpenCode subagent

**Delegation policy**:
How freely the model may hand work to OpenCode: never (`off`), only when asked (`explicit`), or on its own judgment (`auto`). Under `explicit` and `auto` it also decides which native subagent calls get routed to OpenCode; under `off` native subagents are untouched.

**Global config**:
The user's delegation settings that apply wherever no repo says otherwise.

**Repo config**:
Delegation settings scoped to one repository (and every worktree of it), kept inside the repository but never committed. Overrides the global config key by key.
_Avoid_: Local config, project config

**Effective config**:
The settings actually in force for a given working directory after the repo config is layered over the global config, each value traceable to where it came from.

**Task**:
One unit of delegated work given to a worker or researcher, ending in a supervisor decision.
_Avoid_: Job, ticket

**Attempt**:
One run of a Task, from launch or retry until the worker reports back.
_Avoid_: Run, try

**Session**:
The OpenCode conversation carrying a Task's Attempts, normally one Session shared across all Attempts of that Task.
_Avoid_: Conversation, chat

**Finished Task**:
A Task whose supervisor decision is final, so the Task takes no further Attempts.
_Avoid_: Settled Task, closed Task, done Task

**Superseded Session**:
A Session replaced as a Task's current Session when a retry starts a new Session.
_Avoid_: Orphaned Session, abandoned Session

**Archived Session**:
A Session hidden from the default session lists but kept, still resumable and exportable by id.
_Avoid_: Deleted Session, closed Session

## Compare

**Comparison**:
Running the same work through two candidates on different models, under the same supervision, so the user can pick the better result and learn which model suits that kind of work.
_Avoid_: Bake-off, race, duel

**Candidate**:
One model's attempt at the whole work in a comparison, on its own isolated copy of the repository. It may finish, stall blocked, or be cancelled; each outcome is evidence.
_Avoid_: Contestant, entry, run

**Acceptance criteria**:
What both candidates are judged against, written down and frozen before either one starts.

**Verdict**:
The orchestrator's factual side-by-side of the candidates against the acceptance criteria, ending in a suggested pick. The user makes the pick.
_Avoid_: Decision, winner selection

**Comparison brief**:
The acceptance criteria and the plan of a comparison, written once before the candidates start and never edited afterwards.
_Avoid_: Ledger, state file
