#!/usr/bin/env bash
# Tests for the omp primary watcher extension, covering the stale-ownership
# regression cases enumerated in the omp-watcher-continuity investigation report
# plus the actionable-close continuity ordering and its bounded failure paths.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-omp-watch-extension)
EXT="$ROOT/.omp/extensions/fm-primary-omp-watch.ts"
LIB_DIR="$ROOT/.omp/extensions/lib"
# Node 24 warns when these test-only dynamic imports load tracked ESM plugins
# from a clean checkout with no tracked .opencode/package.json. The warning is
# unrelated to plugin output, which the assertions intentionally require empty.
export NODE_NO_WARNINGS=1

install_omp_watch_extension_fixture() {
  local repo=$1
  mkdir -p \
    "$repo/.omp/extensions/lib" \
    "$repo/node_modules/@earendil-works/pi-coding-agent" \
    "$repo/node_modules/typebox"
  cp "$EXT" "$repo/.omp/extensions/fm-primary-omp-watch.ts"
  cp "$LIB_DIR/fm-operational-input.ts" "$repo/.omp/extensions/lib/fm-operational-input.ts"
  mkdir -p "$repo/bin"
  cp "$ROOT/bin/fm-operational-input.sh" "$repo/bin/fm-operational-input.sh"
  chmod +x "$repo/bin/fm-operational-input.sh"
  cat > "$repo/node_modules/@earendil-works/pi-coding-agent/package.json" <<'JSON'
{"name":"@earendil-works/pi-coding-agent","type":"module","exports":"./index.js"}
JSON
  cat > "$repo/node_modules/@earendil-works/pi-coding-agent/index.js" <<'JS'
export function getMarkdownTheme() { return {}; }
export class UserMessageComponent {
  render() { return []; }
  invalidate() {}
}
JS
  cat > "$repo/node_modules/typebox/package.json" <<'JSON'
{"name":"typebox","type":"module","exports":"./index.js"}
JSON
  cat > "$repo/node_modules/typebox/index.js" <<'JS'
export const Type = {
  Object(properties) {
    return { type: "object", properties, additionalProperties: false };
  },
};
JS
}


# --- Test 1: error clears child ---
test_omp_error_clears_child() {
  local repo home plugin out status
  repo="$TMP_ROOT/omp-error-clear-root"
  home="$TMP_ROOT/omp-error-clear-home"
  mkdir -p "$repo/bin" "$home/state" "$home/config"
  install_omp_watch_extension_fixture "$repo"
  plugin="$repo/.omp/extensions/fm-primary-omp-watch.ts"
  out=$(PLUGIN="$plugin" FM_HOME="$home" FM_ROOT_OVERRIDE="$repo" FM_WATCH_REARM_RETRY_BASE_MS=50 FM_WATCH_REARM_RETRY_MAX_MS=50 FM_WATCH_REARM_RETRY_LIMIT=1 node --input-type=module 2>&1 <<'EOF'
import { writeFileSync } from "node:fs";
import { pathToFileURL } from "node:url";

let tool = null;
const pi = {
  on() {},
  registerCommand() {},
  registerTool(candidate) {
    if (candidate.name === "fm_watch_arm_omp") tool = candidate;
  },
  sendUserMessage: async () => {},
};
writeFileSync(`${process.env.FM_HOME}/state/.lock`, `${process.pid}\n`);
// Remove fm-watch-arm.sh so spawn fails with ENOENT
const mod = await import(pathToFileURL(process.env.PLUGIN).href);
mod.default(pi);
await tool.execute({}, undefined, undefined, {});
// Wait for the error handler to fire
await new Promise((resolve) => setTimeout(resolve, 200));
// Call again — child should be cleared
const second = await tool.execute({}, undefined, undefined, {});
if (second.content[0]?.text.includes("already owns an arm child")) {
  throw new Error(`child NOT cleared after error: ${second.content[0]?.text}`);
}
EOF
)
  status=$?
  expect_code 0 "$status" "omp error handler must clear child"
  [ -z "$out" ] || fail "omp error-clear test printed output: $out"
  pass "omp error handler clears child"
}

