Mode: omp extension background wake.

When this session owns supervision and away mode is not active:
1. Drain first with `bin/fm-wake-drain.sh`.
2. Confirm the omp primary loaded both project extensions. Launch omp with `-e .omp/extensions/fm-primary-turnend-guard.ts -e .omp/extensions/fm-primary-omp-watch.ts`.
3. Every session, always: make the one required `fm_watch_arm_omp` call before ending the first turn, even when both extensions are loaded and healthy.
   The extension does not cold-start its own arm. Its startup and `session_start` auto-arm paths are gated on session-lock ownership, and that check cannot currently resolve to owned, so nothing arms until this call is made and no wake is ever delivered.
   Do not skip it on the reasoning that continuity is extension-owned: item 7 governs later cycles, not this first arm. Extension-owned continuity begins only once this call has produced a live cycle.
   Never run `bin/fm-watch-arm.sh` through omp's bash tool because that foreground arm can wedge the agent and bypasses extension-owned cleanup.
4. If the extension says no live session holds the lock, run `bin/fm-session-start.sh` to reclaim the session lock, then call `fm_watch_arm_omp` again.
5. The extension starts `bin/fm-watch-arm.sh --restart`, keeps the child attached to the live omp process, and owns every later successor launch.
6. After an actionable child close, the extension starts and readiness-verifies one successor before it delivers the follow-up wake, so sequential terminal signals arrive without a manual re-arm; it leaves singleton enforcement to `bin/fm-watch-arm.sh` rather than rechecking the lock itself, and its bounded fallback is defined in `docs/watcher-continuity.md`.
7. Later cycles only: after the item 3 arm has produced a live cycle, ordinary work, turn completion, and ordinary signal, stale, check, heartbeat, or other wake handling must not call `fm_watch_arm_omp` again, because continuity from that point is extension-owned rather than model-memory-owned. This never excuses skipping the item 3 arm.
8. An unexpected child close enters bounded exponential retry, and an exhausted retry is surfaced as a watcher failure instead of disappearing. Only a wake reason line makes a close actionable, so a cycle that printed `watcher: started` and then reported `FAILED` is retried rather than delivered as a wake. A later fresh arm — the item 9 repair call or an automatic re-arm — begins a new chain with the whole retry budget rather than inheriting the exhausted one.
9. Missing, failed, or unhealthy cycle only: if a later notification explicitly reports one of those repair conditions, drain queued wakes, inspect the failure text, call `fm_watch_arm_omp`, and restart omp with both extensions loaded if needed.
   A redundant call while the extension owns an arm child, a scheduled retry, or an in-flight continuity restoration is an ownership-based `watcher: unchanged` no-op, not an independent health claim.
10. Never use shell `&` for watcher supervision.
    The arm mechanism above is extension-owned, not a model tool call, but a manual recovery probe that backgrounds, pipes, or bundles the arm is denied automatically by the PreToolUse seatbelt wired into the turn-end guard extension.

The turn-end guard extension lives at `.omp/extensions/fm-primary-turnend-guard.ts`.
The watcher extension lives at `.omp/extensions/fm-primary-omp-watch.ts`.
Both are tracked, project-local `.omp/extensions/*.ts` files loaded via omp's `--extension` / `-e` flag.

## Verification

The isolated OMP successor-ordering regression is `tests/fm-omp-watch-extension.test.sh`.
Its current command and direct output are maintained in [`../verification/supervision.md`](../verification/supervision.md#watcher-continuity).

Partially verified live (2026-07-28, omp 17.0.9, herdr backend). Confirmed working:

- Both extensions load by auto-discovery from the worktree's own `.omp/extensions/`, with no `-e` flag needed; the watcher extension self-hashes its loaded version into `state/.omp-watch-extension-loaded`, so a loaded build can be compared against the file on disk.
- `fm_watch_arm_omp` arms a live cycle, returning `watcher: started - omp extension arm child spawned; watcher cycle is live`, and the beacon at `state/.last-watcher-beat` then stays fresh.
- Successor launch is extension-owned: an arm child was observed being replaced without any model call or intervention.
- Wake delivery reaches model context unprompted, as a `FIRSTMATE_OP:`-prefixed `watcher:` injection instructing a drain, and the correlated durable queue records were present at drain.
- Crewmate turn-end signalling produces `state/<id>.turn-ended`, which the watcher absorbs as a benign signal.

Known not working, and the reason item 3 is unconditional: the startup and `session_start` auto-arm paths never fire, because `lockOwnership()` reads the watcher singleton lock's `pid-identity` record rather than the session lock, and that content carries no pid, so the check cannot resolve to owned. Both auto-arm gates are consequently dead code and the first arm must come from the item 3 tool call.

The tool call does not block until a wake: it returns as soon as the arm child is spawned, and the extension's close handler owns successor restoration and wake delivery.

Still unverified live: whether the turn-end guard blocks a blind exit.
