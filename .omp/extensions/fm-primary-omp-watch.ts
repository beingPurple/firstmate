// Firstmate primary watcher bridge for omp.
// Port of .pi/extensions/fm-primary-pi-watch.ts — same mechanics, omp tool name.
import { spawn, spawnSync, type ChildProcess } from "node:child_process";
import { createHash } from "node:crypto";
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";
import { Type } from "typebox";
import { encodeFirstmateOperationalInput } from "./lib/fm-operational-input.ts";

type ArmResult = {
  ok: boolean;
  message: string;
};

type LockOwnership = "owned" | "missing" | "other";

type CloseClassification = {
  kind: "actionable" | "failure";
  message: string;
};

const extensionFile = fileURLToPath(import.meta.url);
const extensionDir = dirname(extensionFile);
const root = resolve(extensionDir, "../..");
const fmHome = process.env.FM_HOME || process.env.FM_ROOT_OVERRIDE || root;
const fmRoot = process.env.FM_ROOT_OVERRIDE || root;
const state = process.env.FM_STATE_OVERRIDE || `${fmHome}/state`;
const armScript = `${fmRoot}/bin/fm-watch-arm.sh`;
const marker = `${state}/.omp-watch-extension-loaded`;
const extensionVersion = `sha256:${createHash("sha256").update(readFileSync(extensionFile)).digest("hex")}`;
const retryBaseMs = positiveInteger("FM_WATCH_REARM_RETRY_BASE_MS", 250);
const retryMaxMs = positiveInteger("FM_WATCH_REARM_RETRY_MAX_MS", 4000);
const retryLimit = positiveInteger("FM_WATCH_REARM_RETRY_LIMIT", 5);
const armReadyTimeoutMs = positiveInteger("FM_PI_ARM_READY_TIMEOUT_MS", 12000);
const armRetireTimeoutMs = positiveInteger("FM_WATCH_ARM_RETIRE_TIMEOUT_MS", 1000);
const repairOnlyHint = "call fm_watch_arm_omp again only after a later notification says the cycle is missing, failed, or unhealthy";

let child: ChildProcess | null = null;
let retryTimer: ReturnType<typeof setTimeout> | null = null;
let retryFailures = 0;
let stopping = false;
let seq = 0;
let restoring = false;
const armReadiness = new WeakMap<ChildProcess, Promise<boolean>>();
const armClose = new WeakMap<ChildProcess, Promise<void>>();

function positiveInteger(name: string, fallback: number): number {
  const value = Number(process.env[name]);
  if (!Number.isFinite(value) || value <= 0) return fallback;
  return Math.floor(value);
}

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
    // Check parent ancestry — the arm may be a direct child of an existing omp session
    const ppid = parentPid(pid);
    if (ppid && pidAlive(ppid) && Number(ppid) === process.ppid) return "owned";
    return "other";
  } catch {
    return "missing";
  }
}

function markLoaded(): void {
  try {
    mkdirSync(state, { recursive: true });
    writeFileSync(marker, `${extensionVersion}\n`, "utf8");
  } catch {
    // Best-effort; marker failure never blocks supervision.
  }
}

function actionableLine(output: string): string {
  return output.split("\n").find((l) => l.startsWith("watcher:")) || "";
}

function classifyClose(stdout: string, stderr: string, code: number | null, signal: NodeJS.Signals | null): CloseClassification {
  const line = actionableLine(stdout);
  if (line && line.includes("FAILED")) {
    return { kind: "failure", message: line };
  }
  if (line) {
    return { kind: "actionable", message: line };
  }
  if (signal) {
    return { kind: "failure", message: `watcher arm killed by signal ${signal}` };
  }
  if (code !== null && code !== 0) {
    return { kind: "failure", message: `watcher arm exited ${code}: ${stderr.slice(0, 200)}` };
  }
  if (stderr.trim()) {
    return { kind: "failure", message: `watcher arm stderr: ${stderr.slice(0, 200)}` };
  }
  if (stdout.trim()) {
    return { kind: "actionable", message: stdout.trim().split("\n")[0] };
  }
  return { kind: "failure", message: "watcher arm produced no output" };
}

