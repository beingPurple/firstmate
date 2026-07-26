# Fleet Learnings

## Crewmate pre-flight (2026-07-23)
When filling the `{TASK}` placeholder in a crewmate brief, check `projects/<repo>/.ndk/sdd/` existence.
If present, prepend a pre-flight instruction: "Read `<project>-PRD.md`, `PROJECT-GUIDE.md`, `tech-stack.md` in the repo root. Load `skill://ndk` and check `.ndk/sdd/` for relevant task briefs."
Also check `data/captain.md` for per-project pre-flight entries.
This must be done BEFORE dispatch — steering after spawn is unreliable (Enter swallowed mid-turn).
NDK only loads on claude/grok harnesses; for other harnesses, include prose NDK workflow instructions instead of `skill://ndk`.

## omp-on-herdr brief double-render (2026-07-24, RESOLVED 2026-07-24)
Spawning an omp crewmate on the herdr backend showed the brief's Task block twice in the pane scrollback.
Root cause (scout `omp-brief-double-render`): omp was the only harness whose launch template sent the brief raw via `$(cat brief)`; all others wrap with `$(__OPINPUT__ encode launch-brief < brief)`.
The omp TUI renders a user message in two forms, and with no prefix both forms looked like verbatim duplicates. The model received it exactly once (session-log verified).
Fixed in `bin/fm-spawn.sh` (omp template now uses encode launch-brief) + regression assertion in `tests/fm-spawn-dispatch-profile.test.sh`; landed as 10e9bf5 on `fm/omp-launch-brief-encode-fix` (awaiting merge).

## omp watcher stale ownership (2026-07-24)
If crewmate status appends stop waking the primary and every script prints "watcher still down" while `fm_watch_arm_omp` says "unchanged - already owns an arm child": the omp watcher extension's `child` var was never cleared after arm-process exit (no releaseChild, no session_start handler, no liveness probe).
Full diagnosis: `data/omp-watcher-continuity/report.md`. Check `.last-watcher-beat` mtime + `ps` for fm-watch-arm before trusting the extension's ownership claim.

## Crewmate edited the primary checkout (2026-07-24)
A ship worker (omp) made its edits in the primary firstmate checkout instead of its treehouse worktree; the worktree-tangle guard caught it.
Recovery: `git diff > /tmp/patch`, steer worker to re-apply + commit in its own worktree, then restore primary (`checkout main`, restore dirty files, delete stray branch). No work lost.
Lesson: briefs must stress absolute-path edits still count as "inside the worktree only"; the isolation assertion alone didn't stop it on omp.
