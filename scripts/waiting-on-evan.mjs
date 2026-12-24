#!/usr/bin/env node
/**
 * waiting-on-evan.mjs — daily sweep for asks Sona sent Evan that got no reply
 * and that nothing owns.
 *
 * Why: on 12/07 a worker asked Evan "Want me to build it?" about issue #916
 * (guest over-read; thread fd6e94ef, "Two AdaptEngine bugs with no owner").
 * No reply came and no trigger held the ask, so #916 sat unowned until daily
 * learnings noticed it on 12/09 (learning f83a7031). The 10/15 hold rule (name
 * WHEN a hold ends and WHO takes it, with a one-shot trigger) was written down,
 * but nothing checked it was followed. Scout's check-in has this check for
 * asks to Scout (STEP 0d, calendar d2ca61cc); asks to Evan had none.
 *
 * What it does (writes only the parked page, plus one pending task with --act):
 *   1. Lists Sona's sent messages to Evan from the last WINDOW_DAYS days. It
 *      reads /messages?labels=sent, not /threads: AgentMail's thread list
 *      leaves out threads that hold only sent mail, which is exactly the
 *      unanswered case (the #916 thread is invisible there).
 *   2. Groups them by normalized subject (Re:/Fwd: stripped). A fresh "Re:"
 *      send forks the thread, so the same conversation can span threads; only
 *      the newest Sona message in a group is judged, and older ones count as
 *      superseded.
 *   3. Judges that message, in this order:
 *        answered  an Evan message in the same thread or group is newer
 *        too-new   sent less than MIN_AGE_HOURS ago
 *        parked    the message says PARKED_PHRASE (it is the one re-ask the
 *                  hold trigger sends before it parks), or a newer Sona→Evan
 *                  message says it and names this thread's first 8 id chars
 *                  (a combined re-ask lists them on a "Threads:" line).
 *                  A parked ask is never raised again.
 *        resolved  dismissed with --dismiss after events settled it (merged,
 *                  shipped, done) without an Evan reply. Keyed by thread id
 *                  and re-armed by any Sona→Evan message sent after the
 *                  dismissal, so a new ask on that thread is judged again.
 *        no-ask    no "?" outside double quotes and none of "want me to /
 *                  should I / OK to / may I / your call / needs you" (reply
 *                  quotes, URLs and a "?" inside quotes ignored)
 *        owned     a pending/active mem_task or an upcoming enabled calendar
 *                  event names the thread id (full or first 8), an issue/PR or
 *                  ticket ref from the ask sentences (#916, AE-254), or the
 *                  subject. A subject match counts only if the owner was
 *                  created after the ask: 7a98c0f9 named the subject of the
 *                  ORIGINAL 12/07 ask and still didn't own #916.
 *        ORPHAN    none of the above
 *   4. Prints every judged message, the orphans, then the self-test and the
 *      control (last, so the scheduler's `tail` keeps them).
 *
 *   5. Rewrites the "parked with Evan" page (PARKED_PAGE_PATH): one row per
 *      parked ask, oldest first. Parked asks are never raised again, and after
 *      WINDOW_DAYS they left this sweep's view too, so nothing listed them
 *      (12/24: a security question, 625099db, and the PostHog checks, 2035df0a,
 *      were about to go that way). The page is its own store: each run parses
 *      the rows already there and merges into them.
 *        - It reads EVERY Sona→Evan message in the look-back, not only the
 *          newest per subject: b7a1aaa6 (Supervisor login) is hidden behind a
 *          later email that reuses its subject.
 *        - A row goes only when Evan writes on its thread (or on a thread its
 *          "Threads:" line covers) after it was sent, or when its own thread is
 *          dismissed. Dismissing a covered thread doesn't count: workers dismiss
 *          the original ask as "parked" right after the re-ask (3394f314).
 *        - Evan writing on ANOTHER thread with the same subject only marks the
 *          row, because that subject may be reused (0489e557 vs b7a1aaa6).
 *        - Look-back: back to the page's last sweep, at least WINDOW_DAYS;
 *          FIRST_LOOKBACK_DAYS when there is no page yet.
 *        - A broken run leaves the page as it was.
 *      It never emails Evan and never makes a parked ask an orphan.
 *
 * Self-test (every run): scripts/fixtures/waiting-on-evan-fixtures.json holds
 * the #916 ask with the owners that existed on 12/09 14:25Z. With only the
 * pre-leg-2b trigger it must come out ORPHAN; with leg 2b (names #916) it must
 * come out owned, which proves the owner lookup can find a known hit. At 14:25Z
 * itself the ask was 47.4h old, inside the 48h grace, so those cases judge at
 * 15:01Z (the first moment a sweep could flag it) and one case pins the 14:25Z
 * reading as too-new.
 *
 * Control (every run): thread 80073195 (Claude Ship vs prStar). Sona asked
 * Evan on 12/08 14:05Z and he answered at 15:02Z. It is fetched by id, outside
 * the window, and must be judged answered. If not, the reply lookup is broken.
 *
 * Exit codes: 0 no orphans, 1 orphans, 2 the sweep itself is broken (a fetch
 * failed, a list hit its page cap, the self-test or the control failed).
 *
 * --act (the scheduler passes it), on orphans: files ONE pending mem_task
 * listing them. That task gives each orphan a hold end: re-read the thread for
 * an earlier approval that already covers it (the #916 failure) and proceed
 * with a one-line note to Evan if so; otherwise create a one-shot trigger at
 * send + HOLD_DAYS that sends one plain re-ask and then parks. The task names
 * each thread id, so tomorrow's sweep sees those asks as owned and doesn't
 * file them again. This script never emails Evan.
 *
 * Usage:
 *   node waiting-on-evan.mjs              report only
 *   node waiting-on-evan.mjs --act        report + file the task (scheduler)
 *   node waiting-on-evan.mjs --self-test  fixtures only, no network
 *   WAITING_ON_EVAN_DRY_RUN=1 ... --act   print the task instead of filing it,
 *                                         and leave the parked page alone
 *   node waiting-on-evan.mjs --dismiss <threadId> --why '...'
 *                                         mark an ask resolved by events (a
 *                                         local JSON ledger) and take its row
 *                                         off the parked page
 *
 * Reads the AgentMail key from $AGENTMAIL_API_KEY or /Users/evan/memory/.env,
 * and tasks/calendar from Sonata's HTTP API (the same rows the mem_task_list
 * and calendar_upcoming MCP tools return).
 *
 * SCHEDULER: job waiting-on-evan-daily runs this with --act.
 */
