---
name: my-voice
description: 'Write text that sounds like the user, from the voice profile built by extract-voice, and learn from their edits. Use when: the user says /my-voice, "in my voice", "sound like me", "write it like I would", asks for a LinkedIn post, social post, newsletter, email or reply to publish or send under their own name, or pastes the version they actually sent. Do NOT use for code, commit messages, PR bodies, docs, or agent-facing files.'
argument-hint: '[what to write] [--profile NAME] [--channel NAME] [--lang CODE] [--panel] | correct'
---

# my-voice

Draft text the user would sign, using their profile at `XDG_DATA_HOME/workflow-skills/voice/<profile>/` (default profile `default`; XDG_DATA_HOME defaults to `~/.local/share`).

## Before writing
1. Load `SOUL.md`, `STYLE.md`, and the `examples/` for the target channel. If there is no profile, stop and say: run `/extract-voice` first. If STYLE.md says `rough`, warn once per session.
2. Work out the channel (linkedin, email, slack, blog...) and the language from the request. If you can't tell the channel, ask. The language defaults to the language of the request.
3. Facts: use only facts, numbers, names, quotes and anecdotes the user gave in this request or that appear in SOUL.md. For anything missing, put `[ADD: what is needed]` in the text and list it as a question. Never fill the gap with something made up.
4. For posts, articles and newsletters, offer 2 or 3 opening lines that each take a different angle, and let the user pick one or combine them. For short messages (a reply, a DM, a short email), write straight through.

## Write
Follow the STYLE.md core, then the language section, then the channel section; the narrower section wins where they conflict. Hit quirks at their recorded rate, not on every line. Take opinions from SOUL.md and stay inside its Boundaries.

## Check before showing
1. **Lint**: save the draft to a temp file and run `voice-tool lint <file> --style <profile>/STYLE.md --channel <c> --lang <l>`. Fix every ERROR. Fix each WARN, or keep it and say why. If `voice-tool` is not on PATH, check the voice-rules block by hand and say that lint did not run.
2. **AI-tells audit**: ask yourself "what makes this read as AI-written?" and fix it: puffery, trailing -ing clauses, forced groups of three, "not X but Y" flips, tidy summary endings, chatbot closers, hedges this user does not use. Leave these alone where the user's own examples use them.
3. **Nearest examples**: compare against the 2 or 3 closest real examples in `examples/` for rhythm, length, opening and closing. Fix any drift.
4. **`--panel`** (only when asked): five readers each get only the numbered draft, the profile, and their role: someone who knows the user well, an AI-tell hunter, the target reader, an editor, and a stranger. Each one names the sentence numbers that don't sound like the user (at most 80 words) and gives a verdict. Run them as read-only subagents (if the opencode-subagent routing says so, `opencode-delegate start --role researcher`). If the host has neither, run them as separate passes one after another and label the result "not blind". Rewrite only the flagged sentences, and do at most one rewrite round. Where readers disagree, the one who knows the user wins on voice and the target reader wins on content.

## Hand back
1. The final text in one fenced block, with line breaks exactly as they should be published.
2. Then a short **Notes** list: the open `[ADD: ...]` questions, the SOUL.md opinions used, the lint result, and the examples checked against.

## Corrections (`/my-voice correct`, "I'd say it like this", or a pasted final version)
1. Compare the user's version with your draft and name each change in one line ("opens with the ask, not context").
2. Append to `<profile>/corrections.md`: date, channel, `before -> after`, and the rule it suggests.
3. Run the final text through `voice-tool clean` and save it in `examples/<channel>/`.
4. Ask whether each suggested rule should go into STYLE.md now. Only add the confirmed ones, marked `<!-- manual -->`. Everything else waits for `/extract-voice --refresh`.
5. Commit: `git -C <profile> add -A && git -C <profile> commit -m "correction: <summary>"`.

## Output rules
- Draft only; never post or send anything.
- Write as the user, never as another real person.
