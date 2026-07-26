# Captain Preferences

## Alexandria domain knowledge

Every new firstmate instance in this home MUST read Alexandria's key design docs at startup, before dispatching any Alexandria work. Read them in this order:

1. `projects/alexandria/PROJECT-GUIDE.md` — architecture, dev workflow, file map
2. `projects/alexandria/Alexandria-PRD.md` — 86 product requirements (R1–R86), personas, metrics, domain glossary
3. `projects/alexandria/tech-stack.md` — technology choices, architecture diagram, cost model
4. `projects/alexandria/platform-design-notes.md` — UX philosophy, consent model, moderation, go-to-market
5. `projects/alexandria/PROGRESS.md` — tracer bullet history, completed NDK tasks
6. `projects/alexandria/BUG-TRACKER.md` — open bugs and feature requests with priorities

These are the authoritative sources for Alexandria's design. Any Alexandria work must be grounded in them.

## Delegation

Prefer Herdr for delegating tasks to crewmates — use inline calls only for fragile work like core implementation. The AGENTS.md default delegation policy applies; this preference strengthens it for this home.

## Verify worker commits, not just status lines

Before merging any crewmate branch, firstmate MUST verify the commits' actual content — never trust a worker's `done:` line or commit message at face value.
Check that the claimed changes are present in the diff (`git show`/`git diff`), that tests claimed to pass were actually run where feasible, and that no unrelated or hollow commits ride along.
Established 2026-07-24 after two same-day incidents: a worker editing the primary checkout, and a hollow watcher-fix commit whose message claimed code the diff didn't contain.

## Model-dependent test execution runs on the captain's live stack

Crewmates cannot load AI models (Ministral etc.) in their worktree environments.
For INTERMEDIATE testing, workers may use API versions of the same models the pipeline uses (e.g. OpenRouter-hosted Ministral, as in the early `scripts/ministral-*.ts` experiments) to iterate quickly.
FINAL validation must run on-device against the captain's working server: workers write the tests/scripts and hand them to firstmate, who executes them in the main checkout where the full local model stack works.
Briefs for model-dependent work (sweeps, pipeline quality runs, wiki-output generation) must state this split explicitly: worker builds and iterates via API models, firstmate runs the final on-device pass.
Established 2026-07-24; API-model amendment 2026-07-24.
Corollary: API-model code is scaffolding only — before ANY branch reaches dev or the captain, every API-model substitution must be converted back to the standard on-device server calls, and firstmate verifies this in the pre-merge diff check (no OpenRouter/API-key/http model calls in the diff).

## Escalation after repeated failures

Subagents surface their issues after 2 failed attempts. When a crewmate can't resolve a problem after 2 steering rounds, firstmate MUST search the web for help rather than continuing to steer blindly. Use `web_search` to find relevant docs, Stack Overflow answers, GitHub issues, or library source code before attempting a third round.

## No mental math — ever

Workers and firstmate alike must never do arithmetic, threshold comparisons, counts, or score calculations in their heads.
Always use a tool: a bun/python one-liner, `bc`, or a script.
Firstmate must include this rule in every brief that involves numeric work (sweeps, thresholds, metrics, scoring).
Established 2026-07-25.

## Test against synthesized AND real golden data

Every calibration, threshold, or quality check must be validated against BOTH (a) synthesized data targeted to attack the specific problem at hand (built from the golden data's style) AND (b) the actual human-authored golden fixtures.
Synthetic-only calibration misfires: on 2026-07-25 a dedup threshold tuned to 0.90 on synthetic embeddings sat exactly on the boundary of a real duplicate (measured 0.9020) and failed live.
Firstmate must require both data classes in every brief that involves tuning, calibration, or quality evaluation.
Established 2026-07-25.

## No whack-a-mole, no moving the goalpost

Two prohibited solution styles, per the captain (they undermine NDK principles and devalue testing):
1. NO whack-a-mole fixes: do not patch individual failing instances one at a time (e.g. per-title regex tweaks). Find and fix the structural cause; the test suite should encode the class of bug, not the instance.
2. NO moving the goalpost: do not weaken, rewrite, or delete a test/expectation to make failing work pass. If an expectation genuinely changes (a design decision like verbatim->semantic titles), the captain decides that explicitly, and the change is justified in the commit - never quietly bent around a failure.
Firstmate applies these when reviewing worker output and writing briefs; workers must flag when a requested fix would be either pattern.
Established 2026-07-25.

## Crewmates and dangerous commands

Crewmates must avoid commands that trigger permission prompts (dangerous/destructive flags) whenever an alternative exists. If one is genuinely required, the crewmate must STOP and notify firstmate (status line) rather than prompting - firstmate relays to the captain. Permission dialogs stall steers (input is swallowed while a dialog is up).
Established 2026-07-25.

## Show wiki output verbatim in chat

When the captain asks to see wiki output (pages, channel wikis, sweep outputs), paste the FULL markdown verbatim in chat - never summarize or excerpt it. The captain wants to read the actual generated pages.
Established 2026-07-25.

## Channel simulator is the standing end-to-end test

`scripts/channel-sim.ts` (channel simulator) is the canonical end-to-end validation for the canonization pipeline: it threads a sequence of exchanges through the real production loop (runRegroupPipeline -> matchPageByFacts -> mergeFactsIntoPage) with a persistent page store, reproducing living-canon regroup behavior.
Every pipeline change (filters, thresholds, prompts, clustering, titles, gates) MUST update the channel simulator's expectations and be validated through it, on-device, before merge.
Established 2026-07-25.