import fs from "node:fs";
import path from "node:path";
import os from "node:os";
import { fileURLToPath } from "node:url";

const INBOX = "sona@agentmail.to";
const EVAN = "evan108108@gmail.com";
const AGENTMAIL_API = "https://api.agentmail.to/v0";
const SONATA_API = process.env.SONATA_API || "http://localhost:3211";
const ENV_PATH = "/Users/evan/memory/.env";
const DISMISS_PATH = process.env.WAITING_ON_EVAN_DISMISSED || path.join(os.homedir(), ".sonata", "state", "waiting-on-evan-dismissed.json");
const PARKED_PAGE_PATH = process.env.WAITING_ON_EVAN_PARKED_PAGE || path.join(os.homedir(), ".sonata", "wiki", "sonata", "parked-with-evan.md");
const FIXTURES_PATH = path.join(path.dirname(fileURLToPath(import.meta.url)), "fixtures", "waiting-on-evan-fixtures.json");

const WINDOW_DAYS = 14;
const FIRST_LOOKBACK_DAYS = 60;
const MIN_AGE_HOURS = 48;
const HOLD_DAYS = 5;
const HOUR_MS = 3_600_000;
const DAY_MS = 24 * HOUR_MS;
const HTTP_TIMEOUT_MS = 30_000;
const MESSAGE_PAGE = 100;
const MAX_MESSAGE_PAGES = 30;
const THREAD_FETCH_CONCURRENCY = 8;
const TASK_PAGE = 500;
const CALENDAR_LIMIT = 1000;
const OWNER_STATUSES = ["pending", "active"];
const THREAD_PREFIX_LEN = 8;
const MIN_SUBJECT_KEY_LEN = 16;
const ASK_PRINT_LEN = 160;
const PARKED_CELL_LEN = 600;

