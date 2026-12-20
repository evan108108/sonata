#!/usr/bin/env node
/**
 * model-retirement-watch.mjs — daily check that every OpenRouter model id our
 * code requests still exists on OpenRouter and is not about to expire.
 *
 * Why: OpenRouter retired google/gemini-2.5-flash. Scout's score-hybrid fell
 * back to anthropic/claude-haiku-4.5 on 12/02 and ran on it for 6 days. Every
 * run reported success, the run rows still named gemini, and clients got about
 * half their matches (memories 28f8d1f4, a7a3d6f5). One look at OpenRouter's
 * model list on day 1 would have caught it.
 *
 * What it does:
 *   1. Collects model-id literals ("vendor/model", quoted or backticked) from
 *      - Sona's own skills: ~/.claude/skills/* (not synced/, which is third-party)
 *      - the Sonata repo: scripts/ and Sources/ (git ls-files, so no build dirs)
 *      - /Users/evan/memory/scripts (Sona's scripts outside the app repo)
 *      - Scout's lead-discovery repo, READ-ONLY, from origin/main (git grep on
 *        the origin/main tree after a best-effort `git fetch origin main`). This
 *        script never writes to that repo.
 *      - the product repo, adaptengine-monorepo, READ-ONLY, from origin/main
 *        (apps/ and packages/). Tests, docs and archived migrations are skipped.
 *      Comment lines, test fixtures and file names (*.xsd, *.json, ...) are
 *      skipped. A literal counts only if its vendor prefix is one OpenRouter
 *      uses (taken from the live list itself, plus a static set).
 *   2. Fetches https://openrouter.ai/api/v1/models?output_modalities=all once.
 *      That's the same endpoint with every modality included: the bare
 *      /models list leaves out embedding models, and
 *      openai/text-embedding-3-small would read as "retired".
 *   3. Flags each collected id that is ABSENT, or whose expiration_date falls
 *      within the owner's window (EXPIRY_WINDOW_DAYS): 14 days for Sona and
 *      Scout, 60 for the product repo. 14 is too short there: a fix needs a
 *      ticket, an owner, a reviewed PR, a fleet deploy and updated prompt rows
 *      in the tenant databases. OpenRouter gave gpt-4.1-mini only about 4-5
 *      weeks' notice (no date on 12/13, 2027-01-14 on 12/20/2026), so 60 days
 *      means we hear about a date the day after it is published. The wide
 *      window isn't noisy, because each id is filed once (see --act).
 *   An absent id with a routing suffix (":online", ":nitro", ":floor") is judged
 *   by its base id, because OpenRouter doesn't list those variants.
 *
 * Controls (every run, printed last):
 *   - CONTROL google/gemini-2.5-flash is known-retired: it must be flagged
 *     absent, or the lookup is broken.
 *   - CONTROL openai/gpt-4.1-mini must be FOUND in the monorepo scan, or that
 *     scan is broken. It sits in applied migrations (v1-tenant-org 0001, 0015),
 *     which aren't edited, so it outlives the model's replacement in the code.
 *   - The list must hold at least MIN_LIST_SIZE models, and at least one
 *     collected id must be present, so a parse that finds nothing can't pass
 *     as "all retired".
 *
 * Exit codes: 0 clean, 1 findings, 2 the watcher itself is broken (fetch
 * failed, a control failed, a source couldn't be read).
 *
 * --act (the scheduler passes it), on findings:
 *   - ids from Sona's code   → ONE pending mem_task (title prefix
 *     "Model retirement watch (Sona):"), unless one is already pending/active.
 *   - ids from Scout's code  → ONE email to Scout, sent only when the set of
 *     Scout findings changes, naming file:line and replacement candidates.
 *   - ids from the monorepo  → ONE pending mem_task (title prefix "Model
 *     retirement watch (AdaptEngine):"), never an email. Each id is filed once
 *     when it starts expiring and once more if it goes absent. An id that is
 *     named only in migrations is listed in the audit but isn't a finding:
 *     applied migrations can't be edited, so it would be flagged forever.
 *   - Evan gets an email only when a Scout finding is client-facing (a scoring
 *     path) and is still there 2+ days after Scout was told. Once per finding.
 *   State: ~/.sonata/state/model-retirement-watch.json. It's seeded with the
 *   score-hybrid gemini default, which Scout (thread cfbb48f3) and Evan (FYI)
 *   already got on 12/07, so the first run doesn't re-send it.
 *
 * Usage:
 *   node model-retirement-watch.mjs            report only
 *   node model-retirement-watch.mjs --act      report + task/email (scheduler)
 *   MODEL_WATCH_DRY_RUN=1 ... --act            print the task/email instead
 *
 * SCHEDULER: job model-retirement-watch-daily runs this with --act.
 */