function ensureLine(content: string): string {
  return content.endsWith("\n") ? content : content + "\n";
}

function startArm(predecessorPid?: string): { child: ChildProcess; readiness: Promise<boolean>; close: Promise<void> } {
  seq += 1;
  const args = predecessorPid ? ["--restart"] : [];
  const armChild = spawn(armScript, args, {
    cwd: fmRoot,
    stdio: ["ignore", "pipe", "pipe"],
    env: { ...process.env, FM_HOME: fmHome, FM_ROOT_OVERRIDE: fmRoot },
  });

  let stdout = "";
  let stderr = "";
  armChild.stdout?.on("data", (d: Buffer) => { stdout += d.toString(); });
  armChild.stderr?.on("data", (d: Buffer) => { stderr += d.toString(); });

  const readiness = new Promise<boolean>((resolveReady) => {
    const onLine = (chunk: string) => {
      const line = actionableLine(chunk);
      if (line && !line.includes("FAILED")) {
        resolveReady(true);
        armChild.stdout?.removeListener("data", onData);
      }
    };
    const onData = (d: Buffer) => { onLine(d.toString()); };
    armChild.stdout?.on("data", onData);
  });

  armReadiness.set(armChild, readiness);

  const close = new Promise<void>((resolveClose) => {
    armChild.on("close", (closeCode, closeSignal) => {
      const result = classifyClose(stdout, stderr, closeCode, closeSignal);
      if (child === armChild && !stopping) {
        if (result.kind === "actionable") {
          void sendWake(result.message);
        } else {
          void scheduleRetry(result.message, armChild.pid ? String(armChild.pid) : undefined);
        }
      }
      resolveClose();
    });
  });

  armClose.set(armChild, close);
  return { child: armChild, readiness, close };
}

async function sendWake(message: string): Promise<void> {
  const content = encodeFirstmateOperationalInput(
    "watcher",
    `FIRSTMATE WATCHER WAKE: ${message}\n\nRun bin/fm-wake-drain.sh first and handle the queued wake. Watcher continuity is extension-owned.`,
  );
  await pi.sendUserMessage(content, { deliverAs: "followUp" });
}

function surfaceFailure(message: string): void {
  void sendWake(message).catch(() => {
    // Delivery errors never block continuity restoration.
  });
}

function retryDelay(attempt: number): number {
  return Math.min(retryMaxMs, retryBaseMs * 2 ** Math.max(0, attempt - 1));
}

function waitForRetry(attempt: number): Promise<void> {
  return new Promise((resolveRetry) => {
    const timer = setTimeout(resolveRetry, retryDelay(attempt));
    timer.unref();
  });
}

async function waitForReadiness(armChild: ChildProcess): Promise<boolean> {
  const readiness = armReadiness.get(armChild);
  if (!readiness) return false;
  return new Promise((resolveReady) => {
    const timer = setTimeout(() => resolveReady(false), armReadyTimeoutMs);
    timer.unref();
    void readiness.then((ready) => {
      clearTimeout(timer);
      resolveReady(ready);
    });
  });
}

async function retireArm(armChild: ChildProcess | null): Promise<boolean> {
  if (!armChild) return true;
  armChild.kill("SIGTERM");
  const closed = armClose.get(armChild);
  if (!closed) return false;
  return new Promise((resolveRetired) => {
    const timer = setTimeout(() => resolveRetired(false), armRetireTimeoutMs);
    timer.unref();
    void closed.then(() => {
      clearTimeout(timer);
      resolveRetired(true);
    });
  });
}

