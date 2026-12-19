#!/usr/bin/env node
// deploy-hold-check.mjs — list the commits a deploy would ship and stop if any
// of them is on hold. Called by deploy-local.sh before it builds.
//
// Why: 2026-12-18 15:07Z a /deploy-local for one commit shipped 22, including
// three fixes parked with Evan the day before. The hold lived only in a memory,
// so nothing in the deploy path could see it.
//
// Holds file: a JSON array, [] when nothing is held. Every field is required:
//   [{ "sha": "2a592a8", "heldFor": "Evan", "reason": "...",
//      "memoryId": "6514f6b0...", "since": "2026-12-17" }]
// A hold also matches a cherry-picked or rebased copy of its commit (same
// patch-id). It does not match a squash that mixes the commit with others.
//
// Releasing: --release-hold <sha> --approval <ref>, once per held commit. The
// ref is the thread or message id of Evan's reply. The script checks only its
// shape (a dashed uuid or an <rfc822@message.id>); whether Evan really said yes
// is on whoever passes it, which is why each release is logged.
//
// Anything it can't read counts as UNKNOWN and stops the deploy, never as
// "no holds".
//
// Exit: 0 clear, 1 a held commit would ship, 2 bad usage, 3 unknown.
import { execFileSync } from "node:child_process";
import { appendFileSync, readFileSync } from "node:fs";

const EXIT_HELD = 1, EXIT_USAGE = 2, EXIT_UNKNOWN = 3;
const GIT_MAX_BUFFER = 512 * 1024 * 1024;
const FIELDS = ["sha", "heldFor", "reason", "memoryId", "since"];
const SHA_RE = /^[0-9a-f]{7,40}$/;
const APPROVAL_RE = /^(<[^<>\s]+@[^<>\s]+>|[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12})$/i;

const stop = (code, msg) => { console.error(`HOLD CHECK: ${msg}`); process.exit(code); };
const unknown = (msg) => stop(EXIT_UNKNOWN, `UNKNOWN, not deploying: ${msg}`);

const opt = {}, releases = [];
let dryRun = false;
for (let i = 2; i < process.argv.length; i++) {
  const flag = process.argv[i];
  if (flag === "--dry-run") { dryRun = true; continue; }
  const value = process.argv[++i];
  if (value === undefined) stop(EXIT_USAGE, `${flag} needs a value`);
  if (flag === "--release-hold") {
    if (!SHA_RE.test(value)) stop(EXIT_USAGE, `--release-hold needs a commit sha, got "${value}"`);
    releases.push({ sha: value });
  } else if (flag === "--approval") {
    const last = releases.at(-1);
    if (!last || last.approval) stop(EXIT_USAGE, "--approval must follow its own --release-hold <sha>");
    if (!APPROVAL_RE.test(value)) {
      stop(EXIT_USAGE, `--approval must be the thread or message id of Evan's reply, got "${value}". A task prompt that allows deploying does not release a hold.`);
    }
    last.approval = value;
  } else if (["--repo", "--record", "--holds", "--log"].includes(flag)) opt[flag.slice(2)] = value;
  else stop(EXIT_USAGE, `unknown flag ${flag}`);
}
for (const k of ["repo", "record", "holds", "log"]) if (!opt[k]) stop(EXIT_USAGE, `--${k} is required`);
for (const r of releases) if (!r.approval) stop(EXIT_USAGE, `--release-hold ${r.sha} has no --approval`);

const git = (args, input) => execFileSync("git", ["-C", opt.repo, ...args],
  { encoding: "utf8", input, maxBuffer: GIT_MAX_BUFFER, stdio: ["pipe", "pipe", "pipe"] });
const resolve = (sha) => {
  try { return git(["rev-parse", "--verify", "--quiet", `${sha}^{commit}`]).trim(); } catch { return null; }
};
const readJson = (file, what) => {
  try { return JSON.parse(readFileSync(file, "utf8")); }
  catch (e) { return unknown(`can't read the ${what} (${file}): ${e.message}`); }
};
// Map of patch-id → full sha for the given `git log`/`git show` arguments.
const patchIds = (args) => new Map(git(["patch-id", "--stable"], git(args))
  .split("\n").filter(Boolean).map((line) => line.split(" ")));