# --- Test 2: retry-exhaustion clears child ---
test_omp_retry_exhaustion_clears_child() {
  local repo home plugin log out status
  repo="$TMP_ROOT/omp-retry-exhaust-root"
  home="$TMP_ROOT/omp-retry-exhaust-home"
  log="$TMP_ROOT/omp-retry-exhaust.log"
  mkdir -p "$repo/bin" "$home/state" "$home/config"
  install_omp_watch_extension_fixture "$repo"
  plugin="$repo/.omp/extensions/fm-primary-omp-watch.ts"
  cat > "$repo/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
printf 'arm\n' >> "${FM_ARM_LOG:?}"
exit 1
SH
  chmod +x "$repo/bin/fm-watch-arm.sh"
  out=$(PLUGIN="$plugin" FM_HOME="$home" FM_ROOT_OVERRIDE="$repo" FM_ARM_LOG="$log" FM_WATCH_REARM_RETRY_BASE_MS=25 FM_WATCH_REARM_RETRY_MAX_MS=25 FM_WATCH_REARM_RETRY_LIMIT=1 node --input-type=module 2>&1 <<'EOF'
import { writeFileSync } from "node:fs";
import { pathToFileURL } from "node:url";

let tool = null;
const pi = {
  on() {},
  registerCommand() {},
  registerTool(candidate) {
    if (candidate.name === "fm_watch_arm_omp") tool = candidate;
  },
  sendUserMessage: async () => {},
};
writeFileSync(`${process.env.FM_HOME}/state/.lock`, `${process.pid}\n`);
const mod = await import(pathToFileURL(process.env.PLUGIN).href);
mod.default(pi);
await tool.execute({}, undefined, undefined, {});
// Wait for retries to exhaust (> 2 * retryMaxMs plus processing)
await new Promise((resolve) => setTimeout(resolve, 300));
// Call again — child should be null after retry exhaustion
const second = await tool.execute({}, undefined, undefined, {});
if (second.content[0]?.text.includes("already owns an arm child")) {
  throw new Error(`child NOT cleared after retry exhaustion: ${second.content[0]?.text}`);
}
EOF
)
  status=$?
  expect_code 0 "$status" "omp retry-exhaustion must clear child"
  [ -z "$out" ] || fail "omp retry-exhaustion test printed output: $out"
  pass "omp retry-exhaustion clears child"
}

# --- Test 3: liveness probe rejects dead child ---
test_omp_liveness_probe_rejects_dead_child() {
  local repo home plugin pid_file out status
  repo="$TMP_ROOT/omp-liveness-probe-root"
  home="$TMP_ROOT/omp-liveness-probe-home"
  pid_file="$TMP_ROOT/omp-liveness-probe.pid"
  mkdir -p "$repo/bin" "$home/state" "$home/config"
  install_omp_watch_extension_fixture "$repo"
  plugin="$repo/.omp/extensions/fm-primary-omp-watch.ts"
  cat > "$repo/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$$" > "${FM_PID_FILE:?}"
printf 'watcher: started pid=%s (beacon fresh)\n' "$$"
trap 'exit 0' TERM INT
# Keep the inherited stdout pipe out of the sleep child so a kill of this script
# closes the pipe at once, exactly as the real arm wrapper's redirected fork does.
while sleep 0.05 >/dev/null 2>&1; do :; done
SH
  chmod +x "$repo/bin/fm-watch-arm.sh"
  out=$(PLUGIN="$plugin" FM_HOME="$home" FM_ROOT_OVERRIDE="$repo" FM_PID_FILE="$pid_file" FM_WATCH_REARM_RETRY_LIMIT=1 node --input-type=module 2>&1 <<'EOF'
import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { pathToFileURL } from "node:url";

let tool = null;
const handlers = new Map();
const pi = {
  on(event, handler) {
    handlers.set(event, handler);
  },
  registerCommand() {},
  registerTool(candidate) {
    if (candidate.name === "fm_watch_arm_omp") tool = candidate;
  },
  sendUserMessage: async () => {},
};
const waitForReplacement = async (predecessorPid) => {
  for (let i = 0; i < 500; i += 1) {
    if (existsSync(process.env.FM_PID_FILE)) {
      const successorPid = parseInt(readFileSync(process.env.FM_PID_FILE, "utf8").trim());
      if (successorPid > 0 && successorPid !== predecessorPid) return successorPid;
    }
    await new Promise((resolve) => setTimeout(resolve, 10));
  }
  throw new Error("dead child did not receive an automatic successor");
};

writeFileSync(`${process.env.FM_HOME}/state/.lock`, `${process.pid}\n`);
const mod = await import(pathToFileURL(process.env.PLUGIN).href);
mod.default(pi);
const first = await tool.execute({}, undefined, undefined, {});
if (!first.content[0]?.text.includes("started")) {
  throw new Error(`initial arm did not start: ${first.content[0]?.text}`);
}
const childPid = await waitForReplacement(0);
process.kill(childPid, "SIGKILL");
await waitForReplacement(childPid);
const redundant = await tool.execute({}, undefined, undefined, {});
if (!redundant.content[0]?.text.includes("already owns an arm child")) {
  throw new Error(`automatic re-arm lost ownership: ${redundant.content[0]?.text}`);
}
await handlers.get("session_shutdown")();
EOF
)
  status=$?
  expect_code 0 "$status" "omp liveness probe must reject a dead child"
  [ -z "$out" ] || fail "omp liveness-probe test printed output: $out"
  pass "omp liveness probe rejects dead child and re-arms"
}


