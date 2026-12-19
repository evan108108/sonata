#!/usr/bin/env node
// Verification harness for pre-tool-use-git-destroy-guardrail.js.
//
// Every case spawns the hook with a PreToolUse payload against real git repos,
// and most run with a bare environment (PATH and HOME only), because Sonata has
// launched workers with no SHELL before. No destructive command is ever run:
// the hook only reads the command text.
//
// The fixture lives under the real home folder, not the temp folder, because
// temp folders are always allowed and would make every block case pass.
//
// Run: node pre-tool-use-git-destroy-guardrail.test.js   (exit 0 = all pass)
// HOOK=<path> runs the same cases against another copy (used for the control).

"use strict";
const { spawn, execFileSync } = require("node:child_process");
const fs = require("node:fs");
const os = require("node:os");
const path = require("node:path");

const HOOK = process.env.HOOK || path.join(__dirname, "pre-tool-use-git-destroy-guardrail.js");
const BASE = path.join(os.homedir(), ".cache");
fs.mkdirSync(BASE, { recursive: true });
const HOME = fs.realpathSync(fs.mkdtempSync(path.join(BASE, "git-destroy-guardrail-test-")));
const TMP = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), "git-destroy-guardrail-test-")));
process.on("exit", () => {
  fs.rmSync(HOME, { recursive: true, force: true });
  fs.rmSync(TMP, { recursive: true, force: true });
});

const git = (dir, ...args) =>
  execFileSync("git", ["-C", dir, "-c", "user.name=t", "-c", "user.email=t@example.com", ...args], {
    encoding: "utf8",
    stdio: ["ignore", "pipe", "pipe"],
  });
const write = (dir, file, text) => {
  fs.mkdirSync(path.dirname(path.join(dir, file)), { recursive: true });
  fs.writeFileSync(path.join(dir, file), text);
};
function repo(dir) {
  fs.mkdirSync(dir, { recursive: true });
  git(dir, "init", "-q", "-b", "main");
  write(dir, "a.txt", "one\n");
  write(dir, "sub/b.txt", "one\n");
  write(dir, ".gitignore", "*.log\n");
  git(dir, "add", "a.txt", "sub/b.txt", ".gitignore");
  git(dir, "commit", "-q", "-m", "init");
  return dir;
}

const dirty = repo(path.join(HOME, "dirty")); // a.txt modified, nothing untracked
write(dirty, "a.txt", "two\n");
const clean = repo(path.join(HOME, "clean"));
const staged = repo(path.join(HOME, "staged")); // a.txt modified and staged
write(staged, "a.txt", "two\n");
git(staged, "add", "a.txt");
const untracked = repo(path.join(HOME, "untracked")); // only new.txt and x.log
write(untracked, "new.txt", "new\n");
write(untracked, "x.log", "ignored\n");
const deleted = repo(path.join(HOME, "deleted"));
fs.rmSync(path.join(deleted, "a.txt"));
const many = repo(path.join(HOME, "many"));
for (let n = 0; n < 12; n++) write(many, `n${n}.txt`, "x\n");
const prstar = repo(path.join(HOME, ".sonata/prstar-workspaces/o/r/pr-1"));
write(prstar, "a.txt", "two\n");
const linked = path.join(HOME, "linked");
git(clean, "worktree", "add", "-q", "-b", "wt", linked);
write(linked, "a.txt", "two\n");
const temp = repo(path.join(TMP, "temp"));
write(temp, "a.txt", "two\n");

function runHook(command, cwd, { env = {}, tool = "Bash" } = {}) {
  return new Promise((resolve, reject) => {
    const child = spawn(process.execPath, [HOOK], { env: { PATH: process.env.PATH, HOME, ...env } });
    let stdout = "";
    let stderr = "";
    child.stdout.on("data", (c) => (stdout += c));
    child.stderr.on("data", (c) => (stderr += c));
    child.on("error", reject);
    child.on("close", (code) => resolve({ code, stdout, stderr }));
    child.stdin.end(JSON.stringify({ session_id: "test", cwd, tool_name: tool, tool_input: { command } }));
  });
}
const TESTS = [];
const test = (name, fn) => TESTS.push({ name, fn });
function assert(cond, msg) { if (!cond) throw new Error(msg); }