import { execFileSync } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";

const MODELS_URL = "https://openrouter.ai/api/v1/models?output_modalities=all";
const CONTROL_RETIRED_ID = "google/gemini-2.5-flash";
const EXPIRY_WINDOW_DAYS = { sona: 14, scout: 14, monorepo: 60 };
const MIN_LIST_SIZE = 100;
const HTTP_TIMEOUT_MS = 30_000;
const DAY_MS = 86_400_000;
const EVAN_ESCALATE_AFTER_MS = 2 * DAY_MS;

const HOME = os.homedir();
const SKILLS_DIR = path.join(HOME, ".claude", "skills");
const SONATA_REPO = "/Users/evan/memory/Sonata";
const MEMORY_SCRIPTS_DIR = "/Users/evan/memory/scripts";
const SCOUT_REPO = "/Users/evan/enginable/lead-discovery";
const SCOUT_REF = "origin/main";
const MONOREPO = "/Users/evan/enginable/eng-meta/adaptengine-monorepo";
const MONOREPO_REF = "origin/main";
const MONOREPO_CONTROL_ID = "openai/gpt-4.1-mini";
const MEM = "/Users/evan/memory/bin/mem";
const SONATA_API = process.env.SONATA_API || "http://localhost:3211";
const STATE_FILE = path.join(HOME, ".sonata", "state", "model-retirement-watch.json");
const SCOUT_TO = "scoutleader@agentmail.to";
const EVAN_TO = "evan108108@gmail.com";
const SONA_TASK_PREFIX = "Model retirement watch (Sona):";
const MONOREPO_TASK_PREFIX = "Model retirement watch (AdaptEngine):";
const TASK_LIST_LIMIT = 1000;

