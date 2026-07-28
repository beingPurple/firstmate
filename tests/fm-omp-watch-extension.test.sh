#!/usr/bin/env bash
# Tests for the tracked omp primary watcher extension (fm-primary-omp-watch.ts).
#
# Modeled on tests/fm-pi-watch-extension.test.sh's structure: install a
# fixture, then dynamically import the real tracked .ts extension against
# mocked collaborators and a mocked bin/fm-watch-arm.sh. Scoped to the four
# TDD scenarios from the fix-watcher task's original brief (data/fix-watcher/
# brief.md, commit 767a29a) rather than Pi's full later-hardened surface:
#   1. Watcher auto-arm on startup
#   2. Wake detection at turn end
#   3. Survive reload (re-arm within the bounded retry window)
#   4. No false wakes (plus the double-injection guards that enforce it)
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-omp-watch-extension)
EXT="$ROOT/.omp/extensions/fm-primary-omp-watch.ts"
# Node 24+ warns on some type-stripped dynamic imports; unrelated to plugin
# output, which the assertions intentionally require empty/exact.
export NODE_NO_WARNINGS=1

# The tracked extension's only reference to @oh-my-pi/pi-coding-agent is
# `import type { ExtensionAPI } from "@oh-my-pi/pi-coding-agent"` (grep-
# verified: no other import in the file names that package, unlike Pi's
# fm-primary-pi-watch.ts, which calls typebox's real Type.Object(...) at
# runtime and therefore needs a real node_modules stub). `import type` is
# type-only and Node's native TypeScript type-stripping erases it entirely
# without ever resolving the module specifier - empirically confirmed by
# dynamically importing the tracked extension with no
# node_modules/@oh-my-pi present at all (import succeeded, `mod.default`
# was a function). This fixture installs no package stub for that reason;
# it would be dead, misleading scaffolding for a dependency the code never
# touches at runtime.
install_omp_watch_extension_fixture() {
  local repo=$1
  mkdir -p "$repo/.omp/extensions" "$repo/bin"
  cp "$EXT" "$repo/.omp/extensions/fm-primary-omp-watch.ts"
  cp "$ROOT/bin/fm-operational-input.sh" "$repo/bin/fm-operational-input.sh"
  chmod +x "$repo/bin/fm-operational-input.sh"
}

test_tracked_omp_extension_present_and_self_hashing() {
  local text
  assert_present "$EXT" "tracked omp primary watcher extension is missing"
  text=$(cat "$EXT")
  assert_contains "$text" '"@oh-my-pi/pi-coding-agent"' "tracked extension does not import omp's real package"
  assert_not_contains "$text" "@earendil-works" "tracked extension imports Pi's package instead of omp's own"
  assert_contains "$text" "fm_watch_arm_omp" "tracked extension missing omp tool name"
  assert_contains "$text" "sendUserMessage" "tracked extension missing omp wake API"
  assert_contains "$text" 'deliverAs: "followUp"' "tracked extension missing followUp delivery"
  assert_contains "$text" ".omp-watch-extension-loaded" "tracked extension missing loaded marker"
  assert_contains "$text" 'createHash("sha256").update(readFileSync(extensionFile)).digest("hex")' "tracked extension does not self-hash its own content for extensionVersion"
  assert_contains "$text" 'fileURLToPath(import.meta.url)' "tracked extension does not self-locate via import.meta.url"
  assert_contains "$text" "pi.tool?.({" "tracked extension does not use omp's pi.tool() registration form"
  assert_not_contains "$text" "registerCommand" "tracked extension registers a slash command omp's API surface here does not expose"
  assert_contains "$text" 'pi.on?.("agent_settled"' "tracked extension does not listen for agent_settled"
  assert_contains "$text" 'pi.on?.("agent_end"' "tracked extension does not also listen for agent_end"
  pass "omp primary watcher extension is tracked at its auto-discovered path, self-hashing, and omp-native"
}

