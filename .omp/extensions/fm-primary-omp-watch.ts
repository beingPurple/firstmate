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

type SessionGeneration = {
  stopping: boolean;
  child: ChildProcess | null;
  retryTimer: NodeJS.Timeout | null;
  retryFailures: number;
  restoring: boolean;
  seq: number;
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

// Session-generation ownership. omp fires session_shutdown for ordinary
// same-process session replacement (/new, /resume, /fork, reload) as well as for
// terminal quit, so process-wide arm state stays latched off after an ordinary
// replacement and the session can never re-arm on its own. One generation is
// bound per session activation instead: only the active, non-stopping generation
// may start, retry, or clear an arm child, so in-flight work owned by a retired
// session becomes a no-op. A replacement session_start activates a fresh live
// generation, while terminal quit leaves the final generation stopped and every
// late callback refused.
let activeGeneration: SessionGeneration | null = null;
const armReadiness = new WeakMap<ChildProcess, Promise<boolean>>();
const armClose = new WeakMap<ChildProcess, Promise<void>>();

function createGeneration(): SessionGeneration {
  return {
    stopping: false,
    child: null,
    retryTimer: null,
    retryFailures: 0,
    restoring: false,
    seq: 0,
  };
}

function generationIsLive(generation: SessionGeneration): boolean {
  return activeGeneration === generation && !generation.stopping;
}

function stopGeneration(generation: SessionGeneration): void {
  generation.stopping = true;
  clearTimeout(generation.retryTimer ?? undefined);
  generation.retryTimer = null;
  if (generation.child) generation.child.kill("SIGTERM");
  generation.child = null;
}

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

function startArm(
  owner: SessionGeneration,
  predecessorPid?: string,
): { child: ChildProcess; readiness: Promise<boolean>; close: Promise<void> } | null {
  if (!generationIsLive(owner)) return null;
  owner.seq += 1;
  const args = predecessorPid ? ["--restart"] : [];
  const armChild = spawn(armScript, args, {
    cwd: fmRoot,
    stdio: ["ignore", "pipe", "pipe"],
    env: { ...process.env, FM_HOME: fmHome, FM_ROOT_OVERRIDE: fmRoot },
  });
  owner.child = armChild;

  let stdout = "";
  let stderr = "";
  let settled = false;
  armChild.stdout?.on("data", (d: Buffer) => { stdout += d.toString(); });
  armChild.stderr?.on("data", (d: Buffer) => { stderr += d.toString(); });

  const releaseChild = (): void => {
    if (owner.child === armChild) owner.child = null;
  };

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
      if (settled) return;
      settled = true;
      const result = classifyClose(stdout, stderr, closeCode, closeSignal);
      const predecessorArmPid = armChild.pid ? String(armChild.pid) : "";
      const ownsClosingArm = owner.child === armChild && generationIsLive(owner);
      releaseChild();
      resolveClose();
      if (!ownsClosingArm) return;
      if (result.kind === "actionable") {
        owner.retryFailures = 0;
        void (async () => {
          const restorationFailure = await restoreAfterActionableClose(owner, predecessorArmPid);
          if (!generationIsLive(owner)) return;
          const message = restorationFailure
            ? `${result.message}\n\n${restorationFailure}`
            : result.message;
          await sendWake(message);
        })().catch(() => {
          // Delivery errors never block continuity restoration.
        });
      } else {
        void scheduleRetry(owner, result.message, predecessorArmPid);
      }
    });
  });

  armChild.on("error", (err) => {
    if (settled) return;
    settled = true;
    releaseChild();
    if (!generationIsLive(owner)) return;
    void scheduleRetry(
      owner,
      `watcher: FAILED - omp extension arm child failed: ${err.message}`,
      armChild.pid ? String(armChild.pid) : undefined,
    );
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

async function restoreAfterActionableClose(
  owner: SessionGeneration,
  predecessorArmPid: string,
): Promise<string> {
  let failure = "";
  owner.restoring = true;
  try {
    for (let attempt = 0; attempt <= retryLimit; attempt += 1) {
      if (!generationIsLive(owner)) return "";
      const replacement = startArm(owner, predecessorArmPid);
      if (!replacement) return "";
      const successorChild = replacement.child;
      const ready = await waitForReadiness(successorChild);
      if (ready && owner.child === successorChild) return "";
      failure = `successor arm attempt ${attempt + 1}/${retryLimit + 1}: not ready within ${armReadyTimeoutMs}ms`;
      if (attempt < retryLimit) await waitForRetry(attempt + 1);
    }
    return failure;
  } finally {
    owner.restoring = false;
  }
}

async function scheduleRetry(
  owner: SessionGeneration,
  message: string,
  predecessorArmPid?: string,
): Promise<void> {
  if (!generationIsLive(owner)) return;
  owner.retryFailures += 1;
  if (owner.retryFailures > retryLimit) {
    owner.child = null;
    surfaceFailure(`watcher arm retry exhausted after ${owner.retryFailures} failures: ${message}`);
    return;
  }
  await waitForRetry(owner.retryFailures);
  if (!generationIsLive(owner)) return;
  const replacement = startArm(owner, predecessorArmPid);
  if (!replacement) return;
  const ready = await waitForReadiness(replacement.child);
  if (!ready && owner.child === replacement.child) {
    await scheduleRetry(owner, `retry ${owner.retryFailures}: arm not ready`, predecessorArmPid);
  }
}

// --- Extension entry point ---

let pi: ExtensionAPI;

export default function (api: ExtensionAPI) {
  pi = api;

  // This factory bind is the first session activation.
  let generation = createGeneration();
  activeGeneration = generation;

  // Automatic arming. The extension owns continuity, so it arms itself whenever
  // this session already holds the watcher lock and has neither a live arm child
  // nor a scheduled retry; the tool is only a repair path.
  function armIfOwned(): void {
    if (!generationIsLive(generation)) return;
    if (generation.child || generation.retryTimer) return;
    if (lockOwnership() !== "owned") return;
    startArm(generation);
  }

  const cleanupOnProcessExit = () => {
    stopGeneration(generation);
  };
  process.once("exit", cleanupOnProcessExit);

  api.on("session_shutdown", () => {
    stopGeneration(generation);
  });

  api.on("session_start", () => {
    // A replacement session in the same process reaches a stopped generation.
    // Give it a fresh live one so monitoring re-arms with no manual tool call,
    // while a terminal quit leaves its final generation stopped forever.
    if (generation.stopping) generation = createGeneration();
    activeGeneration = generation;
    markLoaded();
    if (generation.child && (!generation.child.pid || !pidAlive(String(generation.child.pid)))) {
      generation.child = null;
    }
    armIfOwned();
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
    execute() {
      markLoaded();

      if (!generationIsLive(generation)) {
        return {
          content: [{ type: "text" as const, text: "watcher: not armed - this omp session is shutting down; a replacement session arms itself without a manual call" }],
          details: { ok: false, message: "shutting down" },
        };
      }

      if (generation.child) {
        if (!generation.child.killed && generation.child.pid && pidAlive(String(generation.child.pid))) {
          return {
            content: [{ type: "text" as const, text: `watcher: unchanged - omp extension already owns an arm child; no manual re-arm needed; ${repairOnlyHint}` }],
            details: { ok: true, message: "already armed" },
          };
        }
        generation.child = null;
      }

      if (generation.retryTimer) {
        return {
          content: [{ type: "text" as const, text: `watcher: unchanged - omp extension already owns a scheduled continuity retry; no manual re-arm needed; ${repairOnlyHint}` }],
          details: { ok: true, message: "retry scheduled" },
        };
      }

      generation.retryFailures = 0;
      startArm(generation);

      return {
        content: [{ type: "text" as const, text: "watcher: started - omp extension arm child spawned; watcher cycle is live" }],
        details: { ok: true, message: "started" },
      };
    },
  });

  markLoaded();
  armIfOwned();
}
