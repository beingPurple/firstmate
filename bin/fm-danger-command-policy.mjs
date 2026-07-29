#!/usr/bin/env node
// Semantic policy for the danger-guard: is a shell command destructive,
// irreversible, or privilege-escalating?
//
// The captain's standing rule is that firstmate and its workers never execute
// such a command themselves - they explain why it is needed, hand the captain
// the exact command, and wait. Tidying up an agent's own misstep is not an
// exception. This policy blocks exactly that class of command; unlike the
// watcher-arm and cd seatbelts it is deliberately NOT scoped to the primary
// checkout, because the risk lives in crewmate task worktrees. See
// docs/danger-guard.md for the full contract.
//
// The shell tokenizer and command-position analysis are imported from
// bin/fm-arm-command-policy.mjs, the sole owner of firstmate's shell
// classification, so this guard never duplicates shell lexing. Matching is on
// command STRUCTURE only - never on a substring of arbitrary text - so a
// command that merely mentions a dangerous pattern as data (a grep pattern, an
// echoed sentence, a documentation edit) is always allowed. This policy never
// evaluates, expands, sources, or runs any byte of the submitted command.

import { Lexer, splitProgram, commandPosition } from "./fm-arm-command-policy.mjs";
import { realpathSync } from "node:fs";
import { fileURLToPath } from "node:url";

// Appended to every reason so the worker is told the escape route, not just the
// refusal. bin/fm-brief.sh states the same rule in the generated brief.
const ESCALATION =
  "Do not run it and do not work around it: append a blocked: status line carrying the exact command and why it is needed, then stop. Firstmate relays it to the captain, who runs it.";

const REASONS = {
  "recursive-remove":
    "a recursive or forced rm irreversibly deletes files, and cleaning up your own temp files or your own mistake is not an exception.",
  "privilege-escalation":
    "running a command as another user or as root escalates privilege beyond what this worker is authorized to hold.",
  "force-push":
    "a force push overwrites remote history that other work may already be built on.",
  "hard-reset":
    "git reset --hard discards uncommitted work with no recovery path.",
  "clean-force":
    "git clean with force deletes untracked files outright; use git clean -n to see what it would remove.",
  "world-writable":
    "chmod 777 makes a path writable by every account on the machine.",
  "filesystem-format":
    "mkfs formats a device and destroys everything already on it.",
  "raw-device-write":
    "dd with an output file overwrites its target block by block with no recovery path.",
  "remote-pipe-shell":
    "piping a remote download straight into a shell executes unreviewed remote code.",
};

// Privilege escalators. sudo is consumed as a WRAPPER by commandPosition, so it
// surfaces in position.wrappers rather than as the command word; pkexec and doas
// are not wrappers and surface as the command word.
const PRIVILEGE_WRAPPERS = new Set(["sudo"]);
const PRIVILEGE_COMMANDS = new Set(["sudo", "pkexec", "doas"]);

// Shells whose -c payload is re-classified, and which count as the sink of a
// remote-fetch pipe.
const SHELLS = new Set(["sh", "bash", "zsh", "dash", "ksh", "mksh", "ash"]);
const FETCHERS = new Set(["curl", "wget"]);

// git global options that consume a separate following word before the
// subcommand. Long forms normally use `=`, which needs no lookahead.
const GIT_GLOBAL_WITH_ARGUMENT = new Set([
  "-C",
  "-c",
  "--git-dir",
  "--work-tree",
  "--namespace",
  "--exec-path",
  "--config-env",
]);

// xargs builds and runs another command, so `find . | xargs rm -rf` is the same
// deletion as a bare `rm -rf`. These are the GNU option sets that consume a
// separate following word, used only to locate the utility xargs will run.
// Options whose argument is optional (-e, -i, -l, --replace) are treated as
// taking none, so an ambiguous form leaves the utility visible rather than
// swallowing it: an over-consumed option would silently disarm the guard.
const XARGS_SHORT_WITH_ARGUMENT = new Set(["a", "d", "E", "I", "L", "n", "P", "s"]);
const XARGS_LONG_WITH_ARGUMENT = new Set([
  "arg-file",
  "delimiter",
  "eof",
  "max-args",
  "max-chars",
  "max-lines",
  "max-procs",
  "process-slot-var",
]);

const MAX_PAYLOAD_DEPTH = 3;

function basename(value) {
  return value.split("/").filter(Boolean).at(-1) || value;
}