const blocks = (label, command, cwd, listed) =>
  test(`blocks: ${label}`, async () => {
    const r = await runHook(command, cwd);
    assert(r.code === 0 && r.stdout, `expected a deny, got nothing (stderr: ${r.stderr})`);
    const d = JSON.parse(r.stdout);
    assert(d.hookSpecificOutput.permissionDecision === "deny", "not deny");
    if (listed) assert(d.reason.includes(`\n  ${listed}`), `reason does not list ${listed}: ${d.reason}`);
  });
const passes = (label, command, cwd) =>
  test(`passes: ${label}`, async () => {
    const r = await runHook(command, cwd);
    assert(r.code === 0 && r.stdout === "", `unexpected block: ${r.stdout}`);
    assert(r.stderr === "", `passed, but only because it wasn't checked: ${r.stderr}`);
  });
const unresolved = (label, command, cwd) =>
  test(`lets through and logs: ${label}`, async () => {
    const r = await runHook(command, cwd);
    assert(r.code === 0 && r.stdout === "", `unexpected block: ${r.stdout}`);
    assert(/could not check/.test(r.stderr), `not logged: ${r.stderr}`);
  });

// The four commands on a shared checkout with work in it.
blocks("reset --hard, dirty", "git reset --hard", dirty, "a.txt");
blocks("reset --hard to a ref", "git fetch; git reset --hard origin/main", dirty, "a.txt");
blocks("reset --hard, staged only", "git reset --hard HEAD", staged, "a.txt");
blocks("checkout -- .", "git checkout -- .", dirty, "a.txt");
blocks("checkout .", "git checkout .", dirty, "a.txt");
blocks("checkout HEAD -- . with staged work", "git checkout HEAD -- .", staged, "a.txt");
blocks("restore .", "git restore .", dirty, "a.txt");
blocks("restore --staged --worktree .", "git restore --staged --worktree .", staged, "a.txt");
blocks("clean -fd", "git clean -fd", untracked, "new.txt");
blocks("clean --force", "git clean --force", untracked, "new.txt");
blocks("clean -fdX, ignored file", "git clean -fdX", untracked, "x.log");
blocks("clean -f with an exclude glob that spares nothing", "git clean -f -e '*.zip'", untracked, "new.txt");

// Finding the repo.
blocks("git -C", `git -C ${dirty} reset --hard`, HOME);
blocks("git -C, quoted", `git -C "${dirty}" reset --hard`, HOME);
blocks("git -C, relative", "git -C dirty reset --hard", HOME);
blocks("cd && git", `cd ${dirty} && git reset --hard`, clean);
blocks("cd on its own line", `cd ${dirty}\ngit reset --hard 2>&1 | tail -1`, clean);
blocks("cd with ~", "cd ~/dirty && git reset --hard", clean);
blocks("variable set in the command", `R=${dirty}; cd "$R" && git reset --hard`, clean);
blocks("subshell", `(cd ${dirty} && git reset --hard)`, clean);
blocks("command substitution", `out=$(git -C ${dirty} reset --hard 2>&1); echo "$out"`, clean);
blocks("bash -c", `bash -c 'cd ${dirty} && git reset --hard'`, clean);
blocks("in an if", "if true; then git reset --hard; fi", dirty);
blocks("from a subfolder", "git reset --hard", path.join(dirty, "sub"));
blocks("second command in the line", `git -C ${clean} reset --hard && git -C ${dirty} reset --hard`, HOME);
passes("cd inside a subshell does not leak out", `(cd ${dirty} && ls); git reset --hard`, clean);
passes("cd away from the dirty repo", `cd ${clean} && git reset --hard`, dirty);

// Nothing to lose.
passes("reset --hard, clean tree", "git reset --hard", clean);
passes("clean -fd, nothing untracked", "git clean -fd", clean);
passes("clean -fd ignores modified tracked files", "git clean -fd", dirty);
passes("clean -f leaves ignored files alone", "rm new.txt; git clean -f -e new.txt", untracked);
passes("reset --hard leaves untracked files alone", "git reset --hard", untracked);
passes("checkout -- . keeps staged work", "git checkout -- .", staged);
passes("checkout -- . brings deleted files back", "git checkout -- .", deleted);
passes("checkout -- . in a folder with no changes", "git checkout -- .", path.join(dirty, "sub"));
passes("stash, then reset", "git stash && git reset --hard", dirty);
passes("stash -u, then clean", "git stash push -u -m wip && git clean -fd", untracked);
blocks("stash, then reset even if the stash failed", "git stash; git reset --hard", dirty);
blocks("stash without -u, then clean", "git stash && git clean -fd", untracked);
blocks("stash pop, then reset", "git stash pop && git reset --hard", dirty);

