// Firstmate primary watcher bridge for omp.
// Arms and monitors the watcher cycle, injects wake follow-ups at agent
// boundaries, and self-heals across omp restarts and extension reloads.
//
// omp does not have a Stop hook equivalent, so this extension replaces both
// fm-primary-pi-watch.ts (watcher lifecycle) and fm-primary-turnend-guard.ts
// (wake injection at agent boundaries) in a single file.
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

let child: ChildProcess | null = null;
let retryTimer: NodeJS.Timeout | null = null;
let retryFailures = 0;
let stopping = false;
let seq = 0;
let restoring = false;
let wakeFollowupActive = false;
let agentSettledCheckInFlight = false;
const armReadiness = new WeakMap<ChildProcess, Promise<boolean>>();
const armClose = new WeakMap<ChildProcess, Promise<void>>();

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

async function sendWake(pi: ExtensionAPI, message: string): Promise<void> {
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
async function checkWakeQueue(pi: ExtensionAPI): Promise<void> {
  if (wakeFollowupActive) return;

  // Watcher child close handler delivers actionable wakes. This guard is a
  // safety net: if the watcher died without delivering (or before the close
  // handler could send the wake), check the queue and inject a reminder.
  if (!child && hasQueuedWakes()) {
    wakeFollowupActive = true;
    try {
      await sendWake(
        pi,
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
  if (!child && !retryTimer && lockOwnership() === "owned") {
    startArm(pi);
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

function scheduleRetry(pi: ExtensionAPI, message: string, predecessorArmPid: string): void {
  if (stopping || child || retryTimer) return;
  const ownership = lockOwnership();
  if (ownership !== "owned") {
    void sendWake(
      pi,
      `watcher: FAILED - omp extension cannot restore continuity because this session no longer owns the lock\n${message}`,
    ).catch(() => {});
    return;
  }
  retryFailures += 1;
  if (retryFailures > retryLimit) {
    void sendWake(
      pi,
      `watcher: FAILED - omp extension could not restore watcher continuity after ${retryLimit} retries\n${message}`,
    ).catch(() => {});
    return;
  }
  const timer = setTimeout(() => {
    if (retryTimer === timer) retryTimer = null;
    startArm(pi, predecessorArmPid);
  }, retryDelay(retryFailures));
  timer.unref();
  retryTimer = timer;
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
  predecessorArmPid: string,
): Promise<string> {
  let failure = "";
  for (let attempt = 0; attempt <= retryLimit; attempt += 1) {
    if (stopping) return "";
    const replacement = startArm(pi, predecessorArmPid);
    const successorChild = child;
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

function startArm(pi: ExtensionAPI, predecessorArmPid = ""): ArmResult {
  if (stopping)
    return { ok: false, message: "watcher: not armed - omp session is shutting down" };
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
  if (child) {
    return {
      ok: true,
      message:
        "watcher: unchanged - omp extension already owns an arm child; re-arm is automatic",
    };
  }
  if (retryTimer) {
    return {
      ok: true,
      message:
        "watcher: unchanged - omp extension already owns a scheduled continuity retry; re-arm is automatic",
    };
  }
  const id = ++seq;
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
  child = armChild;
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
    if (child === armChild) child = null;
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
    if (stopping) return;
    const classification = classifyClose(stdout, stderr, code, signal);
    const predecessor = String(armChild.pid ?? "");
    if (classification.kind === "actionable") {
      retryFailures = 0;
      restoring = true;
      // Prevent agent_settled from double-injecting while we restore.
      wakeFollowupActive = true;
      void (async () => {
        const failure = await restoreAfterActionableClose(pi, predecessor);
        restoring = false;
        if (stopping) return;
        const message = failure
          ? `${classification.message}\n\n${failure}`
          : classification.message;
        await sendWake(pi, message);
      })().catch(() => {});
      return;
    }
    if (restoring) return;
    scheduleRetry(pi, classification.message, predecessor);
  });
  armChild.on("error", (error: Error) => {
    if (settled) return;
    settled = true;
    resolveClosed();
    settleReadiness(false);
    releaseChild();
    if (stopping) return;
    if (restoring) return;
    scheduleRetry(
      pi,
      `watcher: FAILED - omp extension arm child ${id} failed: ${error.message}`,
      String(armChild.pid ?? ""),
    );
  });
  return {
    ok: true,
    message: `watcher: started omp extension arm child ${id}; future ordinary re-arms are automatic`,
  };
}

function stopArm(): void {
  stopping = true;
  clearTimeout(retryTimer);
  retryTimer = null;
  if (child) child.kill("SIGTERM");
  child = null;
}

// ── extension entry point ────────────────────────────────────────────────────

export default function (pi: ExtensionAPI) {
  // Session start: arm the watcher if we own the lock.
  pi.on?.("session_start", () => {
    markLoaded();
    if (lockOwnership() === "owned" && !child && !retryTimer) {
      startArm(pi);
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
      await checkWakeQueue(pi);
    } finally {
      agentSettledCheckInFlight = false;
    }
  };

  // omp fires agent_settled (and possibly agent_end). Listen to both for
  // harness-version compatibility; the inflight guard prevents double execution.
  pi.on?.("agent_settled", onAgentSettled);
  pi.on?.("agent_end", onAgentSettled);

  // Session shutdown: clean up the watcher child.
  pi.on?.("session_shutdown", () => {
    stopArm();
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
      const result = startArm(pi);
      return {
        content: [{ type: "text", text: result.message }],
        details: result,
      };
    },
  });

  // Auto-arm on startup if the session is already owned.
  // session_start may have already fired before this extension was loaded
  // (e.g. during omp restart/reload), so also attempt to arm immediately.
  if (lockOwnership() === "owned" && !child && !retryTimer) {
    startArm(pi);
  }

  markLoaded();
}
