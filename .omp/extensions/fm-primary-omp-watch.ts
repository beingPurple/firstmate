// Firstmate primary watcher bridge for omp.
// Arms and monitors the watcher cycle, injects wake follow-ups at agent
// boundaries, and self-heals across omp restarts and extension reloads.
//
// omp does not have a Stop hook equivalent, so this extension replaces both
// fm-primary-pi-watch.ts (watcher lifecycle) and fm-primary-turnend-guard.ts
// (wake injection at agent boundaries) in a single file.
//
// Session-generation ownership (stated once here):
// omp emits session_shutdown for ordinary same-process replacements (/new,
// /resume, /fork, reload) as well as terminal quit. This extension binds one
// generation per session activation. Only the active live generation may start,
// stop, rearm, or clear the arm child. Replacement session_start (or a fresh
// factory bind) activates a new live generation so monitoring can arm again
// without restarting omp. Terminal quit leaves the final generation stopped so
// late callbacks cannot rearm. Stale callbacks from a prior generation are
// no-ops against the active replacement.
import { spawn, spawnSync, type ChildProcess } from "node:child_process";
import { createHash } from "node:crypto";
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import type { ExtensionAPI } from "@oh-my-pi/pi-coding-agent";

// ── types ────────────────────────────────────────────────────────────────────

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
  id: number;
  stopping: boolean;
  child: ChildProcess | null;
  retryTimer: NodeJS.Timeout | null;
  retryFailures: number;
  restoring: boolean;
  seq: number;
};

// ── path and env resolution ──────────────────────────────────────────────────

const extensionFile = fileURLToPath(import.meta.url);
const extensionDir = dirname(extensionFile);
const root = resolve(extensionDir, "..");
const fmHome = process.env.FM_HOME || process.env.FM_ROOT_OVERRIDE || root;
const fmRoot = process.env.FM_ROOT_OVERRIDE || root;
const stateDir = process.env.FM_STATE_OVERRIDE || `${fmHome}/state`;
const configDir = process.env.FM_CONFIG_OVERRIDE || `${fmHome}/config`;
const armScript = `${fmRoot}/bin/fm-watch-arm.sh`;
const operationalInputScript = `${fmRoot}/bin/fm-operational-input.sh`;
const marker = `${stateDir}/.omp-watch-extension-loaded`;
const extensionVersion = `sha256:${createHash("sha256").update(readFileSync(extensionFile)).digest("hex")}`;
const wakeQueue = `${stateDir}/.wake-queue`;

// ── tunables ─────────────────────────────────────────────────────────────────

function positiveInteger(name: string, fallback: number): number {
  const value = Number(process.env[name]);
  if (!Number.isFinite(value) || value <= 0) return fallback;
  return Math.floor(value);
}

const retryBaseMs = positiveInteger("FM_WATCH_REARM_RETRY_BASE_MS", 250);
const retryMaxMs = positiveInteger("FM_WATCH_REARM_RETRY_MAX_MS", 4000);
const retryLimit = positiveInteger("FM_WATCH_REARM_RETRY_LIMIT", 5);
const armReadyTimeoutMs = positiveInteger("FM_OMP_ARM_READY_TIMEOUT_MS", 12000);
const armRetireTimeoutMs = positiveInteger("FM_WATCH_ARM_RETIRE_TIMEOUT_MS", 1000);

// ── mutable state ────────────────────────────────────────────────────────────

const shuttingDownMessage = "watcher: not armed - omp session is shutting down";

// Per-session-activation arm state. See the session-generation ownership note at
// the top of this file: every arm, retry, and restore callback carries the
// generation that created it, so a callback from a retired generation cannot
// touch the active replacement's arm child.
let nextGenerationId = 0;
let activeGeneration: SessionGeneration | null = null;
// Turn-boundary reentrancy guards. These deliberately stay process-scoped rather
// than per-generation: both are reset at the start of every agent-boundary
// check, so a value left behind by a retired generation self-corrects on the
// next boundary instead of leaking arm authority across generations.
let wakeFollowupActive = false;
let agentSettledCheckInFlight = false;
const armReadiness = new WeakMap<ChildProcess, Promise<boolean>>();
const armClose = new WeakMap<ChildProcess, Promise<void>>();