function deny(code) {
  return { decision: "deny", code, reason: `${REASONS[code]} ${ESCALATION}` };
}

// Words after the command word, with an end-of-options `--` respected.
function argumentWords(position) {
  return position.words.slice(position.index + 1);
}

// True when a short-option cluster such as -rf, -fr, or -Rf carries `letter`.
// A `--long` word and a bare `-` are never short clusters.
function shortClusterHas(value, letters) {
  if (!value.startsWith("-") || value === "-" || value.startsWith("--")) return false;
  return value.slice(1).split("").some((character) => letters.has(character));
}

function hasFlag(words, letters, longNames) {
  let endOfOptions = false;
  for (const word of words) {
    if (endOfOptions) break;
    if (word.value === "--") {
      endOfOptions = true;
      continue;
    }
    if (word.value.startsWith("--")) {
      const equals = word.value.indexOf("=");
      const name = word.value.slice(2, equals === -1 ? undefined : equals);
      if (longNames.has(name)) return true;
      continue;
    }
    if (shortClusterHas(word.value, letters)) return true;
  }
  return false;
}

// The first non-option operand, which is chmod's mode word.
function firstOperand(words) {
  let endOfOptions = false;
  for (const word of words) {
    if (!endOfOptions && word.value === "--") {
      endOfOptions = true;
      continue;
    }
    if (!endOfOptions && word.value.startsWith("-") && word.value !== "-") continue;
    return word.value;
  }
  return "";
}

// git's subcommand: the first operand after any global options.
function gitSubcommand(words) {
  let index = 0;
  while (index < words.length) {
    const value = words[index].value;
    if (!value.startsWith("-")) return { name: value, rest: words.slice(index + 1) };
    if (GIT_GLOBAL_WITH_ARGUMENT.has(value)) {
      index += 2;
      continue;
    }
    index += 1;
  }
  return { name: "", rest: [] };
}

function gitDecision(words) {
  const { name, rest } = gitSubcommand(words);
  if (name === "push" && hasFlag(rest, new Set(["f"]), new Set(["force", "force-with-lease", "force-if-includes"]))) {
    return deny("force-push");
  }
  if (name === "reset" && hasFlag(rest, new Set(), new Set(["hard"]))) return deny("hard-reset");
  if (name === "clean") {
    const dryRun = hasFlag(rest, new Set(["n"]), new Set(["dry-run"]));
    const force = hasFlag(rest, new Set(["f"]), new Set(["force"]));
    if (force && !dryRun) return deny("clean-force");
  }
  return null;
}

// The literal payload of a shell -c invocation, or "" when there is none or it
// is not a plain literal word (a substitution cannot be classified safely).
function shellPayload(words) {
  for (let index = 0; index < words.length; index += 1) {
    const value = words[index].value;
    if (value === "--") return "";
    if (!value.startsWith("-") || value === "-") return "";
    if (value.startsWith("--")) continue;
    if (!value.slice(1).includes("c")) continue;
    const payload = words[index + 1];
    if (!payload || payload.subs.length > 0) return "";
    return payload.value;
  }
  return "";
}

// Index of the utility word xargs will run, after its own options.
function xargsUtilityIndex(words) {
  let index = 0;
  while (index < words.length) {
    const value = words[index].value;
    if (value === "--") return index + 1;
    if (!value.startsWith("-") || value === "-") return index;
    if (value.startsWith("--")) {
      const equals = value.indexOf("=");
      const option = value.slice(2, equals === -1 ? undefined : equals);
      index += equals === -1 && XARGS_LONG_WITH_ARGUMENT.has(option) ? 2 : 1;
      continue;
    }
    let consumed = 1;
    for (let offset = 1; offset < value.length; offset += 1) {
      if (!XARGS_SHORT_WITH_ARGUMENT.has(value[offset])) continue;
      if (offset + 1 === value.length) consumed = 2;
      break;
    }
    index += consumed;
  }
  return index;
}

