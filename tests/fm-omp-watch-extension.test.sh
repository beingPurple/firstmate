#!/usr/bin/env bash
# Tests for the omp primary watcher extension, covering the six
# stale-ownership regression cases enumerated in the omp-watcher-continuity
# investigation report.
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

# --- Test 1: close clears child ---
test_omp_close_clears_child() {
  local repo home plugin log stop out status
  repo="$TMP_ROOT/omp-close-clear-root"
  home="$TMP_ROOT/omp-close-clear-home"
  log="$TMP_ROOT/omp-close-clear.log"
  stop="$TMP_ROOT/omp-close-clear.stop"
  mkdir -p "$repo/bin" "$home/state" "$home/config"
  install_omp_watch_extension_fixture "$repo"
  plugin="$repo/.omp/extensions/fm-primary-omp-watch.ts"
  cat > "$repo/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
printf 'watcher: started pid=%s (beacon fresh)\n' "$$"
printf 'arm\n' >> "${FM_ARM_LOG:?}"
exit 0
SH
  chmod +x "$repo/bin/fm-watch-arm.sh"
  out=$(PLUGIN="$plugin" FM_HOME="$home" FM_ROOT_OVERRIDE="$repo" FM_ARM_LOG="$log" FM_STOP_FILE="$stop" FM_WATCH_REARM_RETRY_LIMIT=1 node --input-type=module 2>&1 <<'EOF'
import { existsSync, writeFileSync } from "node:fs";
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
// Wait for the arm child to exit and close handler to run
for (let i = 0; i < 250; i += 1) {
  if (existsSync(process.env.FM_ARM_LOG)) break;
  await new Promise((resolve) => setTimeout(resolve, 10));
}
await new Promise((resolve) => setTimeout(resolve, 500));
// Call execute again — if child was cleared, it will re-arm
const second = await tool.execute({}, undefined, undefined, {});
if (second.content[0]?.text.includes("already owns an arm child")) {
  throw new Error(`child NOT cleared after close: ${second.content[0]?.text}`);
}
if (!second.content[0]?.text.includes("started")) {
  throw new Error(`second call did not re-arm: ${second.content[0]?.text}`);
}
EOF
)
  status=$?
  expect_code 0 "$status" "omp close handler must clear child so re-arm succeeds"
  [ -z "$out" ] || fail "omp close-clear test printed output: $out"
  pass "omp close handler clears child, allowing re-arm"
}

# --- Test 2: error clears child ---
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

# --- Test 3: retry-exhaustion clears child ---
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

# --- Test 4: liveness probe rejects dead child ---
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
while sleep 1; do :; done
SH
  chmod +x "$repo/bin/fm-watch-arm.sh"
  out=$(PLUGIN="$plugin" FM_HOME="$home" FM_ROOT_OVERRIDE="$repo" FM_PID_FILE="$pid_file" FM_WATCH_REARM_RETRY_LIMIT=1 node --input-type=module 2>&1 <<'EOF'
import { existsSync, readFileSync, writeFileSync } from "node:fs";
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
// First arm to get a live child
const first = await tool.execute({}, undefined, undefined, {});
if (!first.content[0]?.text.includes("started")) {
  throw new Error(`initial arm did not start: ${first.content[0]?.text}`);
}
// Poll until the arm script writes its PID file
let childPid = 0;
for (let i = 0; i < 100; i += 1) {
  if (existsSync(process.env.FM_PID_FILE)) {
    childPid = parseInt(readFileSync(process.env.FM_PID_FILE, "utf8").trim());
    if (childPid > 0) break;
  }
  await new Promise((resolve) => setTimeout(resolve, 10));
}
if (!childPid || childPid < 1) throw new Error("arm script never wrote PID file");
process.kill(childPid, "SIGKILL");
// Wait for close handler to fire
await new Promise((resolve) => setTimeout(resolve, 200));
// The close handler and releaseChild should have cleared child.
// Call execute again: it must re-arm, NOT return unchanged.
const second = await tool.execute({}, undefined, undefined, {});
if (second.content[0]?.text.includes("already owns an arm child")) {
  throw new Error(`unchanged returned for dead child: ${second.content[0]?.text}`);
}
if (!second.content[0]?.text.includes("started")) {
  throw new Error(`second call did not re-arm dead child: ${second.content[0]?.text}`);
}
// Clean up the second arm child so Node can exit
let secondPid = 0;
for (let i = 0; i < 100; i += 1) {
  if (existsSync(process.env.FM_PID_FILE)) {
    const maybePid = parseInt(readFileSync(process.env.FM_PID_FILE, "utf8").trim());
    if (maybePid > 0 && maybePid !== childPid) {
      secondPid = maybePid;
      break;
    }
  }
  await new Promise((resolve) => setTimeout(resolve, 10));
}
if (secondPid > 0) {
  try { process.kill(secondPid, "SIGKILL"); } catch {}
}
EOF
)
  status=$?
  expect_code 0 "$status" "omp liveness probe must reject a dead child"
  [ -z "$out" ] || fail "omp liveness-probe test printed output: $out"
  pass "omp liveness probe rejects dead child and re-arms"
}

