#!/usr/bin/env node
/**
 * PreToolUse Hook: uncommitted-work guardrail for the Bash tool (2026-12-19, task 3f936caf)
 *
 * On 2026-12-15 a `git reset --hard` in the shared /Users/evan/memory checkout
 * wiped months of uncommitted hook edits. This hook stops a repeat: it blocks a
 * destructive git command only when the target repo has work that the command
 * would destroy at that moment. A clean tree passes.
 *
 * MATCHED                                     AT RISK (what makes it block)
 *   git reset --hard [ref]                    staged or unstaged changes to tracked files
 *   git checkout [--] .                       unstaged changes under that folder
 *   git checkout <ref> [--] .                 staged or unstaged changes under that folder
 *   git restore [-W] [--source=x] .           unstaged changes under that folder
 *   git restore -S -W .                       staged or unstaged changes under that folder
 *   git clean -f…                             whatever `git clean -n` with the same flags lists
 * A file that is only deleted is not at risk: these commands bring it back.
 *
 * The target repo comes from the hook payload's cwd, then `cd`/`pushd`,
 * `git -C`, subshells and simple variables set in the same command.
 *
 * ALWAYS ALLOWED: ~/.sonata/prstar-workspaces, linked git worktrees, and
 * /tmp, /private/tmp, /var/folders (which hold the session scratchpads).
 *
 * NEVER BLOCKS ON A GUESS. If the repo can't be worked out (unknown variable,
 * missing folder, --git-dir, git error or timeout), the command goes through
 * and the miss is logged. Blocks and misses are appended to
 * ~/.sonata/logs/git-destroy-guardrail.jsonl (kind: "block" | "unresolved").
 * The command text is not logged, because commands can hold secrets.
 *
 * SCOPE. Every session, worker or interactive, with no environment gate: the
 * zsh-trap hook was a silent no-op in all workers because it needed $SHELL,
 * which Sonata didn't set (memory 71df09aa). There is also no override
 * comment. `git stash` is the way through, and it loses nothing.
 * `git stash && git reset --hard` in one command passes for that reason.
 *
 * NOT COVERED: `git checkout -- <file>`, `git checkout -f`, `git switch -f`,
 * `git stash drop`, `rm`, git aliases, shell functions that wrap git, git run
 * by a script, xargs or find, and files changed earlier in the same command.
 *
 * REPLAY (12/19, 30 days, 21,477 Bash commands): 119 matches, 118 of them in
 * throwaway folders or folders since deleted. The only one in a shared checkout
 * was the 12/15 reset itself. Transcripts do not show whether a tree was dirty.
 *
 * NOT INSTALLED YET. It goes live when SonataApp.swift ensureBundledHooks lists
 * it (PreToolUse, matcher "Bash", 5s) and Sonata is deployed. That needs Evan's OK.
 */

"use strict";

const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");
const { execFileSync } = require("node:child_process");

const MAX_LISTED = 10;
const GIT_BUDGET_MS = 3500; // all git calls together; the hook's own timeout is 5s
const TEMP_ROOTS = ["/tmp", "/private/tmp", "/var/folders", "/private/var/folders"];
const PREFILTER_RE = /\bgit\b[\s\S]*\b(?:reset|clean|checkout|restore)\b/;

// ---------------------------------------------------------------- shell parser

/**
 * Parses a command into simple commands, in order. Each is
 *   { words: [parts], scope, chain }
 * A word is a list of parts: { lit, quoted }, { name } for a variable, or
 * { unknown } for something only the shell can know.
 * `scope` is a list of subshell ids. `chain` changes at every separator except
 * `&&`, so two commands with one chain id run back to back or not at all.
 * Quoted text stays inside its word, and heredoc bodies are skipped.
 */