function createGeneration(): SessionGeneration {
  return {
    id: ++nextGenerationId,
    stopping: false,
    child: null,
    retryTimer: null,
    retryFailures: 0,
    restoring: false,
    seq: 0,
  };
}

function activateGeneration(generation: SessionGeneration): void {
  activeGeneration = generation;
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

// ── lock ownership (same logic as Pi extensions) ─────────────────────────────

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
  let lockPid = "";
  try {
    lockPid = readFileSync(`${stateDir}/.lock`, "utf8").trim();
  } catch {
    return "missing";
  }
  if (!/^[0-9]+$/.test(lockPid) || lockPid === "1") return "other";
  let pid = String(process.pid);
  for (let i = 0; i < 8; i += 1) {
    if (pid === lockPid) return "owned";
    pid = parentPid(pid);
    if (!pid || pid === "1") break;
  }
  return pidAlive(lockPid) ? "other" : "missing";
}

// ── marker ───────────────────────────────────────────────────────────────────

function markLoaded(): void {
  if (lockOwnership() === "other") return;
  mkdirSync(stateDir, { recursive: true });
  writeFileSync(marker, `${extensionVersion}\n${process.pid}\n`);
}

// ── operational input encoding ───────────────────────────────────────────────

function encodeOperationalInput(kind: string, content: string): string {
  const result = spawnSync(operationalInputScript, ["encode", kind], {
    encoding: "utf8",
    input: content,
    maxBuffer: 1024 * 1024,
  });
  if (result.status !== 0) {
    throw new Error(`could not encode Firstmate operational input kind ${kind}`);
  }
  return result.stdout;
}

// ── wake delivery ────────────────────────────────────────────────────────────

async function sendWake(
  pi: ExtensionAPI,
  owner: SessionGeneration,
  message: string,
): Promise<void> {
  if (!generationIsLive(owner)) return;
  const content = encodeOperationalInput(
    "watcher",
    `FIRSTMATE WATCHER WAKE: ${message}\n\nRun bin/fm-wake-drain.sh first and handle the queued wake. Watcher continuity is extension-owned.`,
  );
  await pi.sendUserMessage(content, { deliverAs: "followUp" });
}

// ── wake queue check (turn-end guard equivalent) ─────────────────────────────

function hasQueuedWakes(): boolean {
  try {
    const raw = readFileSync(wakeQueue, "utf8").trim();
    return raw.length > 0;
  } catch {
    return false;
  }
}
async function checkWakeQueue(pi: ExtensionAPI, owner: SessionGeneration): Promise<void> {
  if (wakeFollowupActive) return;
  if (!generationIsLive(owner)) return;

  // Watcher child close handler delivers actionable wakes. This guard is a
  // safety net: if the watcher died without delivering (or before the close
  // handler could send the wake), check the queue and inject a reminder.
  if (!owner.child && hasQueuedWakes()) {
    wakeFollowupActive = true;
    try {
      await sendWake(
        pi,
        owner,
        "watcher: the omp extension detected queued wakes but no live watcher child; re-arm and drain.",
      );
    } catch {
      wakeFollowupActive = false;
    }
    return;
  }

  // If the watcher child died without queuing anything (failure case) and
  // no retry is scheduled, attempt to re-arm at this agent boundary.
  // This is the omp equivalent of the Pi turn-end guard's re-arm nudge.
  if (!owner.child && !owner.retryTimer && lockOwnership() === "owned") {
    startArm(pi, owner);
  }
}

// ── close classification ─────────────────────────────────────────────────────

function actionableLine(output: string): string {
  const lines = output.split(/\r?\n/);
  return lines.find((line) => /^(signal:|stale:|check:|heartbeat($|:))/.test(line)) || "";
}

