// Firstmate primary turn-end guard for omp.
// Port of .pi/extensions/fm-primary-turnend-guard.ts — same mechanics.
import { spawn, spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import { readFileSync, writeFileSync } from "node:fs";
import { dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";
import { encodeFirstmateOperationalInput } from "./lib/fm-operational-input.ts";

let guardFollowupActive = false;

type LockOwnership = "owned" | "missing" | "other";

const extensionFile = fileURLToPath(import.meta.url);
const extensionDir = dirname(extensionFile);
const root = resolve(extensionDir, "../..");
const fmHome = process.env.FM_HOME || process.env.FM_ROOT_OVERRIDE || root;
const state = process.env.FM_STATE_OVERRIDE || `${fmHome}/state`;
const marker = `${state}/.omp-turnend-extension-loaded`;
const extensionVersion = `sha256:${createHash("sha256").update(readFileSync(extensionFile)).digest("hex")}`;

function parentPid(pid: string): string {
  const result = spawnSync("ps", ["-o", "ppid=", "-p", pid], { encoding: "utf8" });
  if (result.status !== 0) return "";
  return result.stdout.trim();
}

function pidAlive(pid: string): boolean {
  try {
    process.kill(Number(pid), 0);
    return true;
  } catch {
    return false;
  }
}

function lockOwnership(): LockOwnership {
  try {
    const lockFile = `${state}/.watch.lock/pid-identity`;
    const identity = readFileSync(lockFile, "utf8").trim();
    if (!identity) return "missing";
    const parts = identity.split(":");
    const pid = parts[0];
    if (!pidAlive(pid)) return "missing";
    if (Number(pid) === process.ppid) return "owned";
    const ppid = parentPid(pid);
    if (ppid && pidAlive(ppid) && Number(ppid) === process.ppid) return "owned";
    return "other";
  } catch {
    return "missing";
  }
}

function markLoaded(): void {
  try {
    writeFileSync(marker, `${extensionVersion}\n`, "utf8");
  } catch {
    // Best-effort.
  }
}

function runSessionstartNudge(): string {
  const result = spawnSync(`${fmHome}/bin/fm-sessionstart-nudge.sh`, ["omp"], {
    cwd: fmHome,
    encoding: "utf8",
    maxBuffer: 1024 * 1024,
  });
  if (result.status !== 0) return "";
  return result.stdout.trim();
}

function runGuard(): Promise<{ code: number; stderr: string }> {
  return new Promise((resolveGuard) => {
    const guard = spawn(`${fmHome}/bin/fm-turnend-guard.sh`, [], {
      cwd: fmHome,
      stdio: ["ignore", "pipe", "pipe"],
      env: { ...process.env, FM_HOME: fmHome, OMP_TURNEND_GUARD_ACTIVE: "1" },
    });
    let stderr = "";
    guard.stderr?.on("data", (d: Buffer) => { stderr += d.toString(); });
    guard.on("close", (code) => {
      resolveGuard({ code: code ?? 1, stderr });
    });
  });
}

function runChecker(script: string, command: string): Promise<{ code: number; stderr: string }> {
  return new Promise((resolveCheck) => {
    const checker = spawn(`${fmHome}/bin/${script}`, ["--command", command], {
      cwd: fmHome,
      stdio: ["ignore", "pipe", "pipe"],
      env: { ...process.env, FM_HOME: fmHome },
    });
    let stderr = "";
    checker.stderr?.on("data", (d: Buffer) => { stderr += d.toString(); });
    checker.on("close", (code) => {
      resolveCheck({ code: code ?? 1, stderr });
    });
  });
}

function runPretoolCheck(command: string): Promise<{ code: number; stderr: string }> {
  return runChecker("fm-arm-pretool-check.sh", command);
}

function runCdCheck(command: string): Promise<{ code: number; stderr: string }> {
  return runChecker("fm-cd-pretool-check.sh", command);
}

// --- Extension entry point ---

export default function (pi: ExtensionAPI) {
  pi.on?.("session_start", (event) => {
    const reason = String((event as { reason?: unknown }).reason ?? "");
    const nudge = ["startup", "new", "resume"].includes(reason) ? runSessionstartNudge() : "";
    markLoaded();
    if (!nudge) return;
    try {
      pi.sendMessage({
        customType: "firstmate-sessionstart-nudge",
        content: nudge,
        display: false,
        details: { kind: "session-start" },
      });
    } catch {
      // Best-effort.
    }
  });

  pi.on("tool_call", async (event) => {
    if (event.type !== "tool_call" || event.toolName !== "bash") return {};
    const command = String((event.input as { command?: unknown })?.command ?? "");
    if (!command) return {};
    const dangerResult = await runChecker("fm-danger-pretool-check.sh", command);
    if (dangerResult.code === 2) {
      return {
        block: true,
        reason: dangerResult.stderr.trim() || "denied by the danger-guard PreToolUse seatbelt",
      };
    }
    const cdResult = await runCdCheck(command);
    if (cdResult.code === 2) {
      return { block: true, reason: cdResult.stderr.trim() || "denied by the cd-guard PreToolUse seatbelt" };
    }
    const result = await runPretoolCheck(command);
    if (result.code !== 2) return {};
    return { block: true, reason: result.stderr.trim() || "denied by the watcher-arm PreToolUse seatbelt" };
  });

  pi.on("agent_settled", async () => {
    if (guardFollowupActive) {
      guardFollowupActive = false;
      return;
    }

    const result = await runGuard();
    if (result.code !== 2) return;

    guardFollowupActive = true;
    try {
      const content = encodeFirstmateOperationalInput(
        "turn-end-guard",
        "TURN WOULD END BLIND - supervision is off. " +
          "The watcher cycle is missing, failed, or unhealthy. Follow the harness recovery instruction below before ending the turn.\n\n" +
          result.stderr,
      );
      await pi.sendUserMessage(content, { deliverAs: "followUp" });
    } catch {
      guardFollowupActive = false;
    }
  });

  markLoaded();
}