async function restoreAfterActionableClose(predecessorArmPid: string): Promise<string> {
  let failure = "";
  for (let attempt = 0; attempt <= retryLimit; attempt += 1) {
    if (stopping) return "";
    const replacement = startArm(predecessorArmPid);
    const successorChild = replacement.child;
    child = successorChild;
    const ready = await waitForReadiness(successorChild);
    if (ready && child === successorChild) return "";
    failure = `successor arm attempt ${attempt + 1}/${retryLimit + 1}: not ready within ${armReadyTimeoutMs}ms`;
    if (attempt < retryLimit) await waitForRetry(attempt + 1);
  }
  return failure;
}

async function scheduleRetry(message: string, predecessorArmPid?: string): Promise<void> {
  if (stopping) return;
  retryFailures += 1;
  if (retryFailures > retryLimit) {
    surfaceFailure(`watcher arm retry exhausted after ${retryFailures} failures: ${message}`);
    return;
  }
  await waitForRetry(retryFailures);
  if (stopping) return;
  const replacement = startArm(predecessorArmPid);
  child = replacement.child;
  const ready = await waitForReadiness(replacement.child);
  if (!ready && child === replacement.child) {
    await scheduleRetry(`retry ${retryFailures}: arm not ready`, predecessorArmPid);
  }
}

// --- Extension entry point ---

let pi: ExtensionAPI;

export default function (api: ExtensionAPI) {
  pi = api;

  function stopArm(): void {
    stopping = true;
    if (retryTimer) clearTimeout(retryTimer);
    retryTimer = null;
    if (child) child.kill("SIGTERM");
    child = null;
  }

  const cleanupOnProcessExit = () => {
    stopArm();
  };
  process.once("exit", cleanupOnProcessExit);

  api.on("session_shutdown", () => {
    stopArm();
  });

  // Register the fm_watch_arm_omp tool — the model calls this to arm supervision.
  api.registerTool({
    name: "fm_watch_arm_omp",
    description:
      "Arm the firstmate watcher for the omp primary session. " +
      "The watcher monitors fleet state and returns when an actionable wake is found. " +
      "Call this once after session start; continuity is extension-owned after the first arm. " +
      repairOnlyHint,
    parameters: Type.Object({}),
    async handler(_params) {
      const lock = lockOwnership();
      if (lock === "missing") {
        return {
          content: "no-firstmate-lock",
          details: {
            kind: "missing-lock",
            message: "No live firstmate session holds the fleet lock. Run bin/fm-session-start.sh to reclaim it, then call fm_watch_arm_omp again.",
          },
        };
      }
      if (lock === "other") {
        return {
          content: "other-session-owns-lock",
          details: {
            kind: "lock-held",
            message: "Another firstmate session holds the fleet lock. This session is read-only.",
          },
        };
      }

      if (child && !stopping) {
        return {
          content: "watcher: unchanged",
          details: {
            kind: "already-armed",
            message: "A watcher arm is already running. Continuity is extension-owned.",
          },
        };
      }

      if (retryFailures > retryLimit) {
        return {
          content: `watcher: retry-exhausted (${retryFailures} failures)`,
          details: {
            kind: "retry-exhausted",
            message: "Watcher arm retries exhausted. Restart omp with both extensions loaded.",
          },
        };
      }

      stopping = false;
      retryFailures = 0;
      const result = startArm();
      child = result.child;

      const ready = await waitForReadiness(result.child);
      if (!ready) {
        return {
          content: `watcher: FAILED - arm not ready within ${armReadyTimeoutMs}ms`,
          details: {
            kind: "arm-timeout",
            message: `Arm script did not confirm a live watcher within ${armReadyTimeoutMs}ms.`,
          },
        };
      }

      // Block until the arm child closes (watcher found a wake).
      await result.close;

      return {
        content: "watcher cycle completed — wake delivered via followUp message",
        details: {
          kind: "cycle-complete",
          message: "The watcher arm cycle completed. Handle the followUp wake message.",
        },
      };
    },
  });

  markLoaded();
}