function classifyClose(
  stdout: string,
  stderr: string,
  code: number | null,
  signal: NodeJS.Signals | null,
): CloseClassification {
  const combined = `${stdout}\n${stderr}`.trim();
  const reason = actionableLine(combined);
  if (reason) return { kind: "actionable", message: reason };
  const healthy = combined
    .split(/\r?\n/)
    .find((line) => /^watcher: healthy\b/.test(line));
  if (healthy) {
    return {
      kind: "failure",
      message: `watcher: FAILED - omp extension arm child found an external healthy watcher instead of owning wake delivery\n${healthy}`,
    };
  }
  const failed = combined
    .split(/\r?\n/)
    .find((line) => /^watcher: FAILED/.test(line));
  if (failed) return { kind: "failure", message: failed };
  if (signal) {
    return {
      kind: "failure",
      message: `watcher: FAILED - omp extension arm child ended from ${signal}${combined ? `\n${combined}` : ""}`,
    };
  }
  if (code && code !== 0) {
    return {
      kind: "failure",
      message: `watcher: FAILED - fm-watch-arm.sh exited ${code}${combined ? `\n${combined}` : ""}`,
    };
  }
  return {
    kind: "failure",
    message: "watcher: FAILED - omp extension arm cycle ended without an actionable reason",
  };
}

// ── retry scheduling ─────────────────────────────────────────────────────────

function retryDelay(attempt: number): number {
  return Math.min(retryMaxMs, retryBaseMs * 2 ** Math.max(0, attempt - 1));
}

function scheduleRetry(
  pi: ExtensionAPI,
  owner: SessionGeneration,
  message: string,
  predecessorArmPid: string,
): void {
  if (!generationIsLive(owner) || owner.child || owner.retryTimer) return;
  const ownership = lockOwnership();
  if (ownership !== "owned") {
    void sendWake(
      pi,
      owner,
      `watcher: FAILED - omp extension cannot restore continuity because this session no longer owns the lock\n${message}`,
    ).catch(() => {});
    return;
  }
  owner.retryFailures += 1;
  if (owner.retryFailures > retryLimit) {
    void sendWake(
      pi,
      owner,
      `watcher: FAILED - omp extension could not restore watcher continuity after ${retryLimit} retries\n${message}`,
    ).catch(() => {});
    return;
  }
  const timer = setTimeout(() => {
    if (owner.retryTimer === timer) owner.retryTimer = null;
    if (!generationIsLive(owner)) return;
    startArm(pi, owner, predecessorArmPid);
  }, retryDelay(owner.retryFailures));
  timer.unref();
  owner.retryTimer = timer;
}

// ── arm lifecycle ────────────────────────────────────────────────────────────

function waitForReadiness(armChild: ChildProcess): Promise<boolean> {
  const readiness = armReadiness.get(armChild);
  if (!readiness) return Promise.resolve(false);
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
  pi: ExtensionAPI,
  owner: SessionGeneration,
  predecessorArmPid: string,
): Promise<string> {
  let failure = "";
  for (let attempt = 0; attempt <= retryLimit; attempt += 1) {
    if (!generationIsLive(owner)) return "";
    const replacement = startArm(pi, owner, predecessorArmPid);
    const successorChild = owner.child;
    if (replacement.ok && successorChild && (await waitForReadiness(successorChild)))
      return "";
    if (replacement.ok) {
      failure =
        "watcher: FAILED - omp extension could not verify a ready successor watcher";
      if (!(await retireArm(successorChild))) {
        return `${failure}\nwatcher: FAILED - omp extension could not restore watcher continuity because the unready successor arm did not exit within ${armRetireTimeoutMs}ms`;
      }
    } else {
      failure =
        /(?:read-only|no live session)/.test(replacement.message)
          ? `watcher: FAILED - omp extension cannot restore continuity because this session no longer owns the lock\n${replacement.message}`
          : `watcher: FAILED - omp extension could not start the successor watcher cycle\n${replacement.message}`;
      if (/(?:read-only|no live session)/.test(replacement.message)) break;
    }
    if (attempt === retryLimit) break;
    await new Promise<void>((resolveRetry) => {
      const timer = setTimeout(resolveRetry, retryDelay(attempt + 1));
      timer.unref();
    });
  }
  return `${failure}\nwatcher: FAILED - omp extension could not restore watcher continuity after ${retryLimit} retries`;
}

