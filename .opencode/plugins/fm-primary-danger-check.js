import { realpathSync } from "node:fs";
import { resolve } from "node:path";
import { spawn } from "node:child_process";

// PreToolUse seatbelt for OpenCode: refuse a destructive, irreversible, or
// privilege-escalating command before the agent's bash tool runs it (see
// bin/fm-danger-pretool-check.sh and docs/danger-guard.md). This mirrors
// fm-primary-cd-check.js, calling the danger-guard owner instead of the
// cd-guard one. tool.execute.before can block by throwing (verified 2026-07-09
// against OpenCode 1.17.15 for the watcher-arm plugin; the same mechanism
// carries this guard). This file is the PRIMARY adapter and resolves the owner
// script from its own repo root. A crewmate task worktree is a clone of some
// other project, so bin/ is not there; bin/fm-spawn.sh writes a separate
// per-task plugin with firstmate's absolute owner path baked in.

function runProcess(command, args) {
  return new Promise((resolvePromise) => {
    const child = spawn(command, args, { stdio: ["ignore", "pipe", "pipe"] });
    let stdout = "";
    let stderr = "";
    child.stdout.on("data", (chunk) => {
      stdout += chunk.toString();
    });
    child.stderr.on("data", (chunk) => {
      stderr += chunk.toString();
    });
    child.on("error", () => resolvePromise({ code: 0, stdout: "", stderr: "" }));
    child.on("close", (code) => resolvePromise({ code: code ?? 0, stdout, stderr }));
  });
}

async function resolveRoot(anchor) {
  if (!anchor) return "";
  const result = await runProcess("git", ["-C", anchor, "rev-parse", "--show-toplevel"]);
  const root = result.stdout.trim();
  if (result.code === 0 && root) return root;
  try {
    return realpathSync(anchor);
  } catch {
    return resolve(anchor);
  }
}

export const FmPrimaryDangerCheck = async ({ directory, worktree }) => {
  const root = worktree ? (() => {
    try {
      return realpathSync(worktree);
    } catch {
      return resolve(worktree);
    }
  })() : await resolveRoot(directory);

  return {
    "tool.execute.before": async (input, output) => {
      if (!root || input?.tool !== "bash") return;
      const command = output?.args?.command;
      if (!command || typeof command !== "string") return;

      const result = await runProcess(`${root}/bin/fm-danger-pretool-check.sh`, ["--command", command]);
      if (result.code !== 2) return;

      const reason = result.stderr.trim() || "denied by the danger-guard PreToolUse seatbelt";
      throw new Error(reason);
    },
  };
};