# --- Test 5: session restart resets state ---
test_omp_session_restart_resets_state() {
  local repo home plugin log stop out status
  repo="$TMP_ROOT/omp-session-restart-root"
  home="$TMP_ROOT/omp-session-restart-home"
  log="$TMP_ROOT/omp-session-restart.log"
  stop="$TMP_ROOT/omp-session-restart.stop"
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
  out=$(PLUGIN="$plugin" FM_HOME="$home" FM_ROOT_OVERRIDE="$repo" FM_ARM_LOG="$log" FM_STOP_FILE="$stop" node --input-type=module 2>&1 <<'EOF'
import { readFileSync, writeFileSync } from "node:fs";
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
await tool.execute({}, undefined, undefined, {});
// Simulate session restart
const sessionStart = handlers.get("session_start");
if (!sessionStart) throw new Error("no session_start handler registered");
await sessionStart();
// Call execute — should succeed (child was alive so session_start keeps it,
// but stale-child would be cleared; test that the handler exists and runs)
// Kill the current child first so it is dead by session_start time
writeFileSync(process.env.FM_STOP_FILE, "stop\n");
await new Promise((resolve) => setTimeout(resolve, 200));
// Now simulate session restart on dead child
await sessionStart();
// Verify re-arm after dead-child session_start
const afterDead = await tool.execute({}, undefined, undefined, {});
if (afterDead.content[0]?.text.includes("already owns an arm child")) {
  throw new Error(`session_start did not clear dead child: ${afterDead.content[0]?.text}`);
}
EOF
)
  status=$?
  expect_code 0 "$status" "omp session_start must reset stale arm state"
  [ -z "$out" ] || fail "omp session-restart test printed output: $out"
  pass "omp session_start resets stale arm state"
}

# --- Test 6: legitimate live-child no-op still works ---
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
// Clean up — write stop file so arm child exits cleanly
writeFileSync(process.env.FM_STOP_FILE, "stop\n");
EOF
)
  status=$?
  expect_code 0 "$status" "omp live-child no-op must return unchanged"
  [ -z "$out" ] || fail "omp live-noop test printed output: $out"
  pass "omp legitimate live-child no-op returns unchanged"
}

# --- Test 7: replacement session in the same process re-arms on its own ---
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

// Clean up — write stop file so the arm child exits cleanly.
writeFileSync(process.env.FM_STOP_FILE, "stop\n");
EOF
)
  status=$?
  expect_code 0 "$status" "omp replacement session must re-arm without a manual tool call"
  [ -z "$out" ] || fail "omp replacement-session test printed output: $out"
  pass "omp replacement session re-arms itself and a retired activation stays refused"
}

# --- Run them ---
test_omp_close_clears_child
test_omp_error_clears_child
test_omp_retry_exhaustion_clears_child
test_omp_liveness_probe_rejects_dead_child
test_omp_session_restart_resets_state
test_omp_live_child_noop_works
test_omp_replacement_session_rearms

echo ""
echo "--- Results ---"
if [ "${failures:-0}" -eq 0 ]; then echo "All tests passed."; else echo "${failures} test(s) failed."; exit 1; fi
