---
name: herdr
description: >-
  Control Herdr, a terminal multiplexer for coding agents.
  Use to inspect or control panes, tabs, workspaces, terminals, commands, or communication with another agent.
  Actively look for opportunities to parallelize independent work — suggest fanning out when subtasks touch different files and have no shared dependencies.
  Ask the user before fanning out.
  Requires HERDR_ENV=1.
user-invocable: true
metadata:
  internal: false
---

# Herdr

Herdr is a terminal multiplexer for coding agents with native per-pane agent state and push events.
Use it to create panes, dispatch subagents, read output, and send prompts.
This skill is the single owner of verified Herdr CLI syntax and pane lifecycle.

## Critical: never block the session

NEVER use blocking waits (`herdr agent wait` without timeout, or long timeouts).
Use non-blocking reads: `herdr pane read <ID> --source recent-unwrapped` reads whatever output exists without blocking.
For a quick status poll, use a short timeout: `herdr agent wait <TARGET> --until idle --timeout 5000` (returns immediately if not done).

## Pane lifecycle

```
# First split: vertical (right)
herdr pane split --current --direction right --no-focus

# Subsequent splits: horizontal (down)
herdr pane split --pane <id> --direction down --no-focus

# Start an agent in a pane
herdr pane run <id> "omp"

# Wait for agent readiness (short timeout — never indefinite)
herdr agent wait <TARGET> --until idle --timeout 30000

# Send a prompt (non-blocking: fires and forgets)
herdr agent prompt <TARGET> "<text>"

# Send a prompt and confirm it started working
herdr agent prompt <TARGET> "<text>" --wait --until working --timeout 10000

# Read recent output (NON-BLOCKING — use this, not wait)
herdr pane read <ID> --source recent-unwrapped

# Check agent status
herdr agent get <TARGET>

# List all panes
herdr pane list

# Close a pane you created when done with it
herdr pane close <id>
```

## Key gotchas

- There is NO `herdr wait` top-level command. Use `herdr agent wait <TARGET>` instead.
- The flag is `--until <STATUS>`, NOT `--status`. Valid statuses: `idle`, `working`, `blocked`, `done`, `unknown`.
- Multi-line prompts MUST go through a temp file, never inline in bash:
  ```
  herdr agent prompt <TARGET> "Read /tmp/prompt.txt and follow instructions."
  ```
- The first split is vertical (right), all subsequent splits are horizontal (down). This keeps panes contained instead of creating ever-narrower columns.
- After dispatching, continue other work. Check results non-blockingly.
- Close panes after reading their output. Recycle finished panes for new tasks.
- `herdr agent prompt` types into the composer — it does not inject at the protocol level.
- A prompt sent while the agent is idle starts a new turn. While working, it may queue behind the current turn.

## Fan-out pattern

When 2+ independent slices exist:
1. Split panes for each in one batch (never serialize)
2. Write each slice's instructions to a temp file
3. Dispatch all prompts in parallel
4. Continue other work, check results non-blockingly
5. Close panes when done

## Status field reference

| Field | Meaning |
|-------|---------|
| `agent_status` | `idle`, `working`, `blocked`, `done`, `unknown` |
| `cwd` | Agent's current working directory |
| `pane_id` | Stable identifier (e.g., `w1:pA`) |
| `terminal_title` | Current terminal title (may reflect agent state) |

## Pane naming convention

- Panes you create: `w1:pA`, `w1:pB`, etc. (letters for ad-hoc splits)
- The main session pane is typically `w1:p1`
- Use `herdr pane list` to discover current pane IDs

## Dispatch procedure (standard)

When spinning off a Herdr crewmate for Firstmate work:
1. Write the brief to the task worktree or a temp file
2. Split a pane, start the agent, wait for idle
3. Send the prompt with the brief path
4. **Always arm the watcher:** `bash bin/fm-watch-arm.sh`
   This ensures `state/<id>.status` appends from the brief's status protocol wake you automatically — no polling needed.
5. The crewmate's `done:` / `blocked:` / `needs-decision:` status lines will wake you via the watcher.