function parse(src) {
  const out = [];
  let i = 0;
  let chain = 0;
  let scopes = 0;

  function skipHeredocs(pending) {
    // `i` is just past the newline that ends the operator's line.
    while (pending.length) {
      const { delim, dash } = pending.shift();
      while (i < src.length) {
        let end = src.indexOf("\n", i);
        if (end < 0) end = src.length;
        const line = src.slice(i, end);
        i = Math.min(end + 1, src.length);
        if ((dash ? line.replace(/^\t+/, "") : line) === delim) break;
      }
    }
  }

  /** After `$`, returns word parts. `i` points at the `$`. */
  function readDollar(scope) {
    const next = src[i + 1];
    if (next === "(" && src[i + 2] === "(") {
      const end = src.indexOf("))", i + 3);
      i = end < 0 ? src.length : end + 2;
      return { unknown: true };
    }
    if (next === "(") {
      i += 2;
      list([...scope, ++scopes], ")");
      return { unknown: true };
    }
    if (next === "{") {
      const end = src.indexOf("}", i);
      const body = src.slice(i + 2, end < 0 ? src.length : end);
      i = end < 0 ? src.length : end + 1;
      return /^[A-Za-z_]\w*$/.test(body) ? { name: body } : { unknown: true };
    }
    const m = /^[A-Za-z_]\w*/.exec(src.slice(i + 1, i + 200));
    if (m) {
      i += 1 + m[0].length;
      return { name: m[0] };
    }
    i += 1;
    if (/[?!$#@*0-9-]/.test(src[i] || "")) {
      i += 1;
      return { unknown: true };
    }
    return { lit: "$" };
  }

  function readBacktick(scope) {
    const end = src.indexOf("`", i + 1);
    const body = src.slice(i + 1, end < 0 ? src.length : end);
    i = end < 0 ? src.length : end + 1;
    const inner = [...scope, ++scopes];
    for (const c of parse(body)) out.push({ ...c, scope: inner, chain: ++chain });
    return { unknown: true };
  }

  /** Reads one word into parts: { lit, quoted } | { name } | { unknown }. */
  function word(scope) {
    const parts = [];
    while (i < src.length) {
      const c = src[i];
      if (/[\s;&|()<>]/.test(c)) break;
      if (c === "\\") {
        if (src[i + 1] !== "\n") parts.push({ lit: src[i + 1] || "", quoted: true });
        i += 2;
      } else if (c === "'" || (c === "$" && src[i + 1] === "'")) {
        const from = c === "'" ? i + 1 : i + 2;
        const end = src.indexOf("'", from);
        if (end < 0) throw new Error("unterminated quote");
        parts.push({ lit: src.slice(from, end), quoted: true });
        i = end + 1;
      } else if (c === '"') {
        i += 1;
        let lit = "";
        while (i < src.length && src[i] !== '"') {
          if (src[i] === "\\") {
            if (src[i + 1] !== "\n") lit += /["\\$`]/.test(src[i + 1]) ? src[i + 1] : src.slice(i, i + 2);
            i += 2;
          } else if (src[i] === "$" || src[i] === "`") {
            parts.push({ lit, quoted: true });
            lit = "";
            parts.push(src[i] === "$" ? readDollar(scope) : readBacktick(scope));
          } else {
            lit += src[i++];
          }
        }
        if (i >= src.length) throw new Error("unterminated quote");
        i += 1;
        parts.push({ lit, quoted: true });
      } else if (c === "$") {
        parts.push(readDollar(scope));
      } else if (c === "`") {
        parts.push(readBacktick(scope));
      } else {
        parts.push({ lit: c });
        i += 1;
      }
    }
    return parts;
  }

  function list(scope, close) {
    let words = [];
    const pending = [];
    const flush = (newChain) => {
      if (words.length) out.push({ words, scope, chain });
      words = [];
      if (newChain) chain += 1;
    };
    while (i < src.length) {
      const c = src[i];
      if (c === "\n") {
        i += 1;
        flush(true);
        skipHeredocs(pending);
      } else if (/\s/.test(c)) {
        i += 1;
      } else if (c === "#") {
        while (i < src.length && src[i] !== "\n") i += 1;
      } else if (c === ")") {
        i += 1;
        flush(true);
        if (close === ")") return;
      } else if (c === "(") {
        i += 1;
        flush(false);
        list([...scope, ++scopes], ")");
      } else if (c === "&" && src[i + 1] === "&") {
        i += 2;
        flush(false);
      } else if (c === "&" && src[i + 1] === ">") {
        i += 1; // `&>file`: handled as a redirect next
      } else if (c === ";" || c === "&" || c === "|") {
        i += 1;
        flush(true);
      } else if (c === "<" || c === ">") {
        const heredoc = /^<<(-?)(?!<)[ \t]*/.exec(src.slice(i, i + 40));
        if (heredoc) {
          i += heredoc[0].length;
          const delim = word(scope).map((p) => p.lit ?? (p.name ? `$${p.name}` : "")).join("");
          pending.push({ delim, dash: heredoc[1] === "-" });
          continue;
        }
        if (src[i + 1] === "(") {
          i += 2; // process substitution
          list([...scope, ++scopes], ")");
          continue;
        }
        // Redirect: drop the operator, its target and a leading fd number.
        const last = words[words.length - 1];
        if (last && /\d/.test(src[i - 1]) && last.length === 1 && /^\d$/.test(last[0].lit || "")) words.pop();
        while (/[<>&|]/.test(src[i] || "")) i += 1;
        while (/[ \t]/.test(src[i] || "")) i += 1;
        word(scope);
      } else {
        const before = i;
        const parts = word(scope);
        if (i === before) i += 1; // never loop in place
        if (parts.length) words.push(parts);
      }
    }
    flush(true);
  }

  list([], null);
  return out;
}

// ------------------------------------------------------------ git command match

const KEYWORDS = new Set(["if", "then", "elif", "else", "do", "while", "until", "!", "{", "}", "time", "fi", "done", "esac"]);
const WRAPPERS = new Set(["command", "builtin", "exec", "nohup", "noglob", "sudo", "env"]);

/** Text of a word, or null if it can't be known. Expands ~, $HOME and known variables. */
function textOf(parts, vars) {
  let s = "";
  for (let k = 0; k < parts.length; k++) {
    const p = parts[k];
    if (p.unknown) return null;
    if (p.name !== undefined) {
      const v = vars.has(p.name) ? vars.get(p.name) : process.env[p.name];
      if (typeof v !== "string") return null;
      s += v;
    } else if (k === 0 && p.lit === "~" && !p.quoted && (parts.length === 1 || parts[1].lit === "/")) {
      s += os.homedir();
    } else {
      s += p.lit;
    }
  }
  return s;
}

const isWholeTree = (a) => a === "." || a === "./" || a === ":/";

/** Which destructive form is this? `args` follow the git subcommand. */
function classify(sub, args) {
  const dd = args.indexOf("--");
  const opts = (dd < 0 ? args : args.slice(0, dd)).filter((a) => a && a.startsWith("-"));
  const plain = (dd < 0 ? args : args.slice(0, dd)).filter((a) => a === null || !a.startsWith("-"));
  const after = dd < 0 ? [] : args.slice(dd + 1);
  const has = (long, short) =>
    opts.some((o) => o === long || (short && /^-[A-Za-z]+$/.test(o) && o.includes(short)));

  if (sub === "reset") return opts.includes("--hard") ? { op: "git reset --hard", risk: "tracked" } : null;

  if (sub === "clean") {
    if (!has("--force", "f") || has("--dry-run", "n")) return null;
    return { op: "git clean -f", risk: "clean", cleanArgs: args };
  }
  if (sub === "checkout") {
    if (has("--patch", "p")) return null;
    const spec = [...after, ...(dd < 0 ? plain : [])].find((a) => a && isWholeTree(a));
    if (!spec) return null;
    const fromRef = plain.some((a) => a === null || !isWholeTree(a));
    return { op: `git checkout -- ${spec}`, risk: fromRef ? "tracked" : "unstaged", spec };
  }
  if (sub === "restore") {
    if (has("--patch", "p")) return null;
    const spec = [...after, ...plain].find((a) => a && isWholeTree(a));
    if (!spec) return null;
    const staged = has("--staged", "S");
    if (staged && !has("--worktree", "W")) return null; // unstages only; files keep their content
    return { op: `git restore ${spec}`, risk: staged ? "tracked" : "unstaged", spec };
  }
  return null;
}

/** Splits `git <global options> <sub> <args>`. `dirs` are the -C values in order. */
function splitGit(args) {
  const dirs = [];
  let odd = null;
  let k = 0;
  for (; k < args.length; k++) {
    const a = args[k];
    if (a === null) return { dirs, odd: "unknown git option", sub: null, rest: [] };
    if (a === "-C") dirs.push(args[++k] ?? null);
    else if (a === "-c" || a === "--namespace" || a === "--config-env") k += 1;
    else if (a === "--git-dir" || a === "--work-tree") { odd = a; k += 1; }
    else if (/^--(?:git-dir|work-tree)=/.test(a)) odd = a.split("=")[0];
    else if (!a.startsWith("-")) break;
  }
  return { dirs, odd, sub: args[k], rest: args.slice(k + 1) };
}

/** `git stash` forms that put every change away. Returns null | { untracked }. */
function stashesAll(sub, args) {
  if (sub !== "stash") return null;
  const a = args[0] === "push" || args[0] === "save" ? args.slice(1) : args;
  if (a.some((x) => x === null)) return null;
  for (let k = 0; k < a.length; k++) {
    if (a[k] === "-m" || a[k] === "--message") k += 1;
    else if (!a[k].startsWith("-") && args[0] !== "save") return null; // pathspec, pop, drop, list…
    else if (/^(?:-p|--patch|-S|--staged|--|--pathspec-from-file.*)$/.test(a[k])) return null;
  }
  return { untracked: a.some((x) => /^(?:-u|-a|--include-untracked|--all)$/.test(x)) };
}

/**
 * Finds every destructive git command. Returns
 *   [{ op, risk, dir, unresolved, spec, cleanArgs }]
 * `dir` is where git would run, or null with the reason in `unresolved`.
 */
function detect(cmd, cwd) {
  if (typeof cmd !== "string" || !PREFILTER_RE.test(cmd)) return [];
  const found = [];
  const dirs = new Map([["", cwd || null]]); // subshell scope -> current folder
  const vars = new Map();
  const stashes = []; // { dir, chain, untracked }

  const dirFor = (scope) => {
    for (let n = scope.length; n >= 0; n--) {
      const key = scope.slice(0, n).join("/");
      if (dirs.has(key)) return dirs.get(key);
    }
    return null;
  };

  for (const { words, scope, chain } of parse(cmd)) {
    let w = words;
    let gitEnv = null;
    for (;;) { // strip keywords, wrappers and VAR=value prefixes
      if (!w.length) break;
      const raw = w[0].map((p) => (p.lit !== undefined && !p.quoted ? p.lit : "\0")).join("");
      const assign = /^([A-Za-z_]\w*)=/.exec(raw);
      if (assign) {
        const name = assign[1];
        const value = textOf(w[0], vars);
        if (name === "GIT_DIR" || name === "GIT_WORK_TREE") gitEnv = name;
        vars.set(name, value === null ? null : value.slice(name.length + 1));
        w = w.slice(1);
      } else if (KEYWORDS.has(raw) || WRAPPERS.has(raw)) {
        w = w.slice(1);
      } else break;
    }
    if (!w.length) continue;

    const args = w.map((p) => textOf(p, vars));
    const name = args[0] === null ? null : path.basename(args[0]);
    const here = dirFor(scope);
    const key = scope.join("/");

    if (name === "for" || name === "read") {
      for (const a of args.slice(1)) if (a) vars.set(a, null);
    } else if (name === "export" || name === "local") {
      for (const a of args.slice(1)) {
        const m = a && /^([A-Za-z_]\w*)=([\s\S]*)$/.exec(a);
        if (m) vars.set(m[1], m[2]);
      }
    } else if (name === "cd" || name === "pushd") {
      const t = w.length === 1 ? os.homedir() : args[args[1] === "--" ? 2 : 1];
      const usable = t && !t.startsWith("-") && (here || path.isAbsolute(t));
      dirs.set(key, usable ? path.resolve(here || "/", t) : null);
    } else if (name === "popd") {
      dirs.set(key, null);
    } else if (/^(?:ba|z)?sh$/.test(name || "") || name === "eval") {
      // `bash -c '…'` runs its string here; `echo '…'` doesn't.
      const c = name === "eval" ? 0 : args.findIndex((a) => a && /^-[a-z]*c$/.test(a));
      const script = c < 0 ? null : args[c + 1];
      if (script) found.push(...detect(script, here));
    } else if (name === "git") {
      const { dirs: cs, odd, sub, rest } = splitGit(args.slice(1));
      let dir = here;
      let unresolved = dir ? null : "current folder unknown";
      for (const d of cs) {
        if (d === null || (!dir && !path.isAbsolute(d))) {
          dir = null;
          unresolved = "-C folder unknown";
          break;
        }
        dir = path.resolve(dir || "/", d);
        unresolved = null;
      }
      if (odd || gitEnv) {
        dir = null;
        unresolved = `${odd || gitEnv} is set`;
      }
      const stash = stashesAll(sub, rest);
      if (stash && dir) stashes.push({ dir, chain, untracked: stash.untracked });
      const hit = sub ? classify(sub, rest) : null;
      if (!hit) continue;
      const saved = stashes.some(
        (s) => s.dir === dir && s.chain === chain && (hit.risk !== "clean" || s.untracked),
      );
      if (!saved) found.push({ ...hit, dir, unresolved });
    }
  }
  return found;
}

// ------------------------------------------------------------------ repo checks

function isUnder(p, root) {
  return p === root || p.startsWith(root.endsWith("/") ? root : `${root}/`);
}

function makeGit(deadline) {
  return (dir, args) =>
    execFileSync("git", ["--no-optional-locks", "-C", dir, ...args], {
      encoding: "utf8",
      timeout: Math.max(1, deadline - Date.now()),
      maxBuffer: 64 * 1024 * 1024,
      stdio: ["ignore", "pipe", "ignore"],
      env: { ...process.env, LC_ALL: "C" },
    });
}

/** Files the command would destroy, relative to the repo root. */
function filesAtRisk(hit, dir, git) {
  if (hit.risk === "clean") {
    // An exclude pattern may hold a glob. A path may not: the shell expands it first.
    const isExclude = (a, k, all) => /^--exclude=|^-[A-Za-z]*e./.test(a) || /^(?:--exclude|-[A-Za-z]*e)$/.test(all[k - 1] || "");
    if (hit.cleanArgs.some((a, k, all) => a === null || (/[*?[]/.test(a) && !isExclude(a, k, all)))) {
      throw new Error("clean arguments unknown");
    }
    // -n wins over -f, so this only lists. -i would prompt, so it is dropped.
    const args = hit.cleanArgs
      .map((a) => (/^-[A-Za-z]+$/.test(a) && !a.startsWith("-e") ? a.replace(/[iq]/g, "") : a))
      .filter((a) => a !== "-" && a !== "--interactive" && a !== "--quiet");
    return git(dir, ["-c", "core.quotePath=false", "clean", "-n", ...args])
      .split("\n")
      .map((l) => /^Would remove (.*)$/.exec(l))
      .filter(Boolean)
      .map((m) => m[1]);
  }
  const args = ["status", "--porcelain=v1", "-z", "--untracked-files=no", "--no-renames", "--ignore-submodules=all"];
  if (hit.spec) args.push("--", hit.spec);
  return git(dir, args)
    .split("\0")
    .filter(Boolean)
    .filter((l) => {
      const index = l[0];
      const tree = l[1];
      const unstaged = tree !== " " && tree !== "D";
      const staged = index !== " " && index !== "D";
      return hit.risk === "unstaged" ? unstaged : unstaged || staged;
    })
    .map((l) => l.slice(3));
}

/** Returns { verdict: "pass" | "block" | "unresolved", why, root, files }. */
function inspect(hit, git) {
  if (!hit.dir) return { verdict: "unresolved", why: hit.unresolved };
  let dir;
  try {
    dir = fs.realpathSync(hit.dir);
  } catch {
    return { verdict: "unresolved", why: "folder does not exist" };
  }
  try {
    const [gitDir, commonDir, top] = git(dir, [
      "rev-parse", "--path-format=absolute", "--git-dir", "--git-common-dir", "--show-toplevel",
    ]).trimEnd().split("\n");
    if (!top) return { verdict: "unresolved", why: "no working tree" };
    const root = fs.realpathSync(top);
    let workspaces = path.join(os.homedir(), ".sonata", "prstar-workspaces");
    try { workspaces = fs.realpathSync(workspaces); } catch { /* not created yet */ }
    if ([workspaces, ...TEMP_ROOTS].some((r) => isUnder(root, r))) return { verdict: "pass", why: "throwaway folder", root };
    if (gitDir !== commonDir) return { verdict: "pass", why: "linked worktree", root };
    const files = filesAtRisk(hit, dir, git);
    return files.length ? { verdict: "block", root, files } : { verdict: "pass", why: "nothing to lose", root };
  } catch (err) {
    const why = err.code === "ETIMEDOUT" ? "git timed out" : err.status ? `git exit ${err.status}` : err.message;
    return { verdict: "unresolved", why };
  }
}

// ------------------------------------------------------------------- hook entry

function reasonFor(hit, { root, files }) {
  const untracked = hit.risk === "clean";
  const n = files.length;
  const what = untracked ? "untracked item" : "file";
  const out = [
    `Bash blocked: \`${hit.op}\` would destroy uncommitted work in ${root}.`,
    "Other sessions may share this checkout, and git keeps no copy of these changes.",
    "",
    `${n} ${what}${n === 1 ? "" : "s"} at risk:`,
    ...files.slice(0, MAX_LISTED).map((f) => `  ${f}`),
  ];
  if (n > MAX_LISTED) out.push(`  …and ${n - MAX_LISTED} more`);
  out.push(
    "",
    "Do one of these first:",
    "  • If the changes are yours, commit them, or stash them with a message:",
    `    git -C '${root}' stash push ${untracked ? "--include-untracked " : ""}-m '<what this is>'`,
    "  • If they aren't yours, or you don't know whose they are, leave them alone",
    "    and ask the owner (the session that dispatched you, or the user).",
    "To work from a clean copy without touching them, use `git worktree add`.",
  );
  return out.join("\n");
}

function log(entry) {
  try {
    const dir = path.join(os.homedir(), ".sonata", "logs");
    fs.mkdirSync(dir, { recursive: true });
    fs.appendFileSync(
      path.join(dir, "git-destroy-guardrail.jsonl"),
      `${JSON.stringify({ at: new Date().toISOString(), ...entry })}\n`,
    );
  } catch { /* a log failure must not affect the command */ }
}

function block(reason) {
  process.stdout.write(
    JSON.stringify({
      decision: "block",
      reason,
      hookSpecificOutput: {
        hookEventName: "PreToolUse",
        permissionDecision: "deny",
        permissionDecisionReason: reason,
      },
    }),
  );
}

function main(raw) {
  const payload = JSON.parse(raw);
  if (payload.tool_name !== "Bash") return;
  const cmd = payload.tool_input && payload.tool_input.command;
  const who = { session: payload.session_id || null, worker: process.env.SONA_WORKER === "1" };
  const git = makeGit(Date.now() + GIT_BUDGET_MS);
  for (const hit of detect(cmd, payload.cwd || process.cwd())) {
    const r = inspect(hit, git);
    if (r.verdict === "unresolved") {
      process.stderr.write(`[git-destroy-guardrail] could not check \`${hit.op}\` (${r.why}); allowing it.\n`);
      log({ kind: "unresolved", op: hit.op, why: r.why, dir: hit.dir, ...who });
    } else if (r.verdict === "block") {
      log({ kind: "block", op: hit.op, root: r.root, files: r.files.length, ...who });
      return block(reasonFor(hit, r));
    }
  }
}

module.exports = { detect, inspect, parse };

if (require.main === module) {
  let raw = "";
  process.stdin.setEncoding("utf8");
  process.stdin.on("data", (c) => (raw += c));
  process.stdin.on("end", () => {
    try {
      main(raw);
    } catch (err) {
      const why = err && err.message ? err.message : String(err);
      process.stderr.write(`[git-destroy-guardrail] internal error, allowing the command: ${why}\n`);
      log({ kind: "unresolved", op: null, why: `internal error: ${why}` });
    }
  });
}