test_omp_auto_arm_on_startup() {
  local repo home plugin armlog stopfile out status
  repo="$TMP_ROOT/omp-autoarm-root"
  home="$TMP_ROOT/omp-autoarm-home"
  armlog="$TMP_ROOT/omp-autoarm.armlog"
  stopfile="$TMP_ROOT/omp-autoarm.stop"
  mkdir -p "$repo/bin" "$home/state" "$home/config"
  install_omp_watch_extension_fixture "$repo"
  plugin="$repo/.omp/extensions/fm-primary-omp-watch.ts"
  cat > "$repo/bin/fm-watch-arm.sh" <<SH
#!/usr/bin/env bash
printf 'arm=%s\n' "\$\$" >> "\${FM_ARM_LOG:?}"
printf 'watcher: started pid=%s (mock)\n' "\$\$"
trap 'exit 0' TERM INT
while [ ! -e "\${FM_STOP_FILE:?}" ]; do sleep 0.02; done
SH
  chmod +x "$repo/bin/fm-watch-arm.sh"
  out=$(PLUGIN="$plugin" FM_HOME="$home" FM_ROOT_OVERRIDE="$repo" FM_ARM_LOG="$armlog" FM_STOP_FILE="$stopfile" node --input-type=module 2>&1 <<'EOF'
import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { pathToFileURL } from "node:url";

let tool = null;
const pi = {
  on() {},
  tool(candidate) {
    if (candidate.name === "fm_watch_arm_omp") tool = candidate;
  },
  sendUserMessage: async () => {},
};
// Own the session lock so lockOwnership() resolves "owned" - the auto-arm
// precondition - but never call the tool or fire session_start ourselves.
writeFileSync(`${process.env.FM_HOME}/state/.lock`, `${process.pid}\n`);
if (existsSync(process.env.FM_ARM_LOG)) throw new Error("watcher already armed before load");
const mod = await import(pathToFileURL(process.env.PLUGIN).href);
mod.default(pi);
if (!tool) throw new Error("omp watch tool was not registered");

// Extension loads -> watcher not running -> watcher gets armed, with no
// explicit tool call and no session_start event fired by this harness.
for (let i = 0; i < 250 && !existsSync(process.env.FM_ARM_LOG); i += 1) {
  await new Promise((r) => setTimeout(r, 20));
}
if (!existsSync(process.env.FM_ARM_LOG)) {
  throw new Error("extension did not auto-arm the watcher on startup");
}
if (!readFileSync(process.env.FM_ARM_LOG, "utf8").includes("arm=")) {
  throw new Error("arm log missing the mock arm invocation");
}
const marker = readFileSync(`${process.env.FM_HOME}/state/.omp-watch-extension-loaded`, "utf8");
if (!marker.includes("sha256:")) throw new Error(`loaded marker missing self-hash: ${marker}`);

// A manual call while the auto-armed child is live must be an owned no-op,
// independently confirming the earlier arm was already this extension's own.
const result = await tool.execute();
if (!result.content[0].text.includes("unchanged") || !result.content[0].text.includes("already owns an arm child")) {
  throw new Error(`tool did not report an already-armed watcher: ${result.content[0].text}`);
}
writeFileSync(process.env.FM_STOP_FILE, "stop\n");
process.exit(0);
EOF
)
  status=$?
  expect_code 0 "$status" "omp extension must auto-arm the watcher on startup with no explicit tool call or session_start event"
  [ -z "$out" ] || fail "omp auto-arm test printed output: $out"
  pass "omp extension auto-arms the watcher on startup"
}

test_omp_wake_detection_at_turn_end() {
  local repo home plugin out status
  repo="$TMP_ROOT/omp-wake-detect-root"
  home="$TMP_ROOT/omp-wake-detect-home"
  mkdir -p "$repo/bin" "$home/state" "$home/config"
  install_omp_watch_extension_fixture "$repo"
  plugin="$repo/.omp/extensions/fm-primary-omp-watch.ts"
  # No state/.lock and no bin/fm-watch-arm.sh: lockOwnership() resolves
  # "missing", so nothing auto-arms here. This isolates the agent-boundary
  # wake-detection path (checkWakeQueue) from the arm lifecycle.
  printf 'signal: status changed for task-a\n' > "$home/state/.wake-queue"
  out=$(PLUGIN="$plugin" FM_HOME="$home" FM_ROOT_OVERRIDE="$repo" node --input-type=module 2>&1 <<'EOF'
import { pathToFileURL } from "node:url";

let agentSettled = null;
let sendCount = 0;
let prompt = "";
const pi = {
  on(event, handler) {
    if (event === "agent_settled") agentSettled = handler;
  },
  tool() {},
  sendUserMessage: async (message) => {
    sendCount += 1;
    prompt = message;
  },
};
const mod = await import(pathToFileURL(process.env.PLUGIN).href);
mod.default(pi);
if (!agentSettled) throw new Error("omp extension did not register agent_settled");

// A status file already queued a wake (state/.wake-queue populated) before
// this turn ended; the extension must detect it at the next agent boundary
// and inject a followUp wake, since no live watcher child owns delivery.
await agentSettled();
if (sendCount !== 1) throw new Error(`expected exactly one wake, got ${sendCount}`);
if (!prompt.startsWith("\u2063FIRSTMATE_OP: v1 watcher: ")) {
  throw new Error(`untyped operational follow-up: ${prompt}`);
}
if (!prompt.includes("FIRSTMATE WATCHER WAKE")) {
  throw new Error(`missing follow-up prompt: ${prompt}`);
}
if (!prompt.includes("detected queued wakes but no live watcher child")) {
  throw new Error(`wake message missing queue-detection reason: ${prompt}`);
}
if (!prompt.includes("re-arm and drain")) {
  throw new Error(`wake message missing re-arm/drain guidance: ${prompt}`);
}
EOF
)
  status=$?
  expect_code 0 "$status" "omp extension must inject a followUp wake when the queue has an entry and no watcher child is live"
  [ -z "$out" ] || fail "omp wake-detection test printed output: $out"
  pass "omp extension detects a queued wake at the next agent boundary and injects a followUp"
}