# --- Test 4: legitimate live-child no-op still works ---
test_omp_live_child_noop_works() {
  local repo home plugin log stop out status
  repo="$TMP_ROOT/omp-live-noop-root"
  home="$TMP_ROOT/omp-live-noop-home"
  log="$TMP_ROOT/omp-live-noop.log"
  stop="$TMP_ROOT/omp-live-noop.stop"
  mkdir -p "$repo/bin" "$home/state" "$home/config"
  install_omp_watch_extension_fixture "$repo"
  plugin="$repo/.omp/extensions/fm-primary-omp-watch.ts"
  cat > "$repo/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
printf 'watcher: started pid=%s (beacon fresh)\n' "$$"
printf 'arm\n' >> "${FM_ARM_LOG:?}"
trap 'exit 0' TERM INT
while [ ! -e "$FM_STOP_FILE" ]; do sleep 0.02; done
SH
  chmod +x "$repo/bin/fm-watch-arm.sh"
  out=$(PLUGIN="$plugin" FM_HOME="$home" FM_ROOT_OVERRIDE="$repo" FM_ARM_LOG="$log" FM_STOP_FILE="$stop" FM_WATCH_REARM_RETRY_LIMIT=1 node --input-type=module 2>&1 <<'EOF'
import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { pathToFileURL } from "node:url";

let tool = null;
const handlers = new Map();
const pi = {
  on(event, handler) {
    handlers.set(event, handler);
  },
  registerCommand() {},
  registerTool(candidate) {
    if (candidate.name === "fm_watch_arm_omp") tool = candidate;
  },
  sendUserMessage: async () => {},
};
writeFileSync(`${process.env.FM_HOME}/state/.lock`, `${process.pid}\n`);
const mod = await import(pathToFileURL(process.env.PLUGIN).href);
mod.default(pi);
// First arm to get a live child
const initial = await tool.execute({}, undefined, undefined, {});
if (!initial.content[0]?.text.includes("started")) {
  throw new Error(`initial arm did not start: ${initial.content[0]?.text}`);
}
// Second call while child is genuinely alive must return unchanged
const redundant = await tool.execute({}, undefined, undefined, {});
if (!redundant.content[0]?.text.includes("already owns an arm child")) {
  throw new Error(`live-child call did not return unchanged: ${redundant.content[0]?.text}`);
}
if (!redundant.content[0]?.text.includes("only after a later notification")) {
  throw new Error(`unchanged call omitted repair-only hint`);
}
// Verify only one arm was spawned
for (let i = 0; i < 100 && !existsSync(process.env.FM_ARM_LOG); i += 1) {
  await new Promise((resolve) => setTimeout(resolve, 10));
}
await new Promise((resolve) => setTimeout(resolve, 100));
const rows = readFileSync(process.env.FM_ARM_LOG, "utf8").trim().split("\n");
if (rows.length !== 1) throw new Error(`redundant call spawned ${rows.length} arm children`);
// Clean up through the extension lifecycle so a retiring child cannot re-arm.
await handlers.get("session_shutdown")();
EOF
)
  status=$?
  expect_code 0 "$status" "omp live-child no-op must return unchanged"
  [ -z "$out" ] || fail "omp live-noop test printed output: $out"
  pass "omp legitimate live-child no-op returns unchanged"
}