// Control: an ask Evan is known to have answered (12/08 14:05Z → 15:02Z).
const CONTROL_THREAD = "80073195-0cfa-49b0-9d5e-ed8f9e112e64";
// The task that built this sweep: its prompt names #916 and the subject, so it
// would otherwise "own" the very ask the self-test is about.
const EXCLUDED_OWNER_IDS = new Set(["d262b0be9d6a42849c2d34f4fbcc82f7"]);
const TASK_TITLE_PREFIX = "Waiting on Evan:";
// The re-ask a hold trigger sends must contain this, so the sweep knows the
// ask is parked and doesn't start another round (re-ask → 48h → orphan → …).
const PARKED_PHRASE = "I won't ask again";
const PARKED_RE = /\bI won['’]t ask again\b/i;

// "Reply 'deploy' and I will run it" asks with no "?": the 12/12 deploy ask
// (fc0c54a6) read as no-ask that way. Only a quoted word after "reply" counts,
// and not the AFK sign-off (Reply "back" to exit AFK).
// "One thing needs you when you're next on Scout's Mac" (f482f759, 12/14) asks
// with no "?" of its own; "Nothing needs you" does not.
const ASK_PHRASE_RE = /\b(?:(?:want me to|should i|ok to|okay to|may i|your call)\b|(?<!\bnothing\s)needs you\b|reply\s+(?:with\s+)?["'“‘](?!back["'”’]))/i;
const URL_RE = /\bhttps?:\/\/\S+/g;
// A "?" inside double quotes is reported speech, not an ask: the 12/14
// correction 91b95ade ("Last night I told you Scout hadn't answered my
// "are you back?" email") was flagged ORPHAN on that "?" alone. Strip
// double-quoted spans before looking for "?"; ASK_PHRASE_RE still sees them.
const QUOTED_SPAN_RE = /["“][^"“”\n]*["”]/g;
const asksQuestion = (s) => s.replace(QUOTED_SPAN_RE, "").includes("?") || ASK_PHRASE_RE.test(s);
const REF_RE = /#\d{2,6}\b|\b(?:AE|ADA|AL|SCT)-\d+\b/gi;
const QUOTE_HEADER_RE = /^On .+wrote:\s*$/m;
// Leading Re:/Fwd: and AFK routing tags, in any order. An ask sent while AFK
// is "[AFK-#session-<hex>] X"; its re-ask is a fresh "Re: X" send without the
// tag (the self-reply hook forces the fork), and Evan's answer lands there.
// Without this the two never group: f8aace0a (Snøhetta) stayed "waiting" 12
// days after Evan answered "Archive is correct" on fork effbc79c (12/10).
// Only the AFK tag goes: it names a session, not a topic. Other bracket tags
// on this inbox ([AE-192 autobump], [AE-192 floor-probe], [AE-231],
// [Supervisor], [scout-driftmon]) name a ticket or stream, so they stay.
const SUBJECT_PREFIX_RE = /^\s*(?:(?:re|fwd?)\s*:\s*|\[AFK(?:-#|:)[^\]]*\]\s*)+/i;

const args = new Set(process.argv.slice(2));
const ACT = args.has("--act");
const SELF_TEST_ONLY = args.has("--self-test");
const DRY_RUN = process.env.WAITING_ON_EVAN_DRY_RUN === "1";

// ---------- pure helpers (the self-test runs these) ----------

const addrOf = (s) => (String(s).match(/<([^>]+)>/)?.[1] ?? String(s)).trim().toLowerCase();
const addrsOf = (v) => (Array.isArray(v) ? v : v ? [v] : []).map(addrOf);
const isFrom = (m, a) => addrOf(m.from ?? "") === a;
const isTo = (m, a) => [...addrsOf(m.to), ...addrsOf(m.cc)].includes(a);
const ts = (m) => Date.parse(m.timestamp);
const iso = (ms) => new Date(ms).toISOString().replace(/\.\d{3}Z$/, "Z");

function normSubject(s) {
  return String(s ?? "").replace(SUBJECT_PREFIX_RE, "").replace(/\s+/g, " ").trim().toLowerCase();
}

// The full normalized subject, plus its head before the first ": " when that
// is long enough to be specific ("two adaptengine bugs with no owner").
function subjectKeys(subject) {
  const full = normSubject(subject);
  const keys = new Set();
  if (full.length >= MIN_SUBJECT_KEY_LEN) keys.add(full);
  const head = full.split(": ")[0];
  if (head.length >= MIN_SUBJECT_KEY_LEN) keys.add(head);
  return [...keys];
}

function bodyOf(m) {
  let text = m.extracted_text ?? m.text ?? "";
  const q = text.search(QUOTE_HEADER_RE);
  if (q >= 0) text = text.slice(0, q);
  return text.split("\n").filter((l) => !l.trimStart().startsWith(">")).join("\n");
}

function askSentences(body) {
  const out = [];
  for (const line of body.split("\n")) {
    const clean = line.replace(URL_RE, "").trim();
    if (!clean) continue;
    for (const s of clean.split(/(?<=[.?!])\s+/)) {
      if (asksQuestion(s)) out.push(s.trim());
    }
  }
  return out;
}

// Refs from the ask's own LINES (an ask sentence's line carries its context,
// "One middleware check would cover them all (#916). Want me to build it?"),
// not the whole body, which also names finished work (#914, #915).
function askRefs(body) {
  const refs = new Set();
  for (const line of body.split("\n")) {
    const clean = line.replace(URL_RE, "");
    if (!asksQuestion(clean)) continue;
    for (const r of clean.match(REF_RE) ?? []) refs.add(r.toUpperCase());
  }
  return [...refs];
}

const escapeRe = (s) => s.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");

function matchOwner(owners, ask) {
  const tid = ask.thread_id.toLowerCase();
  const subjects = subjectKeys(ask.subject);
  const sentAt = ts(ask);
  for (const o of owners) {
    if (EXCLUDED_OWNER_IDS.has(o.id)) continue;
    const text = String(o.text ?? "").toLowerCase();
    if (text.includes(tid) || text.includes(tid.slice(0, THREAD_PREFIX_LEN))) return { owner: o, via: "thread id" };
    for (const r of ask.refs) {
      if (new RegExp(`${escapeRe(r.toLowerCase())}(?!\\d)`).test(text)) return { owner: o, via: r };
    }
    if (Number(o.createdAt) >= sentAt) {
      const hit = subjects.find((k) => text.includes(k));
      if (hit) return { owner: o, via: `subject "${hit}" (owner created after the ask)` };
    }
  }
  return null;
}

/**
 * Judge one Sona→Evan message. evanMsgs: every Evan message that could answer
 * it ({thread_id, subject, timestamp}). owners: [{kind,id,title,createdAt,text}].
 */
function judge(msg, evanMsgs, owners, now, parkers = [], dismissed = {}) {
  const body = bodyOf(msg);
  const asks = askSentences(body);
  const ask = { thread_id: msg.thread_id, subject: msg.subject, timestamp: msg.timestamp, refs: askRefs(body) };
  const key = normSubject(msg.subject);
  const sentAt = ts(msg);
  const answeredBy = evanMsgs
    .filter((e) => ts(e) > sentAt && (e.thread_id === msg.thread_id || normSubject(e.subject) === key))
    .sort((a, b) => ts(a) - ts(b))[0];
  const base = { msg, asks, refs: ask.refs };
  if (answeredBy) return { ...base, status: "answered", detail: `Evan replied ${answeredBy.timestamp}` };
  if (now - sentAt < MIN_AGE_HOURS * HOUR_MS) return { ...base, status: "too-new", detail: `${((now - sentAt) / HOUR_MS).toFixed(1)}h old` };
  if (PARKED_RE.test(body)) return { ...base, status: "parked", detail: `says "${PARKED_PHRASE}": parked with Evan` };
  const prefix = msg.thread_id.slice(0, THREAD_PREFIX_LEN).toLowerCase();
  const parker = parkers.find((p) => ts(p) > sentAt && PARKED_RE.test(bodyOf(p)) && bodyOf(p).toLowerCase().includes(prefix));
  if (parker) return { ...base, status: "parked", detail: `parked by the combined re-ask of ${parker.timestamp} (thread ${parker.thread_id.slice(0, THREAD_PREFIX_LEN)})` };
  const d = dismissed[msg.thread_id];
  if (d && Date.parse(d.at) > sentAt) return { ...base, status: "resolved", detail: `dismissed ${d.at}: ${d.why}` };
  if (asks.length === 0) return { ...base, status: "no-ask", detail: "no question or ask phrase" };
  const hit = matchOwner(owners, ask);
  if (hit) return { ...base, status: "owned", detail: `${hit.owner.kind} ${hit.owner.id.slice(0, THREAD_PREFIX_LEN)} "${String(hit.owner.title ?? "").slice(0, 70)}" via ${hit.via}` };
  return { ...base, status: "ORPHAN", detail: "no Evan reply, no task or trigger names it" };
}

// ---------- the "parked with Evan" page (pure; the self-test runs these) ----------

const THREADS_LINE_RE = /^\s*Threads:\s*(.+)$/im;
const THREAD_PREFIX_RE = new RegExp(`\\b[0-9a-f]{${THREAD_PREFIX_LEN}}\\b`, "gi");
const NO_ANSWER_RE = /\b(?:(?:if|until) (?:i|we) (?:don['’]t|do not) hear back|if you (?:don['’]t|do not) (?:answer|reply)|if there['’]s no (?:reply|answer))\b/i;
const GREETING_RE = /^(?:(?:hi|hey|hello)\s+)?evan\s*[,:.!-]*$/i;
const BULLET_RE = /^\s*(?:[-*•]|\d+\.)\s+/;
const SENTENCE_SPLIT_RE = /(?<=[.?!])\s+/;
const PAGE_ROW_RE = /^\|\s*\d{4}-\d{2}-\d{2} \d{2}:\d{2}Z\s*\|/;
const LAST_SWEPT_RE = /^Last swept: (\S+)$/m;
const PAGE_COLUMNS = ["Sent (UTC)", "Subject", "What stays undone, and what that costs", "Thread"];
const COVERS_LABEL = "covers";
const NO_SENTENCE_LABEL = "(The email doesn't say what happens with no answer. It opens:)";
const FORK_NOTE_RE = /\s*\[Evan wrote on [^\]]*\]$/;

const threadPrefix = (id) => id.slice(0, THREAD_PREFIX_LEN).toLowerCase();
const sentMinute = (m) => `${iso(ts(m)).slice(0, 16).replace("T", " ")}Z`;
const rowSentMs = (r) => Date.parse(r.sent.replace(" ", "T"));
const rowKey = (r) => `${r.thread} ${r.sent}`;

function coveredThreads(body) {
  return [...new Set((body.match(THREADS_LINE_RE)?.[1].match(THREAD_PREFIX_RE) ?? []).map((x) => x.toLowerCase()))];
}

function clip(text) {
  const t = text.replace(/\s+/g, " ").trim();
  return t.length <= PARKED_CELL_LEN ? t : `${t.slice(0, PARKED_CELL_LEN).replace(/\s+\S*$/, "")} …`;
}

// The email's own words, never a paraphrase: the line that asks plus the "If I
// don't hear back" sentence with what follows it on its line, and its bullets
// when it ends with ":". Emails from before 12/20 have no such sentence; for
// those the opening paragraph, labelled as that.
function undoneAndCost(body) {
  const lines = body.split("\n").map((l) => l.trim());
  const at = lines.findIndex((l) => NO_ANSWER_RE.test(l));
  if (at < 0) return clip(`${NO_SENTENCE_LABEL} ${lines.find((l) => l && !GREETING_RE.test(l)) ?? ""}`);
  const sentences = lines[at].split(SENTENCE_SPLIT_RE);
  const from = sentences.findIndex((s) => NO_ANSWER_RE.test(s));
  const parts = [sentences.slice(from).filter((s) => !PARKED_RE.test(s) || NO_ANSWER_RE.test(s)).join(" ")];
  if (lines[at].endsWith(":")) {
    for (const l of lines.slice(at + 1)) {
      if (BULLET_RE.test(l)) parts.push(l.replace(BULLET_RE, ""));
      else if (l) break;
    }
  }
  const askLine = lines.slice(0, at).find((l) => asksQuestion(l.replace(URL_RE, "")));
  return clip([askLine, ...parts].filter(Boolean).join(" "));
}

const toParkedRow = (m) => {
  const body = bodyOf(m);
  return { sent: sentMinute(m), subject: clip(String(m.subject ?? "")), undone: undoneAndCost(body), thread: m.thread_id.toLowerCase(), covers: coveredThreads(body) };
};

/**
 * Merge the page's rows with the parked asks among `messages` (full Sona→Evan
 * messages), then drop what Evan answered or a session dismissed.
 * Returns { rows, removed: [{row, why}], found, settled: [{row, why}] };
 * `settled` are asks found in the mail that never needed a row.
 */
function mergeParked(existing, messages, evanMsgs, dismissed) {
  const known = new Set(existing.map(rowKey));
  const byKey = new Map(existing.map((r) => [rowKey(r), r]));
  const found = messages.filter((m) => PARKED_RE.test(bodyOf(m))).map(toParkedRow);
  for (const r of found) byKey.set(rowKey(r), r);
  const all = [...byKey.values()].sort((a, b) => rowSentMs(a) - rowSentMs(b));
  const rows = [], removed = [], settled = [];
  for (const row of all) {
    const later = evanMsgs.filter((e) => ts(e) > rowSentMs(row)).sort((a, b) => ts(a) - ts(b));
    const reply = later.find((e) => e.thread_id.toLowerCase() === row.thread || row.covers.includes(threadPrefix(e.thread_id)));
    const d = Object.entries(dismissed).find(([id]) => id.toLowerCase() === row.thread)?.[1];
    const combined = all.find((o) => o.thread !== row.thread && rowSentMs(o) >= rowSentMs(row) && o.covers.includes(threadPrefix(row.thread)));
    const why = reply ? `Evan replied ${reply.timestamp} on ${threadPrefix(reply.thread_id)}`
      : d && Date.parse(d.at) > rowSentMs(row) ? `dismissed ${d.at}: ${d.why}`
      : combined ? `now part of the combined re-ask ${threadPrefix(combined.thread)} of ${combined.sent}`
      : null;
    if (why) { (known.has(rowKey(row)) ? removed : settled).push({ row, why }); continue; }
    const fork = later.find((e) => normSubject(e.subject) === normSubject(row.subject));
    rows.push(fork ? { ...row, undone: `${row.undone.replace(FORK_NOTE_RE, "")} [Evan wrote on ${threadPrefix(fork.thread_id)}, same subject, after this was sent. Check whether that settles it.]` } : row);
  }
  return { rows, removed, settled, found: found.length };
}

const escCell = (s) => String(s).replace(/\\/g, "\\\\").replace(/\|/g, "\\|").replace(/</g, "&lt;").replace(/\s+/g, " ").trim();
const unescCell = (s) => s.trim().replace(/&lt;/g, "<").replace(/\\([\\|])/g, "$1");

function renderParkedPage(rows, now) {
  const row = (r) => `| ${[r.sent, escCell(r.subject), escCell(r.undone), r.thread + (r.covers.length ? ` (${COVERS_LABEL} ${r.covers.join(", ")})` : "")].join(" | ")} |`;
  return `---
# Curated page: compileWiki must not structurally regenerate this file.
# Written every day by scripts/waiting-on-evan.mjs in the Sonata repo.
compile: preserve
---

# Parked with Evan

[sonata](../sonata.md) › parked-with-evan

Questions Sona asked Evan, asked once more, and then promised not to raise again. They are still open. Oldest first.

- **Evan:** reply on the email thread to settle one.
- **Sessions:** check here before saying nothing is pending. Don't email Evan about a row unless the facts have changed.
- A row goes away only when Evan replies on its thread, or when a session runs \`waiting-on-evan.mjs --dismiss <thread id> --why '...'\`.

Last swept: ${iso(now)}

${rows.length ? `| ${PAGE_COLUMNS.join(" | ")} |
|${PAGE_COLUMNS.map(() => "---").join("|")}|
${rows.map(row).join("\n")}` : "Nothing is parked."}
`;
}

// Throws on a row it can't read: rewriting the page without it would lose the ask.
function parseParkedPage(text) {
  const swept = Date.parse(text.match(LAST_SWEPT_RE)?.[1] ?? "");
  if (Number.isNaN(swept)) throw new Error('no "Last swept:" line');
  const table = text.split("\n").filter((l) => l.startsWith("|")).slice(2);
  const rows = table.map((l) => {
    const cells = l.trim().slice(1, -1).split(/(?<!(?:^|[^\\])(?:\\\\)*\\)\|/).map((c) => c.trim());
    const [, thread, covers] = cells[3]?.match(new RegExp(`^([0-9a-f-]{36})(?: \\(${COVERS_LABEL} ([0-9a-f, ]+)\\))?$`)) ?? [];
    if (!PAGE_ROW_RE.test(l) || cells.length !== PAGE_COLUMNS.length || !thread) throw new Error(`unreadable row: ${l.slice(0, 120)}`);
    return { sent: cells[0], subject: unescCell(cells[1]), undone: unescCell(cells[2]), thread, covers: covers ? covers.split(", ") : [] };
  });
  return { rows, swept };
}

// Each case is a series of daily runs. The page text is carried from run to
// run through render and parse, as in production.
function parkedSelfTest(fx) {
  return (fx.parkedCases ?? []).map((c) => {
    let text = null, last = null;
    for (const run of c.runs) {
      const before = text === null ? [] : parseParkedPage(text).rows;
      last = mergeParked(before, run.messages ?? [], run.evanMessages ?? [], run.dismissed ?? {});
      text = renderParkedPage(last.rows, Date.parse(run.now));
    }
    const back = parseParkedPage(text).rows;
    const got = { rows: back.map((r) => threadPrefix(r.thread)), removed: last.removed.map((r) => threadPrefix(r.row.thread)) };
    const missing = (c.expect.contains ?? []).filter((x) => !back.some((r) => r.undone.includes(x)));
    const absent = (c.expect.excludes ?? []).filter((x) => text.includes(x));
    const same = JSON.stringify(back) === JSON.stringify(last.rows);
    const ok = same && !missing.length && !absent.length && JSON.stringify(got.rows) === JSON.stringify(c.expect.rows) && JSON.stringify(got.removed) === JSON.stringify(c.expect.removed ?? []);
    return { name: `page: ${c.name}`, expect: JSON.stringify(c.expect), got: JSON.stringify(got), ok, detail: [!same && "render/parse changed a row", missing.length && `missing ${missing}`, absent.length && `has ${absent}`, last.removed.map((r) => r.why).join("; ")].filter(Boolean).join(" | ") };
  });
}

function selfTest() {
  const fx = JSON.parse(fs.readFileSync(FIXTURES_PATH, "utf8"));
  const results = fx.cases.map((c) => {
    const got = judge(c.message ?? fx.message, c.evanMessages ?? fx.evanMessages, c.owners, Date.parse(c.now ?? fx.now), c.parkers ?? [], c.dismissed ?? {});
    return { name: c.name, expect: c.expect, got: got.status, ok: got.status === c.expect, detail: got.detail };
  });
  const page = parkedSelfTest(fx);
  if (!page.length) throw new Error("fixtures hold no parkedCases");
  results.push(...page);
  return { results, ok: results.every((r) => r.ok), askLine: askSentences(bodyOf(fx.message)).at(-1) ?? "" };
}

// ---------- I/O ----------

function agentmailKey() {
  if (process.env.AGENTMAIL_API_KEY) return process.env.AGENTMAIL_API_KEY;
  const line = fs.readFileSync(ENV_PATH, "utf8").split("\n").find((l) => l.startsWith("AGENTMAIL_API_KEY="));
  const key = line?.slice("AGENTMAIL_API_KEY=".length).trim().replace(/^["']|["']$/g, "");
  if (!key) throw new Error(`AGENTMAIL_API_KEY not in env or ${ENV_PATH}`);
  return key;
}

async function getJSON(url, headers = {}) {
  const res = await fetch(url, { headers, signal: AbortSignal.timeout(HTTP_TIMEOUT_MS) });
  if (!res.ok) throw new Error(`GET ${url.replace(/\?.*/, "")} → HTTP ${res.status}: ${(await res.text()).slice(0, 200)}`);
  return res.json();
}

function agentmail(key) {
  const h = { Authorization: `Bearer ${key}` };
  const base = `${AGENTMAIL_API}/inboxes/${encodeURIComponent(INBOX)}`;
  return {
    // Newest first; stops at the first page that reaches back past `since`.
    async messages(label, since) {
      const out = [];
      let token = "";
      for (let page = 0; page < MAX_MESSAGE_PAGES; page++) {
        const body = await getJSON(`${base}/messages?labels=${label}&limit=${MESSAGE_PAGE}${token ? `&page_token=${encodeURIComponent(token)}` : ""}`, h);
        const msgs = body.messages ?? [];
        out.push(...msgs.filter((m) => ts(m) >= since));
        token = body.next_page_token ?? "";
        if (!token || msgs.length === 0 || ts(msgs.at(-1)) < since) return out;
      }
      throw new Error(`messages labels=${label}: ${MAX_MESSAGE_PAGES} pages without reaching back to ${iso(since)}; can't prove absence`);
    },
    thread: (id) => getJSON(`${base}/threads/${encodeURIComponent(id)}`, h),
  };
}

function loadDismissed() {
  try { return JSON.parse(fs.readFileSync(DISMISS_PATH, "utf8")); } catch (e) {
    if (e.code === "ENOENT") return {};
    throw new Error(`dismiss ledger ${DISMISS_PATH} unreadable: ${e.message}`);
  }
}

function readParkedPage() {
  let text;
  try { text = fs.readFileSync(PARKED_PAGE_PATH, "utf8"); } catch (e) {
    if (e.code === "ENOENT") return null;
    throw e;
  }
  try { return parseParkedPage(text); } catch (e) { throw new Error(`parked page ${PARKED_PAGE_PATH}: ${e.message}; left as it is`); }
}

function writeParkedPage(rows, now) {
  fs.mkdirSync(path.dirname(PARKED_PAGE_PATH), { recursive: true });
  const tmp = `${PARKED_PAGE_PATH}.tmp-${process.pid}`;
  fs.writeFileSync(tmp, renderParkedPage(rows, now));
  fs.renameSync(tmp, PARKED_PAGE_PATH);
}

const printParked = (label, list) => { for (const { row, why } of list) console.log(`  ${label} ${threadPrefix(row.thread)} "${row.subject.slice(0, 70)}" (sent ${row.sent}): ${why.slice(0, ASK_PRINT_LEN)}`); };

function dismiss(argv) {
  const i = argv.indexOf("--dismiss");
  const threadId = argv[i + 1];
  const why = argv[argv.indexOf("--why") + 1];
  if (!threadId || threadId.startsWith("--") || !argv.includes("--why") || !why) {
    console.error("usage: --dismiss <full threadId> --why '...'");
    process.exit(2);
  }
  if (!/^[0-9a-f-]{36}$/i.test(threadId)) { console.error(`not a full thread id: ${threadId}`); process.exit(2); }
  const ledger = loadDismissed();
  ledger[threadId] = { why, at: new Date().toISOString() };
  fs.mkdirSync(path.dirname(DISMISS_PATH), { recursive: true });
  fs.writeFileSync(DISMISS_PATH, JSON.stringify(ledger, null, 2) + "\n");
  console.log(`dismissed ${threadId}: ${why}`);
  const page = readParkedPage();
  if (page) {
    const { rows, removed } = mergeParked(page.rows, [], [], ledger);
    // Keep the page's own sweep time: no mail was read here.
    if (removed.length) writeParkedPage(rows, page.swept);
    printParked("parked page: removed", removed);
    for (const r of rows.filter((x) => x.covers.includes(threadPrefix(threadId)))) console.log(`parked page: ${threadPrefix(threadId)} is covered by the row ${r.thread}, which stays. Dismiss that id to remove it.`);
  }
  process.exit(0);
}

async function fetchThreads(am, ids) {
  const threads = new Map();
  const queue = [...new Set(ids)];
  await Promise.all(Array.from({ length: THREAD_FETCH_CONCURRENCY }, async () => {
    for (let id = queue.shift(); id; id = queue.shift()) threads.set(id, await am.thread(id));
  }));
  return threads;
}

async function loadOwners() {
  const owners = [];
  for (const status of OWNER_STATUSES) {
    for (let offset = 0; ; offset += TASK_PAGE) {
      const page = await getJSON(`${SONATA_API}/api/task/list?status=${status}&limit=${TASK_PAGE}&offset=${offset}`);
      if (!Array.isArray(page)) throw new Error(`task/list status=${status} did not return an array`);
      for (const t of page) owners.push({ kind: `task:${status}`, id: t._id, title: t.title, createdAt: t.createdAt, text: [t.title, t.description, t.prompt].filter(Boolean).join("\n") });
      if (page.length < TASK_PAGE) break;
    }
  }
  const events = await getJSON(`${SONATA_API}/api/calendar/upcoming?limit=${CALENDAR_LIMIT}`);
  if (!Array.isArray(events)) throw new Error("calendar/upcoming did not return an array");
  if (events.length >= CALENDAR_LIMIT) throw new Error(`calendar/upcoming returned ${events.length} rows (= limit); can't prove absence`);
  for (const c of events) owners.push({ kind: "calendar", id: c._id, title: c.title, createdAt: c.createdAt, text: [c.title, c.description, c.prompt].filter(Boolean).join("\n") });
  return owners;
}

function holdEnd(sentAt, now) {
  const end = sentAt + HOLD_DAYS * DAY_MS;
  return end > now ? iso(end) : `${iso(now + HOUR_MS)} (send + ${HOLD_DAYS} days, ${iso(end)}, has already passed)`;
}

async function fileTask(orphans, now) {
  const list = orphans.map((o, i) => [
    `${i + 1}. Thread ${o.msg.thread_id}, sent ${o.msg.timestamp}, subject "${o.msg.subject}"`,
    `   Ask: "${o.asks.at(-1).slice(0, ASK_PRINT_LEN)}"`,
    `   Hold end if no earlier approval covers it: one-shot trigger at ${holdEnd(ts(o.msg), now)}`,
  ].join("\n")).join("\n");
  const title = `${TASK_TITLE_PREFIX} ${orphans.length} ask(s) with no reply and no hold end (${iso(now).slice(0, 10)})`;
  const prompt = `The daily waiting-on-Evan sweep (/Users/evan/memory/Sonata/scripts/waiting-on-evan.mjs) found asks Sona emailed Evan from ${INBOX} that are older than ${MIN_AGE_HOURS}h, have no email reply, and that no pending/active task or upcoming trigger names. An ask with no hold end sits until someone notices: issue #916 sat unowned 2 days this way (learning f83a7031).

${list}

For each one:
1. Re-read the whole thread (agentmail get_thread on ${INBOX}) AND the earlier exchange on the same subject. Evan often answers in a session, not by email: also run mem_corpus_search index=sessions and mem_recall on the subject. Look for an earlier approval that already covers what the ask asks. That was the #916 failure: Evan's 12/07 "just do with them what you think best" already covered the remainder.
   If events have already settled it with no reply needed (the PR merged, the commit shipped, the work is done), record that with /opt/homebrew/bin/node /Users/evan/memory/Sonata/scripts/waiting-on-evan.mjs --dismiss <full thread id> --why '<what settled it, with the sha/PR/memory id>' and go to the next thread. Send Evan nothing about it.
   Also check calendar_upcoming and mem_task_search for a trigger or task on the same topic that names it differently (the sweep matches only thread id, #refs and subject). If one already holds the ask, calendar_update/mem_task_patch it to add the thread id to its prompt, so the sweep sees it as owned, and go to the next thread.
2. If an approval covers it: proceed under it (do the work, or file ONE pending task that does, quoting the approval and its date). Tell Evan in ONE plain line on that thread that it is going ahead under his earlier answer.
3. If none covers it: calendar_create ONE one-shot trigger (no recurrence) at the hold end above. Its prompt must name the thread id(s) and say: re-read the thread; if Evan has replied, follow the reply; otherwise send ONE plain re-ask (open with what changes for him, in plain words; send it as a fresh "Re:" email_send with the same subject, because the self-reply hook blocks email_reply on our own message). Before writing "only you can", check that it is true; if we could do it with his OK, ask for the OK. The re-ask must say what happens if he doesn't answer, and that is always the no-action result ("If I don't hear back, it stays as it is, which means <cost>"), and end with the sentence "${PARKED_PHRASE} unless something changes." (the sweep reads that as parked and never raises the thread again). Then mem_store a "parked with Evan" note (for an open security exposure it lists what would count as a change) and stop, with no further asks or triggers. If several hold ends have already passed, use ONE trigger that sends ONE combined re-ask listing them, not one email each; that email must end with a line "Threads: " plus the first 8 characters of each thread id, comma-separated, after the sentence above, so the sweep can see each one is parked.
4. Do NOT email Evan from this task except the one-line note in step 2, and keep that note free of questions. Complete this task listing, per thread, the approval found (quoted, dated) or the trigger id.`;
  if (DRY_RUN) { console.log(`DRY RUN task: ${title}\n${prompt}`); return; }
  const res = await fetch(`${SONATA_API}/api/task/`, {
    method: "POST", headers: { "Content-Type": "application/json" }, signal: AbortSignal.timeout(HTTP_TIMEOUT_MS),
    body: JSON.stringify({ title, prompt, source: "live", status: "pending", priority: "normal", project: "sonata", tags: ["waiting-on-evan", "automated"] }),
  });
  const body = await res.text();
  if (!res.ok) throw new Error(`task create → HTTP ${res.status}: ${body.slice(0, 300)}`);
  console.log(`act: filed pending task ${body.trim().replace(/\s+/g, " ")}`);
}

// ---------- main ----------

// Cases are listed in full under --self-test; a normal run lists only failures,
// so the scheduler's 1500-byte tail keeps the orphans and the act line.
function printSelfTest(st, verbose = SELF_TEST_ONLY) {
  for (const r of st.results.filter((x) => verbose || !x.ok)) console.log(`  ${r.ok ? "ok  " : "FAIL"} ${r.name}: expected ${r.expect}, got ${r.got} (${r.detail})`);
  console.log(st.ok
    ? `SELF-TEST OK ${st.results.length}/${st.results.length} (${st.results.filter((r) => r.name.startsWith("page: ")).length} for the parked page): the #916 ask ("${st.askLine}") with the 12/09 14:25Z owners is ORPHAN once past 48h, and owned once leg 2b names #916`
    : `SELF-TEST FAILED ${st.results.filter((r) => r.ok).length}/${st.results.length}`);
}

async function main() {
  if (args.has("--dismiss")) dismiss(process.argv.slice(2));
  const broken = [];
  let st;
  try { st = selfTest(); } catch (e) { st = { ok: false, results: [] }; broken.push(`self-test could not run: ${e.message}`); }
  if (SELF_TEST_ONLY) {
    printSelfTest(st);
    for (const b of broken) console.log(`BROKEN: ${b}`);
    process.exit(st.ok && !broken.length ? 0 : 2);
  }
  if (!st.ok && st.results.length) broken.push("self-test failed");

  const now = Date.now();
  const since = now - WINDOW_DAYS * DAY_MS;
  let judged = [];
  let superseded = 0;
  let control = null;
  let parked = null;
  try {
    const am = agentmail(agentmailKey());
    const page = readParkedPage();
    const pageSince = Math.min(since, page ? page.swept - DAY_MS : now - FIRST_LOOKBACK_DAYS * DAY_MS);
    const [sent, received, owners] = await Promise.all([am.messages("sent", pageSince), am.messages("received", pageSince), loadOwners()]);
    const allToEvan = sent.filter((m) => isFrom(m, INBOX) && isTo(m, EVAN));
    const allFromEvan = received.filter((m) => isFrom(m, EVAN));
    const toEvan = allToEvan.filter((m) => ts(m) >= since);
    const fromEvan = allFromEvan.filter((m) => ts(m) >= since);
    const threads = await fetchThreads(am, allToEvan.map((m) => m.thread_id));
    const fullOf = (m) => threads.get(m.thread_id).messages?.find((x) => x.message_id === m.message_id);

    const groups = new Map();
    for (const m of toEvan) {
      const k = normSubject(m.subject) || m.thread_id;
      if (!groups.has(k)) groups.set(k, []);
      groups.get(k).push(m);
    }
    const fulls = [];
    for (const msgs of groups.values()) {
      msgs.sort((a, b) => ts(b) - ts(a));
      superseded += msgs.length - 1;
      const newest = msgs[0];
      const full = fullOf(newest);
      if (!full) { broken.push(`message ${newest.message_id} not found in thread ${newest.thread_id}`); continue; }
      fulls.push(full);
    }
    // A combined re-ask is the newest message of its own subject, so it is in fulls.
    const parkers = fulls.filter((m) => PARKED_RE.test(bodyOf(m)));
    const dismissed = loadDismissed();
    judged = fulls.map((m) => judge(m, fromEvan, owners, now, parkers, dismissed));

    const bodies = allToEvan.map((m) => fullOf(m) ?? (broken.push(`message ${m.message_id} not found in thread ${m.thread_id}`), null)).filter(Boolean);
    parked = { ...mergeParked(page?.rows ?? [], bodies, allFromEvan, dismissed), first: !page, since: pageSince, read: bodies.length };

    const ct = await am.thread(CONTROL_THREAD);
    const ctEvan = (ct.messages ?? []).filter((m) => isFrom(m, EVAN));
    const ctAsks = (ct.messages ?? []).filter((m) => isFrom(m, INBOX) && isTo(m, EVAN)).map((m) => judge(m, ctEvan, [], now));
    control = ctAsks.find((j) => j.status === "answered" && j.asks.length > 0) ?? null;
    if (!control) broken.push(`CONTROL thread ${CONTROL_THREAD.slice(0, THREAD_PREFIX_LEN)}: no Sona ask judged answered (${ctAsks.length} Sona→Evan messages, ${ctEvan.length} from Evan)`);
    console.log(`waiting-on-evan ${iso(now)} | window ${WINDOW_DAYS}d | ${toEvan.length} Sona→Evan messages in ${groups.size} subjects (${superseded} superseded by a newer send) | ${fromEvan.length} from Evan | ${owners.length} task/calendar owners`);
  } catch (e) {
    broken.push(e.message);
  }

  const order = { ORPHAN: 0, owned: 1, "too-new": 2, parked: 3, resolved: 4, answered: 5, "no-ask": 6 };
  judged.sort((a, b) => order[a.status] - order[b.status] || ts(b.msg) - ts(a.msg));
  console.log("AUDIT (newest Sona message per subject):");
  for (const j of judged) {
    console.log(`  [${j.status}] ${j.msg.timestamp.slice(0, 16)}Z ${j.msg.thread_id.slice(0, THREAD_PREFIX_LEN)} "${j.msg.subject.slice(0, 70)}" — ${j.detail}`);
  }
  const orphans = judged.filter((j) => j.status === "ORPHAN");
  if (orphans.length) {
    console.log(`ORPHANS (${orphans.length}):`);
    for (const o of orphans) {
      console.log(`- thread ${o.msg.thread_id} | sent ${o.msg.timestamp} | "${o.msg.subject}"\n    ask: "${o.asks.at(-1).slice(0, ASK_PRINT_LEN)}"${o.refs.length ? ` (refs ${o.refs.join(", ")})` : ""}`);
    }
  } else console.log("ORPHANS: none");

  if (ACT && orphans.length && !broken.length) {
    try { await fileTask(orphans, now); } catch (e) { broken.push(`act failed: ${e.message}`); }
  }

  if (parked) {
    console.log(`PARKED PAGE${parked.first ? " (first run)" : ""}: ${parked.found} parked ask(s) in ${parked.read} messages since ${iso(parked.since).slice(0, 10)}; ${parked.rows.length} open, ${parked.removed.length} removed, ${parked.settled.length} already settled`);
    printParked("REMOVED", parked.removed);
    if (parked.first) printParked("already settled", parked.settled);
    if (broken.length || DRY_RUN) console.log(`  page NOT written (${broken.length ? "broken run" : "dry run"})`);
    else {
      try { writeParkedPage(parked.rows, now); console.log(`  wrote ${PARKED_PAGE_PATH}`); } catch (e) { broken.push(`parked page not written: ${e.message}`); }
    }
  }

  const counts = Object.keys(order).map((s) => `${judged.filter((j) => j.status === s).length} ${s}`).join(", ");
  console.log(`summary: ${counts}`);
  printSelfTest(st);
  for (const b of broken) console.log(`BROKEN: ${b}`);
  console.log(control
    ? `CONTROL OK: thread ${CONTROL_THREAD.slice(0, THREAD_PREFIX_LEN)} ask of ${control.msg.timestamp} ("${control.asks.at(-1).slice(0, 90)}") judged answered (${control.detail})`
    : `CONTROL FAILED: thread ${CONTROL_THREAD.slice(0, THREAD_PREFIX_LEN)} was not judged answered: the reply lookup is broken`);
  process.exit(broken.length ? 2 : orphans.length ? 1 : 0);
}

main().catch((e) => { console.log(`BROKEN: ${e.stack || e.message}`); process.exit(2); });
