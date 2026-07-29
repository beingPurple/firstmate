# Danger-guard PreToolUse seatbelt

This document is the authoritative maintainer contract for the danger-guard PreToolUse seatbelt.
`bin/fm-danger-command-policy.mjs` is the single decision owner.
`bin/fm-danger-pretool-check.sh` is the stable harness transport and output renderer.
`bin/fm-spawn.sh` owns crewmate installation and cleanup wiring.
The generated worker brief in `bin/fm-brief.sh` is the instruction-layer backstop.
Active omp runtime evidence is recorded in [`docs/verification/runtime-backends.md`](verification/runtime-backends.md).

## Purpose and boundary

The captain's standing rule is that Firstmate and its workers never execute a destructive, irreversible, or privilege-escalating command themselves.
They explain why it is needed, give the captain the exact command, and wait for the captain to run it.
Cleaning up an agent's own temporary files or its own mistake is not an exception.

The guard makes that rule deterministic where a harness exposes a PreToolUse-equivalent hook.
It is deliberately active in crewmate and scout worktrees as well as primary Firstmate checkouts.
This is the inverse of the watcher-arm and cd guards, which are intentionally inert outside a real primary checkout.
The danger risk lives in the worker worktree, so primary-only scope would not enforce the captain's rule.

This is not a general sandbox or a bypass-proof security boundary.
It classifies shell command positions only.
It never evaluates, expands, sources, or runs any submitted command byte.
Its threat model is ordinary agent mistakes, not a deliberately obfuscated attempt to evade a safety rule.
Malformed or unclassifiable syntax is allowed rather than guessed at, because a guard that blocks ordinary work gets worked around.

## Block vs allow

The policy denies these command shapes with stable reason codes:

| Code | Denied command shape |
| --- | --- |
| `recursive-remove` | `rm` with `-r`, `-R`, `-f`, `--recursive`, or `--force`, including clustered flags and an `xargs rm ...` utility. |
| `privilege-escalation` | `sudo`, `pkexec`, or `doas`, including `sudo` as a shell wrapper. |
| `force-push` | `git push` with `-f`, `--force`, `--force-with-lease`, or `--force-if-includes`. |
| `hard-reset` | `git reset --hard`. |
| `clean-force` | `git clean` with force unless it also carries `-n` or `--dry-run`. |
| `world-writable` | `chmod 777` or an octal equivalent such as `0777`. |
| `filesystem-format` | `mkfs` and `mkfs.<filesystem>` commands. |
| `raw-device-write` | `dd` with an `of=` output operand. |
| `remote-pipe-shell` | `curl` or `wget` feeding `sh`, `bash`, or another supported shell through a pipeline. |

The policy recursively checks literal shell `-c` payloads to catch an accidental nested dangerous command.
It checks command positions rather than raw substrings.
`grep -rn "rm -rf" .`, `printf '%s' 'sudo rm -rf /'`, and build commands with unrelated `--force` flags are therefore allowed.
A bare `rm` of one file is also allowed by the guard, but the brief rule remains broader and tells a worker to escalate any destructive command rather than treating an allow as permission.

The guard has no in-band override variable.
An override would turn the safety boundary into a prompt-format convention and defeat the captain-only execution rule.

## Worker instruction layer

Both generated worker contracts, ship and scout, carry numbered rule 8.
The rule names `rm -rf`, recursive and force `rm` variants, `sudo`, force-push, hard reset, forced `git clean`, and their kin.
It explicitly rejects an exception for a worker's own temporary files or mistake.
When a prohibited command is genuinely required, the worker must append `blocked:` with the exact command and why, then stop.
Firstmate relays that request to the captain, who runs the command.

The secondmate charter deliberately does not copy this numbered worker-rule list.
It is a Firstmate operating charter rather than a ship or scout contract, and its own crewmates receive the normal generated briefs.
The charter's governing `AGENTS.md` remains its instruction authority.

## Transport and fail-open behavior

`bin/fm-danger-pretool-check.sh` mirrors the established `fm-cd-pretool-check.sh` transport contract.

