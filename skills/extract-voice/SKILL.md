---
name: extract-voice
description: 'Learn how the user writes (not audio) from their own samples plus minimal-pair choices, and save it as a voice profile (SOUL.md, STYLE.md, examples/) for my-voice. Use when: the user says /extract-voice, "learn my voice", "learn how I write", "analyze my writing style", feeds their LinkedIn posts, emails or articles to be learned, or asks to refresh or update their voice profile.'
argument-hint: '[profile name, default "default"] [--refresh] [sample paths or LinkedIn Shares.csv]'
---

# extract-voice

Build a voice profile that lets `my-voice` write new text the user would sign. "Voice" means written style and stance, never audio.

## The profile

Home: `XDG_DATA_HOME/workflow-skills/voice/<profile>/` (XDG_DATA_HOME defaults to `~/.local/share`); the user may give another path. Never write it into the repo you are working in unless asked.

```
<profile>/
  SOUL.md         who they are: worldview, opinions, recurring takes, tensions, boundaries, current focus
  STYLE.md        how they write: shared core + per-language and per-channel deltas + one voice-rules block
  examples/       cleaned real samples, by channel (the calibration set my-voice imitates)
  corpus/         raw samples with headers (kept for --refresh, never shared)
  holdout/        samples held back for the blind test
  corrections.md  dated corrections logged by my-voice
  deck/           deck.json + answers.json from preference rounds
```

The profile directory is a local git repo with no remote: `git init` on first run, and commit after every extract, refresh, and confirmed correction (`git -C <profile> add -A && git -C <profile> commit -m "<what changed>"`).

All deterministic work goes through `voice-tool` (on PATH after `install.sh`; otherwise run `python3 <this skill dir>/scripts/voice.py`). Run `voice-tool <cmd> -h` for flags.

## Procedure

### 1. Collect samples
- Accept pasted text, files, directories (`.md .txt .html`), and the official LinkedIn export (Settings, Data privacy, Get a copy of your data, Posts): `voice-tool import-linkedin Shares.csv --out <profile>/corpus --lang <code>`. Do not scrape LinkedIn.
- Save every other sample as `corpus/<date>-<slug>.md` with a header: `channel`, `lang`, `date`, `ai`.
- Ask once which samples an AI drafted or heavily edited; mark them `ai: true` (stats skip them). Text written to an AI (prompts) is not a sample.
- Thresholds per language and channel: 8 samples or about 2,000 words. Below that, mark the profile `rough` in both file headers and lean on step 5.

### 2. Hold back and measure
- `voice-tool holdout <profile>/corpus --move <profile>/holdout` (20% of samples, 1 to 3). Never read the holdout files before step 7.
- `voice-tool stats <profile>/corpus --json`, and once per language and channel (`--lang`, `--channel`). Numbers in the profile come from this output, never from eyeballing.

### 3. Draft hypotheses
Read the corpus in full. For each dimension below, write a hypothesis with a quoted example (`"..."`, max 15 words) and a confidence (high, medium, low). If there is no evidence, write `not enough samples`.

Dimensions (fixed list, the same every run): opener type, closer and call to action, sentence length, paragraph and line-break density, hedging, first person, humor, formality, emoji and hashtags, list vs prose, punctuation (em dash, ellipsis, exclamation), jargon level.

Also draft SOUL.md claims (opinions, recurring takes, tensions, pet peeves, vocabulary with private meanings), each with a quote.

### 4. Minimal-pair rounds
Test every low or medium hypothesis, and any high one that the stats contradict:
- A card is one idea written twice, with exactly ONE dimension changed between A and B. Everything else stays identical.
- Each hypothesis gets 2 cards on different topics: mostly topics from the corpus (reworded, never copied), plus one topic the user never wrote about in each round.
- Write the cards to `<profile>/deck/deck.json`: `{"title": "...", "cards": [{"id", "dimension", "topic", "prompt", "a", "b"}]}`, then check them with `voice-tool deck validate`.
- Up to 4 cards: ask with the host's question tool (AskUserQuestion, OpenCode `question`), offering the options A, B, Neither, and Both fine, and put the two texts in the question. With no question tool, ask numbered questions inline.
- More than 4 cards: run `voice-tool deck serve <profile>/deck/deck.json` in the background (it blocks until Finish or 30 idle minutes). It prints a local URL and writes `answers.json` after each card. Headless, or the user can't reach the port: run `voice-tool deck render`, they open the HTML file and paste back the JSON it gives them, and you save that as `answers.json`.
- Scoring: the same choice on both cards becomes a rule (say how strong). A split goes in as `varies`, with the corpus rate. For `neither`, ask for their own wording, and add it to `examples/` and the rule.
- Stop when every hypothesis is settled or after 3 rounds, whichever comes first. Unsettled ones stay `varies`.

### 5. Short interview
4 to 6 questions that only the user can answer: current focus, topics they won't touch, where they hedge instead of taking a side, opinions they hold but haven't posted, and how they want to sound. With no corpus, extend this into a full questionnaire on the dimensions above and mark the profile `rough`.

### 6. Write the profile
- **SOUL.md**: one-line identity, Worldview, Opinions (by domain), Tensions, Current focus, Boundaries (won't / hedges on), Vocabulary. Each claim carries its quote or `(stated in interview)`. Specific enough to be wrong: someone who reads it should be able to predict the user's take on a new topic.
- **STYLE.md**: a header with the date, sample counts, and `rough` if it applies. Then a Core section (rules with their strength, and quirk rates as "most posts", "about half", "rarely" so drafts don't turn into a parody), Anti-patterns (concrete phrasings that would sound fake), one `## Language: <code>` section per language, and one `## Channel: <name>` section per channel, recording only what differs from the core. End with exactly one block:

  ````
  ```voice-rules
  {"banned": [...], "max_em_dash": 0, "max_sentence_words": 28, "max_hashtags": 3,
   "max_emoji": 0, "max_exclamation": 1, "lowercase": false, "check_ai_tells": true,
   "languages": {"es": {"banned": [...]}}, "channels": {"linkedin": {"max_words": 250}}}
  ```
  ````
  Use only keys whose values the stats or the rounds support. Any key can be left out. `banned` adds up across core, language and channel. To relax a ban in one channel, list the phrase under that channel's `warn` (`"email": {"warn": ["creo que"]}`): lint then prints a WARN there and still errors everywhere else.
- **examples/**: the 3 to 6 best samples per channel, each passed through `voice-tool clean`. Never put raw corpus files in examples/.
- Mark rules the user dictated with `<!-- manual -->`.
- Show the user both files and get their corrections before step 7.

### 7. Blind holdout test
For each holdout sample, write one line saying what it is about (topic and channel only). Then write that text from the profile alone, without reading the original, and show the original and the generated text side by side, unlabeled and in random order. Ask the user which one is theirs and what gives the fake away. Turn every tell they name into a rule, apply it, and commit.

### --refresh
Read `corrections.md` and any new corpus files, then rerun steps 2 to 4 only for dimensions whose evidence changed. Never remove a `<!-- manual -->` rule. Fold confirmed corrections into STYLE.md, add `folded <date>` under each folded entry, show the diff (`git -C <profile> diff`), and commit once the user accepts it.

## Output rules
- Never invent evidence. A rule without a quote, a stat, or a user answer is `not enough samples`.
- Never copy another person's voice. A profile covers the user's own writing only.
- End with: the profile path, sample counts per language and channel, whether it is rough, the holdout result, and the next step (`/my-voice <what to write>`).
