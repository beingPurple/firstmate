Mode: omp extension-based background wake.

When this session owns supervision and away mode is not active:
1. Drain first with `bin/fm-wake-drain.sh`.
2. Confirm that omp auto-loaded the tracked watcher extension (plain `omp`; `.omp/extensions/*.ts` auto-discovery needs no project-trust approval, verified empirically); if not, restart with `-e __FM_OMP_EXT__` as an auto-discovery-independent fallback.
3. First cycle only: make the one required `fm_watch_arm_omp` call.
   Never run `bin/fm-watch-arm.sh` through omp's bash tool because that foreground arm can wedge the agent and bypasses extension-owned cleanup.
4. If the extension says no live session holds the lock, run `bin/fm-session-start.sh` to reclaim the session lock, then call `fm_watch_arm_omp` again.
5. The extension starts `bin/fm-watch-arm.sh --restart`, keeps the child attached to the live omp process, and owns every later successor launch.
6. After an actionable child close, the extension rechecks session-lock ownership and verifies one successor before it delivers the follow-up wake; its bounded fallback is defined in `docs/watcher-continuity.md`.
7. Ordinary work, turn completion, and ordinary signal, stale, check, heartbeat, or other wake handling: do not call `fm_watch_arm_omp` again because continuity is extension-owned rather than model-memory-owned.
   Ordinary same-process session replacement (`/new`, `/resume`, `/fork`, reload) retires only the prior session's arm ownership, so the replacement session arms a fresh cycle on its own and a first-cycle call into it is the same `watcher: unchanged` no-op.
   The generation-owner contract lives in `__FM_OMP_EXT__`.
8. An unexpected child close enters bounded exponential retry, and an exhausted retry or lost session lock is surfaced as a watcher failure instead of disappearing.
9. Missing, failed, or unhealthy cycle only: if a later notification explicitly reports one of those repair conditions, drain queued wakes, inspect the failure text, call `fm_watch_arm_omp`, and restart omp with the extension loaded if needed.
   A redundant call while the extension owns an arm child or scheduled retry is an ownership-based `watcher: unchanged` no-op, not an independent health claim.
10. Never use shell `&` for watcher supervision.
    The arm mechanism above is extension-owned, not a model tool call.
    Unlike Pi's turn-end guard extension, the omp extension does not currently wire a PreToolUse-equivalent seatbelt, so nothing here automatically denies a manual backgrounded or piped arm attempt for omp; treat the rule above as a behavioral requirement, not an enforced one.

omp does not have a Stop hook equivalent, so one tracked extension, `__FM_OMP_EXT__`, replaces both Pi's watcher extension and its turn-end guard extension: it arms and monitors the watcher cycle and injects wake follow-ups at agent boundaries (`agent_settled`/`agent_end`) in a single file.
It is a tracked, project-local `.omp/extensions/*.ts` file that omp auto-discovers on every bare `omp` launch; `bin/fm-session-start.sh` reports when the running omp session has not loaded it.