test_omp_survives_reload_via_retry_backoff() {
  local repo home plugin armlog counterfile stopfile out status
  repo="$TMP_ROOT/omp-reload-root"
  home="$TMP_ROOT/omp-reload-home"
  armlog="$TMP_ROOT/omp-reload.armlog"
  counterfile="$TMP_ROOT/omp-reload.count"
  stopfile="$TMP_ROOT/omp-reload.stop"
  mkdir -p "$repo/bin" "$home/state" "$home/config"
  install_omp_watch_extension_fixture "$repo"
  plugin="$repo/.omp/extensions/fm-primary-omp-watch.ts"
  # First invocation simulates the watcher having been killed: it exits
  # immediately with no actionable output, which classifyClose treats as a
  # bare failure (not a real signal/stale/check/heartbeat event). The second
  # invocation (the re-arm) stays up, proving a successor watcher started
  # within the bounded retry window.
  cat > "$repo/bin/fm-watch-arm.sh" <<SH
#!/usr/bin/env bash
count_file="\${FM_COUNT_FILE:?}"
count=0
[ -f "\$count_file" ] && count=\$(cat "\$count_file")
count=\$((count + 1))
printf '%s' "\$count" > "\$count_file"
printf 'arm=%s\n' "\$\$" >> "\${FM_ARM_LOG:?}"
if [ "\$count" -eq 1 ]; then
  exit 1
fi
printf 'watcher: started pid=%s (mock)\n' "\$\$"
trap 'exit 0' TERM INT
while [ ! -e "\${FM_STOP_FILE:?}" ]; do sleep 0.02; done
SH
  chmod +x "$repo/bin/fm-watch-arm.sh"
  out=$(PLUGIN="$plugin" FM_HOME="$home" FM_ROOT_OVERRIDE="$repo" FM_ARM_LOG="$armlog" FM_COUNT_FILE="$counterfile" FM_STOP_FILE="$stopfile" \
    FM_WATCH_REARM_RETRY_BASE_MS=5 FM_WATCH_REARM_RETRY_MAX_MS=10 FM_WATCH_REARM_RETRY_LIMIT=3 \
    node --input-type=module 2>&1 <<'EOF'
import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { pathToFileURL } from "node:url";

let sendCount = 0;
let lastMessage = "";
const pi = {
  on() {},
  tool() {},
  sendUserMessage: async (message) => {
    sendCount += 1;
    lastMessage = message;
  },
};
writeFileSync(`${process.env.FM_HOME}/state/.lock`, `${process.pid}\n`);
const mod = await import(pathToFileURL(process.env.PLUGIN).href);
mod.default(pi);

// Wait for the second (re-armed) invocation to record itself.
let count = 0;
for (let i = 0; i < 250 && count < 2; i += 1) {
  await new Promise((r) => setTimeout(r, 20));
  if (existsSync(process.env.FM_COUNT_FILE)) {
    count = Number(readFileSync(process.env.FM_COUNT_FILE, "utf8").trim());
  }
}
if (count < 2) throw new Error(`watcher did not re-arm after the first close (count=${count})`);

// A bare, non-actionable close is bounded exponential-backoff continuity,
// not a wake: the agent should not be interrupted just because the watcher
// had to restart itself.
if (sendCount !== 0) throw new Error(`unexpected wake during silent re-arm: ${lastMessage}`);

writeFileSync(process.env.FM_STOP_FILE, "stop\n");
process.exit(0);
EOF
)
  status=$?
  expect_code 0 "$status" "omp extension must re-arm the watcher within the bounded retry window after a bare failed close"
  [ -z "$out" ] || fail "omp reload-survival test printed output: $out"
  pass "omp extension survives a dead watcher and re-arms within the retry window"
}