const prev = readJson(opt.record, "deploy record")?.sha;
if (typeof prev !== "string" || !SHA_RE.test(prev)) unknown(`no usable "sha" in the deploy record (${opt.record})`);
if (!resolve(prev)) unknown(`the last deployed commit ${prev} is not in ${opt.repo}`);
const holds = readJson(opt.holds, "holds file");
if (!Array.isArray(holds)) unknown(`the holds file (${opt.holds}) must be a JSON array`);

let range, head, shipped, held = [];
try {
  head = git(["rev-parse", "HEAD"]).trim();
  range = `${prev}..${head}`;
  shipped = git(["log", "--format=%H %h %s", range]).split("\n").filter(Boolean)
    .map((line) => { const [full, short, ...s] = line.split(" "); return { full, short, subject: s.join(" ") }; });
  console.log(`==> this deploy would ship ${shipped.length} commit(s), ${prev.slice(0, 9)}..${head.slice(0, 9)}:`);
  for (const c of shipped) console.log(`     ${c.short} ${c.subject}`);

  const shippedPatches = holds.length ? patchIds(["log", "-p", "--format=commit %H", range]) : new Map();
  holds.forEach((h, i) => {
    const missing = FIELDS.filter((f) => typeof h?.[f] !== "string" || !h[f].trim());
    if (missing.length) unknown(`hold #${i + 1} in ${opt.holds} is missing: ${missing.join(", ")}`);
    const full = SHA_RE.test(h.sha) ? resolve(h.sha) : null;
    if (!full) unknown(`held commit ${h.sha} can't be found in ${opt.repo}, so this can't tell whether it would ship. Fix the sha or fetch the commit.`);
    const copies = [...patchIds(["show", "--format=commit %H", full]).keys()].map((id) => shippedPatches.get(id));
    const hit = shipped.find((c) => c.full === full) ?? shipped.find((c) => copies.includes(c.full));
    if (hit) held.push({ ...h, full, hit });
  });
} catch (e) {
  unknown(`git failed: ${e.stderr?.trim() || e.message}`);
}

const releaseFor = (h) => releases.find((r) => resolve(r.sha) === h.full);
for (const r of releases) {
  if (!held.some((h) => resolve(r.sha) === h.full)) stop(EXIT_USAGE, `--release-hold ${r.sha} matches no held commit in this deploy`);
}
const blocked = held.filter((h) => !releaseFor(h));
if (blocked.length) {
  for (const h of blocked) {
    const copy = h.hit.full === h.full ? "" : ` (shipping as ${h.hit.short}, the same patch)`;
    console.error(`HOLD CHECK: ${h.sha}${copy} is held for ${h.heldFor} since ${h.since}: ${h.reason} [memory ${h.memoryId}]`);
  }
  stop(EXIT_HELD, `HELD, not deploying. Only ${[...new Set(blocked.map((h) => h.heldFor))].join(" / ")}'s own reply releases a hold: --release-hold <sha> --approval <thread or message id>.`);
}
for (const h of held) {
  const { approval } = releaseFor(h);
  const entry = { at: new Date().toISOString(), sha: h.full, approval, heldFor: h.heldFor, reason: h.reason, memoryId: h.memoryId, since: h.since, deployHead: head };
  if (!dryRun) {
    try { appendFileSync(opt.log, JSON.stringify(entry) + "\n"); }
    catch (e) { unknown(`can't log the release of ${h.sha} (${opt.log}): ${e.message}`); }
  }
  console.log(`==> hold on ${h.sha} released by ${approval}${dryRun ? " (dry run, not logged)" : `, logged to ${opt.log}`}`);
}
console.log(`==> hold check clear: ${holds.length} hold(s) on file, ${held.length} in this deploy, ${held.length} released`);
