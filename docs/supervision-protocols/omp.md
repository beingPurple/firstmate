Mode: omp extension background wake.

When this session owns supervision and away mode is not active:
1. Drain first with `bin/fm-wake-drain.sh`.
2. Confirm the omp primary loaded both project extensions. Launch omp with `-e .omp/extensions/fm-primary-turnend-guard.ts -e .omp/extensions/fm-primary-omp-watch.ts`.
3. First cycle only: make the one required `fm_watch_arm_omp` call.
   Never run `bin/fm-watch-arm.sh` through omp's bash tool because that foreground arm can wedge the agent and bypasses extension-owned cleanup.
4. If the extension says no live session holds the lock, run `bin/fm-session-start.sh` to reclaim the session lock, then call `fm_watch_arm_omp` again.
5. The extension starts `bin/fm-watch-arm.sh --restart`, keeps the child attached to the live omp process, and owns every later successor launch.
6. After an actionable child close, the extension rechecks session-lock ownership and verifies one successor before it delivers the follow-up wake; its bounded fallback is defined in `docs/watcher-continuity.md`.
7. Ordinary work, turn completion, and ordinary signal, stale, check, heartbeat, or other wake handling: do not call `fm_watch_arm_omp` again because continuity is extension-owned rather than model-memory-owned.
8. An unexpected child close enters bounded exponential retry, and an exhausted retry or lost session lock is surfaced as a watcher failure instead of disappearing.
9. Missing, failed, or unhealthy cycle only: if a later notification explicitly reports one of those repair conditions, drain queued wakes, inspect the failure text, call `fm_watch_arm_omp`, and restart omp with both extensions loaded if needed.
   A redundant call while the extension owns an arm child or scheduled retry is an ownership-based `watcher: unchanged` no-op, not an independent health claim.
10. Never use shell `&` for watcher supervision.
    The arm mechanism above is extension-owned, not a model tool call, but a manual recovery probe that backgrounds, pipes, or bundles the arm is denied automatically by the PreToolUse seatbelt wired into the turn-end guard extension.

The turn-end guard extension lives at `.omp/extensions/fm-primary-turnend-guard.ts`.
The watcher extension lives at `.omp/extensions/fm-primary-omp-watch.ts`.
Both are tracked, project-local `.omp/extensions/*.ts` files loaded via omp's `--extension` / `-e` flag.

## Verification

Not yet verified (2026-07-23). Initial implementation — port of Pi's verified watcher and turn-end guard extensions.
Needs a live E2E test: launch omp with both extensions, call `fm_watch_arm_omp`, verify the tool blocks until wake, verify follow-up message delivery, verify turn-end guard blocks blind exits.