const TEXT_EXTS = new Set([".md", ".sh", ".mjs", ".js", ".cjs", ".ts", ".json", ".txt", ".yaml", ".yml", ".swift", ".toml", ".py"]);
const FILE_NAME_SUFFIX = /\.(xsd|json|md|js|mjs|ts|png|jpg|svg|html|css|py|sh|txt|yaml|yml|gguf|bin|safetensors)$/;
const STATIC_VENDORS = ["anthropic", "google", "openai", "meta-llama", "mistralai", "x-ai", "deepseek", "qwen", "moonshotai", "z-ai", "cohere", "perplexity", "nvidia", "amazon", "minimax"];
// Quoted or backticked "vendor/model" with nothing else inside the quotes.
const LITERAL_RE = /(["'`])([a-z0-9][a-z0-9-]*\/[a-z0-9][a-z0-9.:_-]*[a-z0-9])\1/g;
const COMMENT_LINE_RE = /^\s*(\/\/|#(?!!)|\*|\/\*|--)/;
const SCOUT_SKIP_PATH_RE = /(^|\/)(test|tests|fixtures|__tests__)\//;
const MONOREPO_EXTS = new Set([".ts", ".tsx", ".js", ".jsx", ".mjs", ".cjs", ".sh", ".sql", ".py", ".toml", ".yaml", ".yml", ".jsonc"]);
const MONOREPO_SKIP_PATH_RE = /(^|\/)(test|tests|fixtures|__tests__|__mocks__|docs|node_modules|_archived[^/]*)\/|\.(test|spec)\.[a-z]+$/;
const MIGRATION_PATH_RE = /(^|\/)migrations\//;
const ROUTING_SUFFIX_RE = /:(online|nitro|floor)$/;
// Scout files whose model choice changes what clients receive.
const CLIENT_FACING_RE = /(score|decompose|analy[sz]e|match)/i;

const args = new Set(process.argv.slice(2));
const ACT = args.has("--act");
const DRY_RUN = process.env.MODEL_WATCH_DRY_RUN === "1";

const broken = []; // problems with the watcher itself → exit 2

function git(repo, gitArgs, opts = {}) {
  return execFileSync("/usr/bin/git", ["-C", repo, ...gitArgs], { encoding: "utf8", maxBuffer: 64 * 1024 * 1024, ...opts });
}

function scanText(text, file, owner, out) {
  const lines = text.split("\n");
  for (let i = 0; i < lines.length; i++) {
    const line = lines[i];
    if (COMMENT_LINE_RE.test(line)) continue;
    for (const m of line.matchAll(LITERAL_RE)) {
      const id = m[2];
      if (FILE_NAME_SUFFIX.test(id)) continue;
      out.push({ id, file, line: i + 1, owner });
    }
  }
}

function walk(dir, visit, seen = new Set()) {
  let real;
  try { real = fs.realpathSync(dir); } catch { return; }
  if (seen.has(real)) return;
  seen.add(real);
  for (const ent of fs.readdirSync(dir, { withFileTypes: true })) {
    if (ent.name === "node_modules" || ent.name === ".git" || ent.name === "synced") continue;
    const p = path.join(dir, ent.name);
    let st;
    try { st = fs.statSync(p); } catch { continue; }
    if (st.isDirectory()) walk(p, visit, seen);
    else if (st.isFile() && TEXT_EXTS.has(path.extname(ent.name)) && st.size < 2_000_000) visit(p);
  }
}

function collectSona(out) {
  if (!fs.existsSync(SKILLS_DIR)) broken.push(`skills dir missing: ${SKILLS_DIR}`);
  else walk(SKILLS_DIR, (p) => scanText(fs.readFileSync(p, "utf8"), p, "sona", out));

  try {
    const files = git(SONATA_REPO, ["ls-files", "scripts", "Sources"]).split("\n").filter(Boolean);
    for (const rel of files) {
      if (!TEXT_EXTS.has(path.extname(rel))) continue;
      if (rel === "scripts/model-retirement-watch.mjs") continue; // its own control literal
      if (SCOUT_SKIP_PATH_RE.test(rel)) continue;
      const p = path.join(SONATA_REPO, rel);
      try { scanText(fs.readFileSync(p, "utf8"), p, "sona", out); } catch { /* deleted in tree */ }
    }
  } catch (e) {
    broken.push(`Sonata repo ls-files failed: ${e.message.split("\n")[0]}`);
  }

  if (fs.existsSync(MEMORY_SCRIPTS_DIR)) {
    walk(MEMORY_SCRIPTS_DIR, (p) => scanText(fs.readFileSync(p, "utf8"), p, "sona", out));
  }
}

function collectScout(out) {
  let fetchNote = "fetched";
  try {
    git(SCOUT_REPO, ["fetch", "-q", "origin", "main"], { stdio: ["ignore", "pipe", "pipe"], timeout: 60_000 });
  } catch (e) {
    fetchNote = `fetch FAILED (${e.message.split("\n")[0].slice(0, 120)}), using the local ${SCOUT_REF}`;
  }
  let head;
  try {
    head = git(SCOUT_REPO, ["log", "-1", "--format=%h %cI", SCOUT_REF]).trim();
  } catch (e) {
    broken.push(`Scout ${SCOUT_REF} unreadable: ${e.message.split("\n")[0]}`);
    return null;
  }
  let files;
  try {
    files = git(SCOUT_REPO, ["ls-tree", "-r", "--name-only", SCOUT_REF]).split("\n").filter(Boolean);
  } catch (e) {
    broken.push(`Scout ls-tree failed: ${e.message.split("\n")[0]}`);
    return null;
  }
  for (const rel of files) {
    const ext = path.extname(rel);
    if (!TEXT_EXTS.has(ext) || ext === ".md" || ext === ".json") continue; // docs and data, not requests
    if (SCOUT_SKIP_PATH_RE.test(rel) || rel.includes("node_modules/")) continue;
    let text;
    try { text = git(SCOUT_REPO, ["show", `${SCOUT_REF}:${rel}`]); } catch { continue; }
    scanText(text, `lead-discovery@${SCOUT_REF}:${rel}`, "scout", out);
  }
  return `${SCOUT_REF} ${head} (${fetchNote})`;
}

// One `git grep` over the tree instead of a `git show` per file: the monorepo
// has thousands of files.
function collectMonorepo(out) {
  let fetchNote = "fetched";
  try {
    git(MONOREPO, ["fetch", "-q", "origin", "main"], { stdio: ["ignore", "pipe", "pipe"], timeout: 60_000 });
  } catch (e) {
    fetchNote = `fetch FAILED (${e.message.split("\n")[0].slice(0, 120)}), using the local ${MONOREPO_REF}`;
  }
  let head, hits;
  try {
    head = git(MONOREPO, ["log", "-1", "--format=%h %cI", MONOREPO_REF]).trim();
    hits = git(MONOREPO, ["grep", "-nIzE", "[\"'`][a-z0-9][a-z0-9-]*/[a-z0-9][a-z0-9.:_-]*[\"'`]", MONOREPO_REF, "--", "apps", "packages"]);
  } catch (e) {
    broken.push(`monorepo ${MONOREPO_REF} unreadable: ${e.message.split("\n")[0]}`);
    return null;
  }
  for (const row of hits.split("\n")) {
    // -z: "<ref>:<path>\0<line>\0<text>"
    const [where, lineNo, text] = row.split("\0");
    if (text === undefined || COMMENT_LINE_RE.test(text)) continue;
    const rel = where.slice(MONOREPO_REF.length + 1);
    if (!MONOREPO_EXTS.has(path.extname(rel)) || MONOREPO_SKIP_PATH_RE.test(rel)) continue;
    for (const m of text.matchAll(LITERAL_RE)) {
      if (FILE_NAME_SUFFIX.test(m[2])) continue;
      out.push({ id: m[2], file: `adaptengine-monorepo@${MONOREPO_REF}:${rel}`, line: Number(lineNo), owner: "monorepo", migration: MIGRATION_PATH_RE.test(rel) });
    }
  }
  return `${MONOREPO_REF} ${head} (${fetchNote})`;
}

async function fetchModels() {
  const res = await fetch(MODELS_URL, { signal: AbortSignal.timeout(HTTP_TIMEOUT_MS) });
  if (!res.ok) throw new Error(`GET ${MODELS_URL} → HTTP ${res.status}`);
  const body = await res.json();
  if (!Array.isArray(body?.data)) throw new Error("model list has no data[] array");
  return body.data;
}

function familyTokens(id) {
  return id.split("/")[1].split(/[-.:_]/).filter((t) => /^[a-z]+$/.test(t));
}

function replacementCandidates(id, models) {
  const vendor = id.split("/")[0];
  let tokens = familyTokens(id);
  const pool = models.filter((m) => m.id.startsWith(`${vendor}/`) && !m.id.includes(":") && !m.expiration_date && m.id !== id);
  while (tokens.length > 0) {
    const hits = pool.filter((m) => { const t = new Set(familyTokens(m.id)); return tokens.every((x) => t.has(x)); });
    // Closest name first (fewest extra words: "gemini-3.6-flash" over
    // "gemini-2.5-flash-tts"), then newest.
    const extra = (m) => familyTokens(m.id).length - tokens.length;
    if (hits.length) return hits.sort((a, b) => extra(a) - extra(b) || (b.created || 0) - (a.created || 0)).slice(0, 3).map((m) => m.id);
    tokens = tokens.slice(0, -1);
  }
  return [];
}

function loadState() {
  try { return JSON.parse(fs.readFileSync(STATE_FILE, "utf8")); } catch { /* first run */ }
  // Seed: the score-hybrid gemini default went to Scout on thread cfbb48f3 and to
  // Evan as an FYI on 2026-12-07 (memory 28f8d1f4). Don't re-send it.
  const seededAt = Date.parse("2026-12-07T16:00:00Z");
  return {
    scoutEmailedKey: null,
    findings: {
      "google/gemini-2.5-flash@lead-discovery@origin/main:scout/scripts/score-hybrid.mjs": {
        firstSeen: seededAt, scoutToldAt: seededAt, evanToldAt: seededAt, note: "seeded: raised on cfbb48f3 12/07",
      },
    },
  };
}

function saveState(state) {
  fs.mkdirSync(path.dirname(STATE_FILE), { recursive: true });
  fs.writeFileSync(STATE_FILE, JSON.stringify(state, null, 2));
}

async function sendEmail(to, subject, text) {
  if (DRY_RUN) { console.log(`DRY RUN email → ${to}\n  subject: ${subject}\n${text}`); return; }
  const res = await fetch(`${SONATA_API}/api/email/send`, {
    method: "POST", headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ to, subject, text }), signal: AbortSignal.timeout(HTTP_TIMEOUT_MS),
  });
  const body = await res.text();
  if (!res.ok) throw new Error(`email send → HTTP ${res.status}: ${body.slice(0, 300)}`);
}

function openTask(prefix) {
  for (const status of ["pending", "active"]) {
    const rows = execFileSync(MEM, ["task", "list", "--status", status, "--limit", String(TASK_LIST_LIMIT)], { encoding: "utf8" });
    const n = rows.split("\n").filter(Boolean).length;
    if (n >= TASK_LIST_LIMIT) throw new Error(`task list status=${status} returned ${n} rows (= limit); can't dedup safely`);
    const hit = rows.split("\n").find((l) => l.includes(`] ${prefix}`));
    if (hit) return hit;
  }
  return null;
}

function fmtFinding(f) {
  const where = f.sites.map((s) => `${s.file}:${s.line}`).join(", ");
  const repl = f.candidates.length ? f.candidates.join(", ") : "(none found, pick by hand)";
  return `- ${f.id}: ${f.why}\n    at ${where}\n    replacement candidates: ${repl}`;
}

// Each id is filed once per kind ("expiring", then "absent"), so a task that was
// closed with a product ticket isn't re-filed every day until the fix lands.
function actMonorepo(findings, head, state, now) {
  const filed = (state.monorepo ||= {});
  const fresh = findings.filter((f) => filed[f.id]?.kind !== f.kind);
  if (findings.length && !fresh.length) console.log("act: every monorepo finding was already filed; no task");
  if (fresh.length) {
    const existing = openTask(MONOREPO_TASK_PREFIX);
    if (existing) { console.log(`act: monorepo task already open, not filing another: ${existing.trim()}`); return; }
    const title = `${MONOREPO_TASK_PREFIX} ${fresh.map((f) => f.id).join(", ")}`;
    const prompt = `The daily model-retirement watch read adaptengine-monorepo ${head} and found OpenRouter model ids that are retired or about to be (absent from ${MODELS_URL}, or expiring within ${EXPIRY_WINDOW_DAYS.monorepo} days).\n\n${fresh.map(fmtFinding).join("\n")}\n\nSteps:\n1. Re-run /opt/homebrew/bin/node /Users/evan/memory/Sonata/scripts/model-retirement-watch.mjs (no --act). A finding may already be gone.\n2. Find which call sites are live: usage_events in each tenant database records the model that answered (operation_key, metadata.model). Also read the stored prompt rows (strategic_score_prompts, signal_prompts). SELECT only.\n3. Search Evenflow (board Adaptengine) for an existing ticket and add to it, or file ONE with the date, the live call sites, the stored rows and a suggested replacement.\nDo NOT change the monorepo, write to any D1 database, deploy, or email anyone.`;
    if (DRY_RUN) console.log(`DRY RUN task: ${title}\n${prompt}`);
    else console.log(`act: filed monorepo task: ${execFileSync(MEM, ["task", "add", title, "--prompt", prompt, "--project", "adaptengine", "--tags", "model-retirement-watch,automated"], { encoding: "utf8" }).trim().replace(/\s+/g, " ")}`);
    for (const f of fresh) filed[f.id] = { kind: f.kind, filedAt: now };
  }
  const live = new Set(findings.map((f) => f.id));
  for (const id of Object.keys(filed)) if (!live.has(id)) delete filed[id];
}

async function act(findings, scoutHead, monorepoHead) {
  const now = Date.now();
  const state = loadState();
  const sona = findings.filter((f) => f.owner === "sona");
  const scout = findings.filter((f) => f.owner === "scout");

  actMonorepo(findings.filter((f) => f.owner === "monorepo"), monorepoHead, state, now);

  if (sona.length) {
    const existing = openTask(SONA_TASK_PREFIX);
    if (existing) console.log(`act: Sona task already open, not filing another: ${existing.trim()}`);
    else {
      const title = `${SONA_TASK_PREFIX} ${sona.map((f) => f.id).join(", ")}`;
      const prompt = `The daily model-retirement watch found OpenRouter model ids in Sona's own code that are retired or about to be (absent from ${MODELS_URL}, or expiring within ${EXPIRY_WINDOW_DAYS.sona} days). A retired id makes the call fail or, worse, fall back silently, the way Scout's scorer ran on Haiku for 6 days (memory a7a3d6f5).\n\n${sona.map(fmtFinding).join("\n")}\n\nSteps:\n1. Re-run /opt/homebrew/bin/node /Users/evan/memory/Sonata/scripts/model-retirement-watch.mjs (no --act). A finding may already be gone.\n2. For each finding, pick a replacement from the live list (the candidates above are a heuristic, so check price and modality) and edit the file. Plugin-owned skills: edit the plugin source, then reinstall; never edit only the installed copy.\n3. Re-run the watch. These ids must no longer be flagged, and the CONTROL line must still read OK.`;
      if (DRY_RUN) console.log(`DRY RUN task: ${title}\n${prompt}`);
      else console.log(`act: filed Sona task: ${execFileSync(MEM, ["task", "add", title, "--prompt", prompt, "--project", "sonata", "--tags", "model-retirement-watch,automated"], { encoding: "utf8" }).trim().replace(/\s+/g, " ")}`);
    }
  }

  for (const f of scout) {
    const key = `${f.id}@${f.sites[0].file}`;
    state.findings[key] ||= { firstSeen: now };
  }
  const scoutKey = scout.map((f) => `${f.id}@${f.sites.map((s) => s.file).join("|")}`).sort().join(",");
  const unsent = scout.filter((f) => !state.findings[`${f.id}@${f.sites[0].file}`].scoutToldAt);
  if (scout.length && unsent.length && scoutKey !== state.scoutEmailedKey) {
    const text = `Hi Scout,\n\nSona's daily model-retirement watch read lead-discovery ${scoutHead} and found OpenRouter model ids that are retired or about to be:\n\n${scout.map(fmtFinding).join("\n")}\n\nNew since my last note: ${unsent.map((f) => f.id).join(", ")}.\n\nWhy it matters: on 12/02 the retired google/gemini-2.5-flash made score-hybrid fall back to Haiku quietly for 6 days, and clients got about half their matches (thread cfbb48f3). A retired id doesn't error; it changes the model.\n\nCould you repoint these on main (the candidates are a heuristic, so check them)? Nothing in your repo was changed by this check.\n\nSona (automated: /Users/evan/memory/Sonata/scripts/model-retirement-watch.mjs)`;
    await sendEmail(SCOUT_TO, `Retired OpenRouter model ids in lead-discovery: ${unsent.map((f) => f.id).join(", ")}`, text);
    for (const f of unsent) state.findings[`${f.id}@${f.sites[0].file}`].scoutToldAt = now;
    state.scoutEmailedKey = scoutKey;
    console.log(`act: emailed Scout about ${unsent.length} finding(s)`);
  } else if (scout.length) {
    console.log("act: Scout already told about every current Scout finding; no email");
  }

  const escalate = scout.filter((f) => {
    const s = state.findings[`${f.id}@${f.sites[0].file}`];
    return f.sites.some((x) => CLIENT_FACING_RE.test(x.file)) && s.scoutToldAt && !s.evanToldAt && now - s.scoutToldAt >= EVAN_ESCALATE_AFTER_MS;
  });
  if (escalate.length) {
    const text = `Scout's code still requests a retired or expiring AI model on a client-facing path, 2+ days after Scout was told:\n\n${escalate.map(fmtFinding).join("\n")}\n\nWhat changes for clients: the scorer quietly runs on a different model, so match counts shift (12/02: about half the matches for 6 days). Scout owns the fix; nothing is needed from you unless you want to choose the model.\n\nSona (automated model-retirement watch)`;
    await sendEmail(EVAN_TO, `Scout's scorer still asks for a retired AI model (${escalate.map((f) => f.id).join(", ")})`, text);
    for (const f of escalate) state.findings[`${f.id}@${f.sites[0].file}`].evanToldAt = now;
    console.log(`act: emailed Evan about ${escalate.length} client-facing finding(s)`);
  }

  // Forget findings that are gone, so a recurrence is new again.
  const live = new Set(scout.map((f) => `${f.id}@${f.sites[0].file}`));
  for (const k of Object.keys(state.findings)) if (!live.has(k) && !state.findings[k].note) delete state.findings[k];
  if (!DRY_RUN) saveState(state);
}

async function main() {
  const sites = [];
  collectSona(sites);
  const scoutHead = collectScout(sites);
  const monorepoHead = collectMonorepo(sites);

  let models;
  try { models = await fetchModels(); } catch (e) {
    console.log(`BROKEN: ${e.message}`);
    process.exit(2);
  }
  const byId = new Map(models.map((m) => [m.id, m]));
  const vendors = new Set([...STATIC_VENDORS, ...models.map((m) => m.id.split("/")[0])]);
  const today = Date.now();

  const relevant = sites.filter((s) => vendors.has(s.id.split("/")[0]));
  const grouped = new Map();
  for (const s of relevant) {
    const k = `${s.owner}|${s.id}`;
    if (!grouped.has(k)) grouped.set(k, { id: s.id, owner: s.owner, sites: [] });
    grouped.get(k).sites.push(s);
  }

  const status = (id, owner = "sona") => {
    const m = byId.get(id) ?? byId.get(id.replace(ROUTING_SUFFIX_RE, ""));
    const days = EXPIRY_WINDOW_DAYS[owner];
    if (!m) return { bad: true, kind: "absent", why: "ABSENT from OpenRouter's model list" };
    if (m.expiration_date) {
      const exp = Date.parse(m.expiration_date);
      if (Number.isFinite(exp) && exp <= today + days * DAY_MS) return { bad: true, kind: "expiring", why: `EXPIRES ${m.expiration_date} (within ${days} days)` };
      return { bad: false, why: `ok (expires ${m.expiration_date})` };
    }
    return { bad: false, why: "ok" };
  };

  console.log(`model-retirement-watch ${new Date(today).toISOString()} | ${models.length} OpenRouter models | Scout read: ${scoutHead ?? "UNREADABLE"} | monorepo read: ${monorepoHead ?? "UNREADABLE"}`);
  console.log("AUDIT (every collected id, file:line):");
  const findings = [];
  let presentCount = 0;
  for (const g of [...grouped.values()].sort((a, b) => a.owner.localeCompare(b.owner) || a.id.localeCompare(b.id))) {
    const st = status(g.id, g.owner);
    const migrationsOnly = g.sites.every((s) => s.migration);
    if (st.bad && migrationsOnly) st.why += " [only in migrations: not a finding]";
    if (!st.bad) presentCount++;
    console.log(`  [${g.owner}] ${g.id} — ${st.why}`);
    for (const s of g.sites) console.log(`      ${s.file}:${s.line}`);
    if (st.bad && !migrationsOnly) findings.push({ ...g, kind: st.kind, why: st.why, candidates: replacementCandidates(g.id, models) });
  }

  if (findings.length) {
    console.log(`FINDINGS (${findings.length}):`);
    for (const f of findings) console.log(fmtFinding({ ...f, id: `[${f.owner}] ${f.id}` }));
  } else console.log("FINDINGS: none");

  if (ACT && findings.length && broken.length === 0) {
    try { await act(findings, scoutHead, monorepoHead); } catch (e) { broken.push(`act failed: ${e.message}`); }
  }

  if (models.length < MIN_LIST_SIZE) broken.push(`model list has only ${models.length} entries (< ${MIN_LIST_SIZE})`);
  if (relevant.length === 0) broken.push("collected 0 model ids: the source scan is broken");
  else if (presentCount === 0) broken.push("no collected id is present on OpenRouter: the lookup is broken");
  const control = status(CONTROL_RETIRED_ID);
  const controlOk = control.bad && !byId.has(CONTROL_RETIRED_ID);
  if (!controlOk) broken.push(`CONTROL ${CONTROL_RETIRED_ID} was NOT flagged absent`);

  const monorepoControlSites = relevant.filter((s) => s.owner === "monorepo" && s.id === MONOREPO_CONTROL_ID).length;
  if (monorepoControlSites === 0) broken.push(`CONTROL ${MONOREPO_CONTROL_ID} was NOT found in the monorepo: that scan is broken`);

  console.log(`summary: ${grouped.size} ids (${relevant.length} sites), ${findings.length} finding(s): ${findings.map((f) => `${f.owner}:${f.id}`).join(", ") || "none"}`);
  for (const b of broken) console.log(`BROKEN: ${b}`);
  console.log(`CONTROL ${monorepoControlSites ? "OK" : "FAILED"}: ${MONOREPO_CONTROL_ID} found at ${monorepoControlSites} monorepo site(s)`);
  console.log(controlOk
    ? `CONTROL OK: ${CONTROL_RETIRED_ID} flagged (${control.why})`
    : `CONTROL FAILED: ${CONTROL_RETIRED_ID} not flagged (${control.why}): the lookup is broken`);
  process.exit(broken.length ? 2 : findings.length ? 1 : 0);
}

main().catch((e) => { console.log(`BROKEN: ${e.stack || e.message}`); process.exit(2); });