- Claude, Codex, and Grok send PreToolUse JSON on stdin.
- Claude and Codex use `.tool_input.command`.
- Grok uses `.toolInput.command`.
- OpenCode, Pi, and omp call `--command <exact command>` after their adapter extracts the Bash input.
- Allow returns exit 0 with empty stdout and stderr.
- Deny returns exit 2 with a Claude-shaped deny object on stderr.
- Deny also returns a Grok-shaped `{"decision":"deny"}` object on stdout unless `--claude` is present.
- `--claude` keeps stdout empty because Claude ignores a denial when stdout is nonempty.
- Empty or malformed stdin, missing `jq` on the stdin path, missing Node, a missing policy owner, and an invalid policy response fail open with exit 0 and no output.

The prefilter is a strict superset optimization only.
It delegates any command that might contain a guarded command name after the shared classifier's quote and escape normalization.
The policy owner still makes every block-or-allow decision on parsed command structure.

## Harness coverage boundary

The brief rule applies to every worker.
The deterministic guard covers only the harnesses whose task-local installation path is verified.

| Harness | Primary Firstmate | Crewmate or scout | Boundary |
| --- | --- | --- | --- |
| Claude | Yes, tracked Bash PreToolUse hook. | Yes, `fm-spawn` writes the task worktree's `.claude/settings.local.json`. | Claude's PreToolUse hook runs before tool execution, including the autonomous launch permission mode. |
| Codex | Yes, tracked Bash PreToolUse hook. | No. | A project worktree needs Codex hook trust, and the crewmate launch does not establish or bypass that trust. |
| OpenCode | Yes, tracked `tool.execute.before` plugin. | Yes, `fm-spawn` writes a task-local plugin with Firstmate's absolute checker path. | The plugin throws only when checker exit code is 2. |
| Pi | Yes, tracked `tool_call` extension. | Yes, `fm-spawn` writes an explicit `-e` extension outside the task worktree. | Pi's project-trust gate would otherwise reject a worktree-local extension. |
| Grok | Yes, tracked Bash PreToolUse hook. | No. | The always-trusted global hook path could reach a worker, but its task-token lifecycle has not been live-validated for PreToolUse and is not installed. |
| omp | Yes, tracked `tool_call` extension. | Yes, `fm-spawn` writes an explicit `-e` extension because a project worktree has no Firstmate `.omp/extensions/` directory. | A real omp crewmate probe is recorded in the verification record. |
| Kimi | No verified PreToolUse-equivalent hook. | No. | Kimi's verified global hook is Stop-only, so the generated brief is the backstop. |

The table intentionally does not imply blanket protection.
Codex, Grok, and Kimi workers rely on the generated brief rule until their stated hook boundary is independently verified and installed.

## Installation and cleanup

For every covered crewmate, `bin/fm-spawn.sh` writes only task-scoped hook material.
Claude receives one ignored `.claude/settings.local.json` carrying both the danger and turn-end hooks.
OpenCode receives ignored `fm-danger-check.js` and turn-end plugins.
Pi receives `state/<id>.pi-ext.ts` through an explicit launch extension path.
omp receives `state/<id>.omp-ext.ts` through an explicit launch extension path.

`bin/fm-teardown.sh` removes the OpenCode task plugin and both Pi and omp state extensions in ordinary and child-home cleanup paths.
The existing arm and cd guard files and behavior remain independent and unchanged.

## Automated validation

`tests/fm-danger-pretool-check.test.sh` owns the guard acceptance matrix.
It covers every required denied shape, near-miss allows, Claude/Codex/Grok stdin and OpenCode/Pi CLI transport, `--claude` stdout suppression, malformed-input fail-open behavior, structural rather than substring classification, primary wiring, crewmate installation, and cleanup.
`tests/fm-brief.test.sh` asserts that both generated ship and scout briefs retain the binding rule.

Run:

```sh
bash -n bin/fm-danger-pretool-check.sh bin/fm-brief.sh bin/fm-spawn.sh bin/fm-teardown.sh
shellcheck bin/fm-danger-pretool-check.sh tests/fm-danger-pretool-check.test.sh
node --check bin/fm-danger-command-policy.mjs
jq -e . .claude/settings.json .codex/hooks.json .grok/hooks/fm-primary-danger-check.json
node --check .opencode/plugins/fm-primary-danger-check.js
tests/fm-danger-pretool-check.test.sh
tests/fm-brief.test.sh
```