function startArm(
  pi: ExtensionAPI,
  owner: SessionGeneration,
  predecessorArmPid = "",
): ArmResult {
  if (!generationIsLive(owner)) return { ok: false, message: shuttingDownMessage };
  const ownership = lockOwnership();
  if (ownership === "other")
    return {
      ok: false,
      message:
        "watcher: read-only - session lock is held by another firstmate session",
    };
  if (ownership === "missing") {
    return {
      ok: false,
      message:
        "watcher: not armed - no live session holds the lock; run bin/fm-session-start.sh to reclaim it",
    };
  }
  markLoaded();
  if (owner.child) {
    return {
      ok: true,
      message:
        "watcher: unchanged - omp extension already owns an arm child; re-arm is automatic",
    };
  }
  if (owner.retryTimer) {
    return {
      ok: true,
      message:
        "watcher: unchanged - omp extension already owns a scheduled continuity retry; re-arm is automatic",
    };
  }
  const id = ++owner.seq;
  const env = {
    ...process.env,
    FM_HOME: fmHome,
    FM_ROOT_OVERRIDE: fmRoot,
    FM_CONFIG_OVERRIDE: configDir,
    FM_WATCH_ARM_SCRIPT: armScript,
    FM_WATCH_PREDECESSOR_ARM_PID: predecessorArmPid,
  };
  const armChild = spawn(
    "bash",
    [
      "-lc",
      'config_dir="${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"; [ -f "$config_dir/x-mode.env" ] && . "$config_dir/x-mode.env"; exec "$FM_WATCH_ARM_SCRIPT" --restart',
    ],
    {
      cwd: fmRoot,
      env,
      stdio: ["ignore", "pipe", "pipe"],
    },
  );
  owner.child = armChild;
  let stdout = "";
  let stderr = "";
  let settled = false;
  let readinessSettled = false;
  let resolveReadiness: (ready: boolean) => void = () => {};
  let resolveClosed: () => void = () => {};
  const readiness = new Promise<boolean>((resolveReady) => {
    resolveReadiness = resolveReady;
  });
  armReadiness.set(armChild, readiness);
  const closed = new Promise<void>((resolveClosedChild) => {
    resolveClosed = resolveClosedChild;
  });
  armClose.set(armChild, closed);
  const settleReadiness = (ready: boolean): void => {
    if (readinessSettled) return;
    readinessSettled = true;
    resolveReadiness(ready);
  };
  const observeEstablishedArm = (): void => {
    if (/^watcher: (?:started|attached)\b/m.test(`${stdout}\n${stderr}`)) {
      settleReadiness(true);
    }
  };
  const releaseChild = (): void => {
    if (owner.child === armChild) owner.child = null;
  };
  armChild.stdout.on("data", (chunk: Buffer) => {
    stdout += chunk.toString();
    observeEstablishedArm();
  });
  armChild.stderr.on("data", (chunk: Buffer) => {
    stderr += chunk.toString();
    observeEstablishedArm();
  });
  armChild.on("close", (code: number | null, signal: NodeJS.Signals | null) => {
    if (settled) return;
    settled = true;
    resolveClosed();
    settleReadiness(false);
    releaseChild();
    if (!generationIsLive(owner)) return;
    const classification = classifyClose(stdout, stderr, code, signal);
    const predecessor = String(armChild.pid ?? "");
    if (classification.kind === "actionable") {
      owner.retryFailures = 0;
      owner.restoring = true;
      // Prevent agent_settled from double-injecting while we restore.
      wakeFollowupActive = true;
      void (async () => {
        const failure = await restoreAfterActionableClose(pi, owner, predecessor);
        if (generationIsLive(owner)) owner.restoring = false;
        if (!generationIsLive(owner)) return;
        const message = failure
          ? `${classification.message}\n\n${failure}`
          : classification.message;
        await sendWake(pi, owner, message);
      })().catch(() => {});
      return;
    }
    if (owner.restoring) return;
    scheduleRetry(pi, owner, classification.message, predecessor);
  });
  armChild.on("error", (error: Error) => {
    if (settled) return;
    settled = true;
    resolveClosed();
    settleReadiness(false);
    releaseChild();
    if (!generationIsLive(owner)) return;
    if (owner.restoring) return;
    scheduleRetry(
      pi,
      owner,
      `watcher: FAILED - omp extension arm child ${id} failed: ${error.message}`,
      String(armChild.pid ?? ""),
    );
  });
  return {
    ok: true,
    message: `watcher: started omp extension arm child ${id}; future ordinary re-arms are automatic`,
  };
}