test_omp_no_false_wakes_and_double_injection_guard() {
  local repo home plugin armlog stopfile out status
  repo="$TMP_ROOT/omp-no-false-wake-root"
  home="$TMP_ROOT/omp-no-false-wake-home"
  armlog="$TMP_ROOT/omp-no-false-wake.armlog"
  stopfile="$TMP_ROOT/omp-no-false-wake.stop"
  mkdir -p "$repo/bin" "$home/state" "$home/config"
  install_omp_watch_extension_fixture "$repo"
  plugin="$repo/.omp/extensions/fm-primary-omp-watch.ts"
  cat > "$repo/bin/fm-watch-arm.sh" <<SH
#!/usr/bin/env bash
printf 'arm=%s\n' "\$\$" >> "\${FM_ARM_LOG:?}"
printf 'watcher: started pid=%s (mock)\n' "\$\$"
trap 'exit 0' TERM INT
while [ ! -e "\${FM_STOP_FILE:?}" ]; do sleep 0.02; done
SH
  chmod +x "$repo/bin/fm-watch-arm.sh"
  # Part (A): a genuinely healthy watcher (real armed child) with an empty
  # queue must never inject a follow-up, even across overlapping turn-end
  # calls that race the agentSettledCheckInFlight reentrancy guard.
  out=$(PLUGIN="$plugin" FM_HOME="$home" FM_ROOT_OVERRIDE="$repo" FM_ARM_LOG="$armlog" FM_STOP_FILE="$stopfile" node --input-type=module 2>&1 <<'EOF'
import { existsSync, writeFileSync } from "node:fs";
import { pathToFileURL } from "node:url";

let agentSettled = null;
let sendCount = 0;
const pi = {
  on(event, handler) {
    if (event === "agent_settled") agentSettled = handler;
  },
  tool() {},
  sendUserMessage: async () => {
    sendCount += 1;
  },
};
writeFileSync(`${process.env.FM_HOME}/state/.lock`, `${process.pid}\n`);
const mod = await import(pathToFileURL(process.env.PLUGIN).href);
mod.default(pi);
if (!agentSettled) throw new Error("omp extension did not register agent_settled");

// Wait for a genuinely healthy watcher, not an accident of timing before the
// arm even started.
for (let i = 0; i < 250 && !existsSync(process.env.FM_ARM_LOG); i += 1) {
  await new Promise((r) => setTimeout(r, 20));
}
if (!existsSync(process.env.FM_ARM_LOG)) throw new Error("watcher never armed for the healthy no-op case");

// No status file changes: ordinary turn-end checks, including two calls that
// race the reentrancy guard, must never inject a false wake while the
// watcher is healthy and the queue is empty.
await Promise.all([agentSettled(), agentSettled()]);
await agentSettled();
if (sendCount !== 0) throw new Error(`false wake injected with a healthy watcher and empty queue (count=${sendCount})`);

writeFileSync(process.env.FM_STOP_FILE, "stop\n");
process.exit(0);
EOF
)
  status=$?
  expect_code 0 "$status" "omp extension must not inject a wake with a healthy watcher and an empty queue"
  [ -z "$out" ] || fail "omp no-false-wake (healthy watcher) test printed output: $out"

  # Part (B): a queued wake with no live watcher, but the turn-end boundary
  # fires twice back-to-back before the first async send resolves (agent_end
  # firing right after agent_settled for one logical turn). The
  # agentSettledCheckInFlight guard must collapse that into exactly one
  # injected wake, never two.
  out=$(PLUGIN="$plugin" FM_HOME="$home" FM_ROOT_OVERRIDE="$repo" node --input-type=module 2>&1 <<'EOF'
import { writeFileSync } from "node:fs";
import { pathToFileURL } from "node:url";

let agentSettled = null;
let sendCount = 0;
const pi = {
  on(event, handler) {
    if (event === "agent_settled") agentSettled = handler;
  },
  tool() {},
  sendUserMessage: async () => {
    sendCount += 1;
  },
};
// No state/.lock: no watcher gets auto-armed, so child stays null and this
// isolates the double-injection guard from the arm lifecycle.
writeFileSync(`${process.env.FM_HOME}/state/.wake-queue`, "signal: status changed for task-b\n");
const mod = await import(pathToFileURL(process.env.PLUGIN).href);
mod.default(pi);
if (!agentSettled) throw new Error("omp extension did not register agent_settled");

await Promise.all([agentSettled(), agentSettled()]);
if (sendCount !== 1) throw new Error(`expected exactly one wake from two overlapping turn-end calls, got ${sendCount}`);
EOF
)
  status=$?
  expect_code 0 "$status" "omp extension must collapse two overlapping turn-end calls into exactly one injected wake"
  [ -z "$out" ] || fail "omp no-false-wake (double injection) test printed output: $out"
  pass "omp extension injects no false wakes and collapses overlapping turn-end calls into one"
}

test_tracked_omp_extension_present_and_self_hashing
test_omp_auto_arm_on_startup
test_omp_wake_detection_at_turn_end
test_omp_survives_reload_via_retry_backoff
test_omp_no_false_wakes_and_double_injection_guard