# --- Test 5: replacement session in the same process re-arms on its own ---
#
# omp fires session_shutdown for ordinary same-process session replacement
# (/new, /resume, /fork, reload), not only for terminal quit. The extension must
# bind arm state per session activation so the replacement arms itself, must not
# re-arm while the retired activation is the current one, and must arm on load
# when it already owns the watcher lock.
test_omp_replacement_session_rearms() {
  local repo home plugin log stop out status
  repo="$TMP_ROOT/omp-replacement-root"
  home="$TMP_ROOT/omp-replacement-home"
  log="$TMP_ROOT/omp-replacement.log"
  stop="$TMP_ROOT/omp-replacement.stop"
  mkdir -p "$repo/bin" "$home/state" "$home/config"
  install_omp_watch_extension_fixture "$repo"
  plugin="$repo/.omp/extensions/fm-primary-omp-watch.ts"
  cat > "$repo/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
printf 'watcher: started pid=%s (beacon fresh)\n' "$$"
printf 'arm\n' >> "${FM_ARM_LOG:?}"
trap 'exit 0' TERM INT
while [ ! -e "$FM_STOP_FILE" ]; do sleep 0.02; done
SH
  chmod +x "$repo/bin/fm-watch-arm.sh"
  out=$(PLUGIN="$plugin" FM_HOME="$home" FM_ROOT_OVERRIDE="$repo" FM_ARM_LOG="$log" FM_STOP_FILE="$stop" FM_WATCH_REARM_RETRY_LIMIT=1 node --input-type=module 2>&1 <<'EOF'
import { existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { pathToFileURL } from "node:url";

let tool = null;
let wakes = 0;
const handlers = new Map();
const pi = {
  on(event, handler) {
    handlers.set(event, handler);
  },
  registerCommand() {},
  registerTool(candidate) {
    if (candidate.name === "fm_watch_arm_omp") tool = candidate;
  },
  sendUserMessage: async () => {
    wakes += 1;
  },
};

const armCount = () => {
  if (!existsSync(process.env.FM_ARM_LOG)) return 0;
  const body = readFileSync(process.env.FM_ARM_LOG, "utf8").trim();
  return body ? body.split("\n").length : 0;
};
const waitForArms = async (want) => {
  for (let i = 0; i < 300 && armCount() < want; i += 1) {
    await new Promise((resolve) => setTimeout(resolve, 10));
  }
  return armCount();
};

// Own the watcher lock: lockOwnership() treats the recorded pid as owned when it
// is this process's parent, which is the bash test process that spawned node.
mkdirSync(`${process.env.FM_HOME}/state/.watch.lock`, { recursive: true });
writeFileSync(
  `${process.env.FM_HOME}/state/.watch.lock/pid-identity`,
  `${process.ppid}:omp-replacement-test\n`,
);

const mod = await import(pathToFileURL(process.env.PLUGIN).href);
mod.default(pi);

// 1. Auto-arm on load, because this session already owns the lock.
if ((await waitForArms(1)) !== 1) {
  throw new Error(`extension did not auto-arm on load: ${armCount()} arm children`);
}

const sessionStart = handlers.get("session_start");
const sessionShutdown = handlers.get("session_shutdown");
if (!sessionStart) throw new Error("no session_start handler registered");
if (!sessionShutdown) throw new Error("no session_shutdown handler registered");

// 2. session_start with a live arm child must not spawn a second one.
await sessionStart();
await new Promise((resolve) => setTimeout(resolve, 100));
if (armCount() !== 1) {
  throw new Error(`session_start spawned a redundant arm child: ${armCount()} arm children`);
}

// 3. Retire the activation. Until a replacement session starts, nothing may
//    re-arm — this is the terminal-quit case, and the manual tool is refused too.
await sessionShutdown();
await new Promise((resolve) => setTimeout(resolve, 200));
if (armCount() !== 1) {
  throw new Error(`arm re-spawned after session_shutdown: ${armCount()} arm children`);
}
const whileStopped = await tool.execute({}, undefined, undefined, {});
if (!whileStopped.content[0]?.text.includes("not armed")) {
  throw new Error(`retired activation still armed on request: ${whileStopped.content[0]?.text}`);
}
if (armCount() !== 1) {
  throw new Error(`refused arm request still spawned a child: ${armCount()} arm children`);
}
// The retired activation's arm child closed when it was retired. That late
// callback belongs to a session that is gone, so it must deliver no wake.
if (wakes !== 0) {
  throw new Error(`retired activation delivered ${wakes} wake(s) after session_shutdown`);
}

// 4. A replacement session in the same process must re-arm with no tool call.
await sessionStart();
if ((await waitForArms(2)) !== 2) {
  throw new Error(`replacement session did not re-arm: ${armCount()} arm children`);
}

// 5. The replacement owns that child, so a manual call is a no-op again.
const afterReplacement = await tool.execute({}, undefined, undefined, {});
if (!afterReplacement.content[0]?.text.includes("already owns an arm child")) {
  throw new Error(`replacement session lost ownership of its arm child: ${afterReplacement.content[0]?.text}`);
}

// Clean up through the extension lifecycle so the replacement cannot re-arm.
await sessionShutdown();
EOF
)
  status=$?
  expect_code 0 "$status" "omp replacement session must re-arm without a manual tool call"
  [ -z "$out" ] || fail "omp replacement-session test printed output: $out"
  pass "omp replacement session re-arms itself and a retired activation stays refused"
}

# --- Test 6: actionable closes restore before every follow-up ---
test_omp_actionable_closes_restore_successors() {
  local repo home plugin arm_log probe out status
  repo="$TMP_ROOT/omp-actionable-continuity-root"
  home="$TMP_ROOT/omp-actionable-continuity-home"
  arm_log="$TMP_ROOT/omp-actionable-continuity-arms.log"
  probe="$TMP_ROOT/omp-actionable-continuity.status"
  mkdir -p "$repo/bin" "$home/state" "$home/config"
  install_omp_watch_extension_fixture "$repo"
  plugin="$repo/.omp/extensions/fm-primary-omp-watch.ts"
  printf 'working: probe started\n' > "$probe"
  cat > "$repo/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
set -eu

arm_id=1
if [ -f "${FM_ARM_LOG:?}" ]; then
  arm_id=$(( $(wc -l < "$FM_ARM_LOG") + 1 ))
fi
printf '%s\n' "$arm_id" >> "$FM_ARM_LOG"
printf 'arm=%s\n' "$arm_id" > "${FM_HOME:?}/state/.last-watcher-beat"
printf 'watcher: started arm=%s (beacon fresh)\n' "$arm_id"
initial_lines=$(wc -l < "${FM_PROBE_STATUS:?}")

while [ ! -e "${FM_STOP_FILE:?}" ]; do
  current_lines=$(wc -l < "$FM_PROBE_STATUS")
  if [ "$current_lines" -gt "$initial_lines" ]; then
    last_line=""
    while IFS= read -r line; do last_line=$line; done < "$FM_PROBE_STATUS"
    if [[ "$last_line" == done:* ]]; then
      printf 'signal: terminal wake arm=%s\n' "$arm_id"
      exit 0
    fi
    initial_lines=$current_lines
  fi
  sleep 0.01
done
SH
  chmod +x "$repo/bin/fm-watch-arm.sh"
  out=$(PLUGIN="$plugin" FM_HOME="$home" FM_ROOT_OVERRIDE="$repo" FM_ARM_LOG="$arm_log" FM_PROBE_STATUS="$probe" FM_STOP_FILE="$TMP_ROOT/omp-actionable-continuity.stop" FM_PI_ARM_READY_TIMEOUT_MS=500 FM_WATCH_REARM_RETRY_LIMIT=1 node --input-type=module 2>&1 <<'EOF'
import { appendFileSync, existsSync, readFileSync, writeFileSync } from "node:fs";
import { pathToFileURL } from "node:url";

let tool = null;
const handlers = new Map();
const deliveries = [];
const armCount = () => {
  if (!existsSync(process.env.FM_ARM_LOG)) return 0;
  const body = readFileSync(process.env.FM_ARM_LOG, "utf8").trim();
  return body ? body.split("\n").length : 0;
};
const waitFor = async (description, predicate) => {
  for (let i = 0; i < 500; i += 1) {
    if (predicate()) return;
    await new Promise((resolve) => setTimeout(resolve, 10));
  }
  throw new Error(`timed out waiting for ${description}`);
};
const pi = {
  on(event, handler) {
    handlers.set(event, handler);
  },
  registerCommand() {},
  registerTool(candidate) {
    if (candidate.name === "fm_watch_arm_omp") tool = candidate;
  },
  sendUserMessage: async (content, options) => {
    deliveries.push({
      content,
      options,
      beacon: readFileSync(`${process.env.FM_HOME}/state/.last-watcher-beat`, "utf8").trim(),
      arms: armCount(),
    });
  },
};

writeFileSync(`${process.env.FM_HOME}/state/.lock`, `${process.pid}\n`);
const mod = await import(pathToFileURL(process.env.PLUGIN).href);
mod.default(pi);
await tool.execute({}, undefined, undefined, {});
await waitFor("initial arm", () => armCount() === 1);

appendFileSync(process.env.FM_PROBE_STATUS, "done: first terminal signal\n");
await waitFor("first follow-up", () => deliveries.length === 1);
const first = deliveries[0];
if (first.beacon !== "arm=2" || first.arms !== 2) {
  throw new Error(`first follow-up arrived before successor beacon: beacon=${first.beacon} arms=${first.arms}`);
}
if (first.options?.deliverAs !== "followUp" || !first.content.includes("signal: terminal wake arm=1")) {
  throw new Error("first actionable close was not delivered as the original follow-up");
}
if (first.content.includes("watcher: started")) {
  throw new Error("first follow-up carried the start banner instead of the wake reason");
}

appendFileSync(process.env.FM_PROBE_STATUS, "done: second terminal signal\n");
await waitFor("second follow-up", () => deliveries.length === 2);
const second = deliveries[1];
if (second.beacon !== "arm=3" || second.arms !== 3) {
  throw new Error(`second terminal signal was not detected by one successor: beacon=${second.beacon} arms=${second.arms}`);
}
if (second.options?.deliverAs !== "followUp" || !second.content.includes("signal: terminal wake arm=2")) {
  throw new Error("second actionable close was not delivered as the original follow-up");
}

await handlers.get("session_shutdown")();
EOF
)
  status=$?
  expect_code 0 "$status" "omp actionable closes must restore one successor before every follow-up"
  [ -z "$out" ] || fail "omp actionable-continuity test printed output: $out"
  pass "omp actionable closes restore verified successors before sequential follow-ups"
}

# --- Test 7: a started-then-FAILED cycle is a failure, not an actionable wake ---
#
# bin/fm-watch-arm.sh prints its `watcher: started` banner as soon as the cycle is
# established, so classifying on that banner would make every degraded cycle look
# actionable and drive an unbounded restore-and-wake loop. Only the wake reason
# lines are actionable; a started cycle that then reports FAILED must enter the
# bounded retry instead.
test_omp_started_then_failed_close_retries() {
  local repo home plugin arm_log out status
  repo="$TMP_ROOT/omp-started-failed-root"
  home="$TMP_ROOT/omp-started-failed-home"
  arm_log="$TMP_ROOT/omp-started-failed-arms.log"
  mkdir -p "$repo/bin" "$home/state" "$home/config"
  install_omp_watch_extension_fixture "$repo"
  plugin="$repo/.omp/extensions/fm-primary-omp-watch.ts"
  cat > "$repo/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
printf 'arm\n' >> "${FM_ARM_LOG:?}"
printf 'watcher: started pid=%s (beacon fresh)\n' "$$"
printf 'watcher: FAILED - watcher cycle exited 1 without an actionable reason\n'
exit 1
SH
  chmod +x "$repo/bin/fm-watch-arm.sh"
  out=$(PLUGIN="$plugin" FM_HOME="$home" FM_ROOT_OVERRIDE="$repo" FM_ARM_LOG="$arm_log" FM_WATCH_REARM_RETRY_BASE_MS=25 FM_WATCH_REARM_RETRY_MAX_MS=25 FM_WATCH_REARM_RETRY_LIMIT=2 node --input-type=module 2>&1 <<'EOF'
import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { pathToFileURL } from "node:url";

let tool = null;
const deliveries = [];
const pi = {
  on() {},
  registerCommand() {},
  registerTool(candidate) {
    if (candidate.name === "fm_watch_arm_omp") tool = candidate;
  },
  sendUserMessage: async (content) => {
    deliveries.push(content);
  },
};
const armCount = () => {
  if (!existsSync(process.env.FM_ARM_LOG)) return 0;
  const body = readFileSync(process.env.FM_ARM_LOG, "utf8").trim();
  return body ? body.split("\n").length : 0;
};
const waitFor = async (description, predicate) => {
  for (let i = 0; i < 500; i += 1) {
    if (predicate()) return;
    await new Promise((resolve) => setTimeout(resolve, 10));
  }
  throw new Error(`timed out waiting for ${description}`);
};

writeFileSync(`${process.env.FM_HOME}/state/.lock`, `${process.pid}\n`);
const mod = await import(pathToFileURL(process.env.PLUGIN).href);
mod.default(pi);
await tool.execute({}, undefined, undefined, {});

// One initial arm plus exactly two bounded retries, then a single typed failure.
await waitFor("retry exhaustion", () => deliveries.length > 0);
await new Promise((resolve) => setTimeout(resolve, 200));
if (armCount() !== 3) {
  throw new Error(`started-then-FAILED closes spawned ${armCount()} arm children instead of 3`);
}
if (deliveries.length !== 1) {
  throw new Error(`started-then-FAILED closes delivered ${deliveries.length} wakes instead of 1`);
}
if (!deliveries[0].includes("retry exhausted")) {
  throw new Error(`degraded cycle was not surfaced as a retry exhaustion: ${deliveries[0]}`);
}
const afterExhaustion = await tool.execute({}, undefined, undefined, {});
if (afterExhaustion.content[0]?.text.includes("already owns an arm child")) {
  throw new Error(`retry exhaustion left stale ownership: ${afterExhaustion.content[0]?.text}`);
}
EOF
)
  status=$?
  expect_code 0 "$status" "omp started-then-FAILED closes must retry within bounds instead of waking"
  [ -z "$out" ] || fail "omp started-then-FAILED test printed output: $out"
  pass "omp started-then-FAILED close retries within bounds without a wake loop"
}

# --- Test 8: session_start recovers after retry exhaustion cleared arm state ---
#
# Retry exhaustion releases the arm child and leaves no scheduled retry, so the
# next session activation must arm again on its own rather than inheriting stale
# ownership from the exhausted generation.
test_omp_session_restart_resets_state() {
  local repo home plugin arm_log stop out status
  repo="$TMP_ROOT/omp-session-restart-root"
  home="$TMP_ROOT/omp-session-restart-home"
  arm_log="$TMP_ROOT/omp-session-restart-arms.log"
  stop="$TMP_ROOT/omp-session-restart.stop"
  mkdir -p "$repo/bin" "$home/state" "$home/config"
  install_omp_watch_extension_fixture "$repo"
  plugin="$repo/.omp/extensions/fm-primary-omp-watch.ts"
  cat > "$repo/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
printf 'arm\n' >> "${FM_ARM_LOG:?}"
printf 'watcher: started pid=%s (beacon fresh)\n' "$$"
trap 'exit 0' TERM INT
# A clean exit with no wake reason is an unexplained cycle end, which is a failure.
while [ ! -e "${FM_STOP_FILE:?}" ]; do sleep 0.02; done
exit 0
SH
  chmod +x "$repo/bin/fm-watch-arm.sh"
  out=$(PLUGIN="$plugin" FM_HOME="$home" FM_ROOT_OVERRIDE="$repo" FM_ARM_LOG="$arm_log" FM_STOP_FILE="$stop" FM_WATCH_REARM_RETRY_BASE_MS=25 FM_WATCH_REARM_RETRY_MAX_MS=25 FM_WATCH_REARM_RETRY_LIMIT=1 node --input-type=module 2>&1 <<'EOF'
import { existsSync, mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { pathToFileURL } from "node:url";

let tool = null;
const handlers = new Map();
const deliveries = [];
const pi = {
  on(event, handler) {
    handlers.set(event, handler);
  },
  registerCommand() {},
  registerTool(candidate) {
    if (candidate.name === "fm_watch_arm_omp") tool = candidate;
  },
  sendUserMessage: async (content) => {
    deliveries.push(content);
  },
};
const armCount = () => {
  if (!existsSync(process.env.FM_ARM_LOG)) return 0;
  const body = readFileSync(process.env.FM_ARM_LOG, "utf8").trim();
  return body ? body.split("\n").length : 0;
};
const waitFor = async (description, predicate) => {
  for (let i = 0; i < 500; i += 1) {
    if (predicate()) return;
    await new Promise((resolve) => setTimeout(resolve, 10));
  }
  throw new Error(`timed out waiting for ${description}`);
};

// Own the watcher lock so the load and session_start auto-arm gates fire.
mkdirSync(`${process.env.FM_HOME}/state/.watch.lock`, { recursive: true });
writeFileSync(
  `${process.env.FM_HOME}/state/.watch.lock/pid-identity`,
  `${process.ppid}:omp-session-restart-test\n`,
);

const mod = await import(pathToFileURL(process.env.PLUGIN).href);
mod.default(pi);
await waitFor("initial arm", () => armCount() === 1);

// End the cycle with no wake reason: the retry runs into the same stop file and
// the bounded chain exhausts, which must release the arm child.
writeFileSync(process.env.FM_STOP_FILE, "stop\n");
await waitFor("retry exhaustion", () => deliveries.length > 0);
if (armCount() !== 2) {
  throw new Error(`bounded retry spawned ${armCount()} arm children instead of 2`);
}

// A replacement session activation must re-arm with no manual tool call.
rmSync(process.env.FM_STOP_FILE);
const sessionStart = handlers.get("session_start");
if (!sessionStart) throw new Error("no session_start handler registered");
await sessionStart();
await waitFor("session_start re-arm", () => armCount() === 3);

const afterRestart = await tool.execute({}, undefined, undefined, {});
if (!afterRestart.content[0]?.text.includes("already owns an arm child")) {
  throw new Error(`session_start re-arm lost ownership: ${afterRestart.content[0]?.text}`);
}

// The re-armed generation starts a new chain, so it must get the whole retry
// budget again instead of inheriting the exhausted one: one more unexplained
// close has to buy one more bounded retry before it exhausts.
writeFileSync(process.env.FM_STOP_FILE, "stop\n");
await waitFor("re-armed chain exhaustion", () => deliveries.length > 1);
await new Promise((resolve) => setTimeout(resolve, 100));
if (armCount() !== 4) {
  throw new Error(`re-armed chain spawned ${armCount()} arm children instead of 4`);
}
if (!deliveries[1].includes("retry exhausted after 2 failures")) {
  throw new Error(`re-armed chain did not restart its retry budget: ${deliveries[1]}`);
}
await handlers.get("session_shutdown")();
EOF
)
  status=$?
  expect_code 0 "$status" "omp session_start must re-arm after exhausted retries cleared arm state"
  [ -z "$out" ] || fail "omp session-restart test printed output: $out"
  pass "omp session_start re-arms after retry exhaustion released the arm child"
}

# --- Test 9: an unready retry produces one exhaustion failure ---
test_omp_unready_retry_exhausts_once() {
  local repo home plugin arm_log out status
  repo="$TMP_ROOT/omp-unready-retry-root"
  home="$TMP_ROOT/omp-unready-retry-home"
  arm_log="$TMP_ROOT/omp-unready-retry-arms.log"
  mkdir -p "$repo/bin" "$home/state" "$home/config"
  install_omp_watch_extension_fixture "$repo"
  plugin="$repo/.omp/extensions/fm-primary-omp-watch.ts"
  cat > "$repo/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
set -eu

arm_id=1
if [ -f "${FM_ARM_LOG:?}" ]; then
  arm_id=$(( $(wc -l < "$FM_ARM_LOG") + 1 ))
fi
printf '%s\n' "$arm_id" >> "$FM_ARM_LOG"
if [ "$arm_id" -eq 1 ]; then
  printf 'watcher: started pid=%s (beacon fresh)\n' "$$"
  printf 'watcher: FAILED - watcher cycle exited 1 without an actionable reason\n'
  exit 1
fi
trap 'exit 0' TERM INT
while sleep 1; do :; done
SH
  chmod +x "$repo/bin/fm-watch-arm.sh"
  out=$(PLUGIN="$plugin" FM_HOME="$home" FM_ROOT_OVERRIDE="$repo" FM_ARM_LOG="$arm_log" FM_WATCH_REARM_RETRY_BASE_MS=25 FM_WATCH_REARM_RETRY_MAX_MS=25 FM_PI_ARM_READY_TIMEOUT_MS=25 FM_WATCH_REARM_RETRY_LIMIT=1 node --input-type=module 2>&1 <<'EOF'
import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { pathToFileURL } from "node:url";

let tool = null;
const deliveries = [];
const pi = {
  on() {},
  registerCommand() {},
  registerTool(candidate) {
    if (candidate.name === "fm_watch_arm_omp") tool = candidate;
  },
  sendUserMessage: async (content) => {
    deliveries.push(content);
  },
};
const armCount = () => {
  if (!existsSync(process.env.FM_ARM_LOG)) return 0;
  const body = readFileSync(process.env.FM_ARM_LOG, "utf8").trim();
  return body ? body.split("\n").length : 0;
};
const waitFor = async (description, predicate) => {
  for (let i = 0; i < 500; i += 1) {
    if (predicate()) return;
    await new Promise((resolve) => setTimeout(resolve, 10));
  }
  throw new Error(`timed out waiting for ${description}`);
};

writeFileSync(`${process.env.FM_HOME}/state/.lock`, `${process.pid}\n`);
const mod = await import(pathToFileURL(process.env.PLUGIN).href);
mod.default(pi);
await tool.execute({}, undefined, undefined, {});
await waitFor("retry exhaustion", () => deliveries.length > 0);
await new Promise((resolve) => setTimeout(resolve, 100));
if (armCount() !== 2) {
  throw new Error(`unready retry spawned ${armCount()} arm children instead of 2`);
}
if (deliveries.length !== 1) {
  throw new Error(`unready retry delivered ${deliveries.length} exhaustion failures instead of 1`);
}
if (!deliveries[0].includes("retry exhausted")) {
  throw new Error(`unready retry did not surface exhaustion: ${deliveries[0]}`);
}
EOF
)
  status=$?
  expect_code 0 "$status" "omp unready retry must surface one exhaustion failure"
  [ -z "$out" ] || fail "omp unready-retry test printed output: $out"
  pass "omp unready retry surfaces one exhaustion failure"
}

# --- Test 10: restoration backoff owns manual re-arm window ---
test_omp_restoration_backoff_owns_manual_rearm_window() {
  local repo home plugin arm_log action retiring stop out status
  repo="$TMP_ROOT/omp-restoration-backoff-root"
  home="$TMP_ROOT/omp-restoration-backoff-home"
  arm_log="$TMP_ROOT/omp-restoration-backoff-arms.log"
  action="$TMP_ROOT/omp-restoration-backoff.action"
  retiring="$TMP_ROOT/omp-restoration-backoff.retiring"
  stop="$TMP_ROOT/omp-restoration-backoff.stop"
  mkdir -p "$repo/bin" "$home/state" "$home/config"
  install_omp_watch_extension_fixture "$repo"
  plugin="$repo/.omp/extensions/fm-primary-omp-watch.ts"
  cat > "$repo/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
set -eu

arm_id=1
if [ -f "${FM_ARM_LOG:?}" ]; then
  arm_id=$(( $(wc -l < "$FM_ARM_LOG") + 1 ))
fi
printf '%s\n' "$arm_id" >> "$FM_ARM_LOG"
if [ "$arm_id" -eq 1 ]; then
  printf 'watcher: started pid=%s (beacon fresh)\n' "$$"
  while [ ! -e "${FM_ACTION_FILE:?}" ]; do sleep 0.01; done
  printf 'signal: restoration probe\n'
  exit 0
fi
if [ "$arm_id" -eq 2 ]; then
  trap 'printf "retiring\n" > "${FM_RETIRING_FILE:?}"; exit 0' TERM INT
  while sleep 1; do :; done
fi
printf 'watcher: started pid=%s (beacon fresh)\n' "$$"
trap 'exit 0' TERM INT
while [ ! -e "${FM_STOP_FILE:?}" ]; do sleep 0.01; done
SH
  chmod +x "$repo/bin/fm-watch-arm.sh"
  out=$(PLUGIN="$plugin" FM_HOME="$home" FM_ROOT_OVERRIDE="$repo" FM_ARM_LOG="$arm_log" FM_ACTION_FILE="$action" FM_RETIRING_FILE="$retiring" FM_STOP_FILE="$stop" FM_WATCH_REARM_RETRY_BASE_MS=200 FM_WATCH_REARM_RETRY_MAX_MS=200 FM_PI_ARM_READY_TIMEOUT_MS=25 FM_WATCH_REARM_RETRY_LIMIT=1 node --input-type=module 2>&1 <<'EOF'
import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { pathToFileURL } from "node:url";

let tool = null;
const handlers = new Map();
const deliveries = [];
const pi = {
  on(event, handler) {
    handlers.set(event, handler);
  },
  registerCommand() {},
  registerTool(candidate) {
    if (candidate.name === "fm_watch_arm_omp") tool = candidate;
  },
  sendUserMessage: async (content) => {
    deliveries.push(content);
  },
};
const armCount = () => {
  if (!existsSync(process.env.FM_ARM_LOG)) return 0;
  const body = readFileSync(process.env.FM_ARM_LOG, "utf8").trim();
  return body ? body.split("\n").length : 0;
};
const waitFor = async (description, predicate) => {
  for (let i = 0; i < 500; i += 1) {
    if (predicate()) return;
    await new Promise((resolve) => setTimeout(resolve, 10));
  }
  throw new Error(`timed out waiting for ${description}`);
};

writeFileSync(`${process.env.FM_HOME}/state/.lock`, `${process.pid}\n`);
const mod = await import(pathToFileURL(process.env.PLUGIN).href);
mod.default(pi);
await tool.execute({}, undefined, undefined, {});
await waitFor("initial arm", () => armCount() === 1);
writeFileSync(process.env.FM_ACTION_FILE, "signal\n");
await waitFor("unready successor retirement", () => existsSync(process.env.FM_RETIRING_FILE));
await new Promise((resolve) => setTimeout(resolve, 20));
const redundant = await tool.execute({}, undefined, undefined, {});
if (!redundant.content[0]?.text.includes("unchanged")) {
  throw new Error(`manual re-arm escaped restoration backoff: ${redundant.content[0]?.text}`);
}
if (armCount() !== 2) {
  throw new Error(`manual re-arm spawned ${armCount()} arms during restoration backoff`);
}
await waitFor("automatic successor", () => armCount() === 3);
await waitFor("original follow-up", () => deliveries.length === 1);
await handlers.get("session_shutdown")();
EOF
)
  status=$?
  expect_code 0 "$status" "omp restoration backoff must retain manual re-arm ownership"
  [ -z "$out" ] || fail "omp restoration-backoff test printed output: $out"
  pass "omp restoration backoff retains manual re-arm ownership"
}

# --- Run them ---
test_omp_error_clears_child
test_omp_retry_exhaustion_clears_child
test_omp_liveness_probe_rejects_dead_child
test_omp_live_child_noop_works
test_omp_replacement_session_rearms
test_omp_actionable_closes_restore_successors
test_omp_started_then_failed_close_retries
test_omp_session_restart_resets_state
test_omp_unready_retry_exhausts_once
test_omp_restoration_backoff_owns_manual_rearm_window

echo ""
echo "--- Results ---"
if [ "${failures:-0}" -eq 0 ]; then echo "All tests passed."; else echo "${failures} test(s) failed."; exit 1; fi