// Throwaway places.
passes("prstar workspace", "git reset --hard", prstar);
passes("linked worktree", "git reset --hard", linked);
passes("temp folder", "git reset --hard", temp);

// Commands that only look like it.
passes("reset --soft", "git reset --soft HEAD~1", dirty);
passes("plain reset", "git reset", dirty);
passes("restore --staged .", "git restore --staged .", dirty);
passes("checkout a branch", "git checkout main", dirty);
passes("checkout one file", "git checkout -- sub/b.txt", dirty);
passes("clean -n", "git clean -nfd", untracked);
passes("quoted string", 'echo "then run git reset --hard"', dirty);
passes("grep for it", "git log | grep 'git reset --hard'", dirty);
passes("commit message", 'git commit -m "undo git reset --hard && git clean -fd"', dirty);
passes("commit message in a heredoc",
  `git commit -m "$(cat <<'MSG'\nDon't lose work\n\ngit reset --hard\ngit clean -fd\nMSG\n)"`, dirty);
passes("heredoc file", "cat > n.md <<'MD'\ngit reset --hard\nMD", dirty);
passes("comment", "git status # not git reset --hard", dirty);
passes("over ssh, on another machine", "ssh host 'cd repo && git reset --hard'", dirty);

// Never block on a guess.
unresolved("unknown variable", 'cd "$NOT_SET_ANYWHERE" && git reset --hard', dirty);
unresolved("folder from a command", `D=$(echo ${dirty}); git -C "$D" reset --hard`, dirty);
unresolved("missing folder", "cd nope && git reset --hard", dirty);
unresolved("not a git repo", "git reset --hard", HOME);
unresolved("--git-dir", `git --git-dir=${dirty}/.git reset --hard`, dirty);

// The hook itself.
test("message lists 10 files, then counts the rest", async () => {
  const { reason } = JSON.parse((await runHook("git clean -f", many)).stdout);
  assert((reason.match(/^ {2}n\d+\.txt$/gm) || []).length === 10, reason);
  assert(reason.includes("12 untracked items") && reason.includes("and 2 more"), reason);
  assert(/stash push --include-untracked/.test(reason) && /ask the owner/.test(reason), reason);
});
test("worker environment without SHELL blocks", async () => {
  const r = await runHook("git reset --hard", dirty, { env: { SONA_WORKER: "1" } });
  assert(r.stdout !== "", "expected a deny");
});
test("blocks and misses are written to the log, without the command", async () => {
  const file = path.join(HOME, ".sonata/logs/git-destroy-guardrail.jsonl");
  fs.rmSync(file, { force: true });
  await runHook("TOKEN=hunter2 git reset --hard", dirty);
  await runHook("cd nope && git reset --hard", dirty);
  const text = fs.readFileSync(file, "utf8");
  const kinds = text.trim().split("\n").map((l) => JSON.parse(l).kind);
  assert(kinds.join() === "block,unresolved", `kinds ${kinds}`);
  assert(!text.includes("hunter2"), "command text was logged");
});
test("other tools pass", async () => {
  assert((await runHook("git reset --hard", dirty, { tool: "Read" })).stdout === "", "should pass");
});
test("garbage stdin fails open", async () => {
  const child = spawn(process.execPath, [HOOK], { env: { PATH: process.env.PATH, HOME } });
  let out = "";
  child.stdout.on("data", (c) => (out += c));
  const code = await new Promise((res) => { child.on("close", res); child.stdin.end("not json"); });
  assert(code === 0 && out === "", "should fail open");
});
test("the hook changed nothing in the fixtures", async () => {
  assert(fs.readFileSync(path.join(dirty, "a.txt"), "utf8") === "two\n", "dirty changed");
  assert(fs.existsSync(path.join(untracked, "new.txt")), "untracked changed");
});

(async () => {
  let failed = 0;
  for (const t of TESTS) {
    try { await t.fn(); console.log(`ok   ${t.name}`); }
    catch (e) { failed++; console.log(`FAIL ${t.name}: ${e.message}`); }
  }
  console.log(`${TESTS.length - failed}/${TESTS.length} passed`);
  process.exit(failed ? 1 : 0);
})();