// Classify one executed command position. Returns a deny result or null.
function positionDecision(position, depth) {
  if (position.wrappers.some((wrapper) => PRIVILEGE_WRAPPERS.has(wrapper))) {
    return deny("privilege-escalation");
  }
  if (!position.command) return null;
  const name = basename(position.command.value);
  if (PRIVILEGE_COMMANDS.has(name)) return deny("privilege-escalation");
  const words = argumentWords(position);
  if (name === "rm") {
    if (hasFlag(words, new Set(["r", "R", "f"]), new Set(["recursive", "force"]))) {
      return deny("recursive-remove");
    }
    return null;
  }
  if (name === "git") return gitDecision(words);
  if (name === "chmod") {
    if (/^0*777$/.test(firstOperand(words))) return deny("world-writable");
    return null;
  }
  if (/^mkfs(\..+)?$/.test(name)) return deny("filesystem-format");
  if (name === "dd") {
    if (words.some((word) => word.value.startsWith("of="))) return deny("raw-device-write");
    return null;
  }
  if (name === "xargs" && depth < MAX_PAYLOAD_DEPTH) {
    const utility = words.slice(xargsUtilityIndex(words));
    if (utility.length > 0) {
      const nested = positionDecision(
        { words: utility, index: 0, command: utility[0], wrappers: [] },
        depth + 1,
      );
      if (nested) return nested;
    }
    return null;
  }
  if (SHELLS.has(name) && depth < MAX_PAYLOAD_DEPTH) {
    const payload = shellPayload(words);
    if (payload) {
      const nested = programDecision(payload, depth + 1);
      if (nested) return nested;
    }
  }
  return null;
}

// A maximal pipeline that both downloads from the network and feeds a shell.
function pipelineFeedsShell(positions, start, end) {
  let fetched = false;
  for (let index = start; index <= end; index += 1) {
    const position = positions[index];
    if (!position.command) continue;
    const name = basename(position.command.value);
    if (fetched && SHELLS.has(name)) return true;
    if (FETCHERS.has(name)) fetched = true;
  }
  return false;
}

function isPipe(separator) {
  return separator === "|" || separator === "|&";
}

function programDecision(command, depth = 0) {
  const lexed = new Lexer(command).tokenize();
  // Fail open on syntax this classifier cannot tokenize. The threat model is
  // agent mistakes - an accidental `rm -rf` always tokenizes - so zero false
  // blocks beats catching a malformed or deliberately obfuscated bypass. A
  // guard that cries wolf gets worked around, which is worse than no guard.
  if (lexed.error) return null;

  const { nodes, separators } = splitProgram(lexed.tokens);
  // commandPosition ignores subshell/brace groups, quoted data, comments, and
  // substitutions, and skips leading assignments and wrappers to find the
  // executed command word. Every node is checked: unlike the cd-guard, a
  // dangerous command is dangerous in a pipeline stage or a background job too.
  const positions = nodes.map((node) => commandPosition(node));
  for (let index = 0; index < positions.length; index += 1) {
    const result = positionDecision(positions[index], depth);
    if (result) return result;
  }

  let start = 0;
  for (let index = 0; index < positions.length; index += 1) {
    if (isPipe(separators[index]) && index + 1 < positions.length) continue;
    if (index > start && pipelineFeedsShell(positions, start, index)) {
      return deny("remote-pipe-shell");
    }
    start = index + 1;
  }
  return null;
}

function decision(command) {
  return programDecision(command, 0) ?? { decision: "allow" };
}

function parseArguments(argv) {
  const result = { command: "", commandSet: false };
  for (let i = 0; i < argv.length; i += 1) {
    const name = argv[i];
    if (name === "--command") {
      if (i + 1 >= argv.length) throw new Error("--command requires a value");
      result.command = argv[i + 1];
      result.commandSet = true;
      i += 1;
      continue;
    }
    if (name.startsWith("--command=")) {
      result.command = name.slice("--command=".length);
      result.commandSet = true;
      continue;
    }
    throw new Error(`unknown argument: ${name}`);
  }
  return result;
}

function invokedDirectly() {
  const entry = process.argv[1];
  if (!entry) return false;
  const self = fileURLToPath(import.meta.url);
  try {
    return realpathSync(entry) === realpathSync(self);
  } catch {
    return entry === self;
  }
}

if (invokedDirectly()) {
  try {
    const args = parseArguments(process.argv.slice(2));
    if (!args.commandSet || !args.command) {
      process.stdout.write("allow\n");
    } else {
      const result = decision(args.command);
      if (result.decision === "allow") {
        process.stdout.write("allow\n");
      } else {
        process.stdout.write(`deny\t${result.code}\t${result.reason}\n`);
      }
    }
  } catch (error) {
    process.stderr.write(`${error.message}\n`);
    process.exitCode = 1;
  }
}

export { decision };