// ── extension entry point ────────────────────────────────────────────────────

export default function (pi: ExtensionAPI) {
  // One generation per session activation; this factory bind is the first one.
  let generation = createGeneration();
  activateGeneration(generation);

  // Session start: activate this session's generation and arm if we own the
  // lock. A replacement session in the same process reaches a stopped
  // generation, so it gets a fresh live one and can arm again.
  pi.on?.("session_start", () => {
    if (generation.stopping) generation = createGeneration();
    activateGeneration(generation);
    markLoaded();
    if (lockOwnership() === "owned" && !generation.child && !generation.retryTimer) {
      startArm(pi, generation);
    }
  });
  // Agent settled: check for queued wakes the agent should process.
  // This is the omp equivalent of the Pi turn-end guard's agent_settled hook.
  // It fires after each agent response, giving us a reliable boundary to
  // inject drain reminders and re-arm a dead watcher.
  const onAgentSettled = async () => {
    if (agentSettledCheckInFlight) return;
    agentSettledCheckInFlight = true;
    try {
      // Reset the follow-up guard at agent boundaries so a new wake can be
      // injected if the queue has accumulated items since the last check.
      wakeFollowupActive = false;
      await checkWakeQueue(pi, generation);
    } finally {
      agentSettledCheckInFlight = false;
    }
  };

  // omp fires agent_settled (and possibly agent_end). Listen to both for
  // harness-version compatibility; the inflight guard prevents double execution.
  pi.on?.("agent_settled", onAgentSettled);
  pi.on?.("agent_end", onAgentSettled);

  // Session shutdown: retire this generation and its watcher child. Ordinary
  // same-process replacement then arms a fresh generation from session_start,
  // while a terminal quit leaves this final generation stopped so late
  // callbacks cannot rearm.
  pi.on?.("session_shutdown", () => {
    stopGeneration(generation);
  });

  // Register the fm_watch_arm_omp tool for manual arming.
  // Agents call this only when a notification says the cycle is missing,
  // failed, or unhealthy. Ordinary re-arming is automatic.
  // omp tool API uses the simpler pi.tool() form instead of pi.registerTool().
  pi.tool?.({
    name: "fm_watch_arm_omp",
    label: "Arm firstmate watcher",
    description:
      "Start the first required omp watcher cycle, or repair one only after a notification says the cycle is missing, failed, or unhealthy. Do not call after ordinary work or ordinary notifications; the omp extension re-arms automatically. Never run bin/fm-watch-arm.sh through bash.",
    promptSnippet:
      "Start the first required omp watcher cycle or repair a cycle reported missing, failed, or unhealthy; ordinary re-arming is automatic.",
    promptGuidelines: [
      "Call fm_watch_arm_omp only for the first required cycle or after a notification says the cycle is missing, failed, or unhealthy. Do not call it after ordinary work, turn completion, or ordinary signal, stale, check, or heartbeat handling because the omp extension owns re-arming. Never run bin/fm-watch-arm.sh through bash.",
    ],
    execute: async () => {
      const result = startArm(pi, generation);
      return {
        content: [{ type: "text", text: result.message }],
        details: result,
      };
    },
  });

  // Auto-arm on startup if the session is already owned.
  // session_start may have already fired before this extension was loaded
  // (e.g. during omp restart/reload), so also attempt to arm immediately.
  if (lockOwnership() === "owned" && !generation.child && !generation.retryTimer) {
    startArm(pi, generation);
  }

  markLoaded();
}
