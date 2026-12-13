#!/usr/bin/env node
/**
 * dropped-one-shots.mjs — finds one-shot calendar events the scheduler dropped.
 *
 * Why: SchedulerActor skips an enabled one-shot when its scheduledAt AND its
 * createdAt are both more than 1h past (staleThresholdSeconds). It logs a
 * warning and changes nothing: the row stays enabled and calendar_upcoming hides
 * it. Two triggers due 11/22 15:00Z, inside the 11/21–11/23 outage, were lost
 * that way and nobody noticed for 20 days (memory 224f2de4).
 *
 * This reads state, not an event, so an outage only delays it to the next run.
 * It can't report while Sonata itself is down.
 *
 * READ ONLY, except --act, which files ONE pending mem_task naming the events
 * and records them in a local ledger. The same (event, scheduledAt) is not filed
 * again for REFILE_HOURS. It never re-arms, runs or disables an event: the
 * premise of a late trigger has to be re-read first, and that is the task's job.
 *
 * Exit codes: 0 none dropped, 1 dropped events found, 2 the check is broken.
 *
 * Usage:
 *   node dropped-one-shots.mjs               report only
 *   node dropped-one-shots.mjs --act         report + file the task (scheduler)
 *   node dropped-one-shots.mjs --self-test   pure cases only, no network
 *   DROPPED_ONE_SHOTS_DRY_RUN=1 ... --act    print the task instead of filing it
 *
 * SCHEDULER: job dropped-one-shots-hourly runs this with --act.
 */
import fs from "node:fs";
import path from "node:path";
import os from "node:os";

const SONATA_API = process.env.SONATA_API || "http://localhost:3211";
const LEDGER_PATH = process.env.DROPPED_ONE_SHOTS_LEDGER || path.join(os.homedir(), ".sonata", "state", "dropped-one-shots-filed.json");
const DRY_RUN = process.env.DROPPED_ONE_SHOTS_DRY_RUN === "1";
const HOUR_MS = 3_600_000;
// Must match SchedulerActor.staleThresholdSeconds.
const STALE_MS = HOUR_MS;
const REFILE_HOURS = 48;
const CALENDAR_LIMIT = 100_000;
const HTTP_TIMEOUT_MS = 30_000;
const TASK_TITLE_PREFIX = "Dropped one-shot trigger(s):";

const args = new Set(process.argv.slice(2));
const iso = (ms) => new Date(ms).toISOString().replace(/\.\d{3}Z$/, "Z");

/** The scheduler's own drop rule. A missing createdAt counts as old there too. */
function isDropped(e, now) {
  const oneShot = !e.recurrence;
  const createdOld = e.createdAt == null || Number(e.createdAt) < now - STALE_MS;
  return Boolean(e.enabled) && oneShot && Number(e.scheduledAt) < now - STALE_MS && createdOld;
}

function toFile(dropped, ledger, now) {
  return dropped.filter((e) => {
    const prior = ledger[e._id];
    return !(prior && prior.scheduledAt === Number(e.scheduledAt) && now - prior.filedAt < REFILE_HOURS * HOUR_MS);
  });
}

function selfTest() {
  const now = Date.parse("2026-11-23T14:20:00Z");
  const due = Date.parse("2026-11-22T15:00:00Z");
  const old = Date.parse("2026-11-10T00:00:00Z");
  const base = { _id: "x", enabled: true, scheduledAt: due, createdAt: old };
  const cases = [
    ["75f0e839's state after the outage is dropped", isDropped(base, now), true],
    ["a missing createdAt counts as old", isDropped({ ...base, createdAt: null }, now), true],
    ["disabled is not dropped", isDropped({ ...base, enabled: false }, now), false],
    ["recurring is not dropped", isDropped({ ...base, recurrence: "0 15 * * *" }, now), false],
    ["30 min past due still fires", isDropped({ ...base, scheduledAt: now - HOUR_MS / 2 }, now), false],
    ["created 10 min ago with a past time still fires", isDropped({ ...base, createdAt: now - HOUR_MS / 6 }, now), false],
    ["future is not dropped", isDropped({ ...base, scheduledAt: now + HOUR_MS }, now), false],
    ["not filed before: file", toFile([base], {}, now).length, 1],
    ["filed 1h ago: don't refile", toFile([base], { x: { scheduledAt: due, filedAt: now - HOUR_MS } }, now).length, 0],
    ["filed 3 days ago, still dropped: refile", toFile([base], { x: { scheduledAt: due, filedAt: now - 72 * HOUR_MS } }, now).length, 1],
    ["re-armed and dropped again: file", toFile([base], { x: { scheduledAt: due - HOUR_MS, filedAt: now - HOUR_MS } }, now).length, 1],
  ].map(([name, got, want]) => ({ name, got, want, ok: got === want }));
  for (const c of cases.filter((x) => !x.ok || args.has("--self-test"))) console.log(`  ${c.ok ? "ok  " : "FAIL"} ${c.name}: expected ${c.want}, got ${c.got}`);
  const ok = cases.every((c) => c.ok);
  console.log(`SELF-TEST ${ok ? "OK" : "FAILED"} ${cases.filter((c) => c.ok).length}/${cases.length}`);
  return ok;
}

function loadLedger() {
  try { return JSON.parse(fs.readFileSync(LEDGER_PATH, "utf8")); } catch (e) {
    if (e.code === "ENOENT") return {};
    throw new Error(`ledger ${LEDGER_PATH} unreadable: ${e.message}`);
  }
}

async function loadEvents() {
  const url = `${SONATA_API}/api/calendar/all?limit=${CALENDAR_LIMIT}`;
  const res = await fetch(url, { signal: AbortSignal.timeout(HTTP_TIMEOUT_MS) });
  if (!res.ok) throw new Error(`calendar/all → HTTP ${res.status}: ${(await res.text()).slice(0, 200)}`);
  const rows = await res.json();
  if (!Array.isArray(rows)) throw new Error("calendar/all did not return an array");
  if (rows.length >= CALENDAR_LIMIT) throw new Error(`calendar/all returned ${rows.length} rows (= limit); can't prove absence`);
  return rows;
}

async function fileTask(events, now) {
  const list = events.map((e, i) => `${i + 1}. ${e._id} "${e.title}", due ${iso(Number(e.scheduledAt))}, created ${e.createdAt == null ? "unknown" : iso(Number(e.createdAt))}`).join("\n");
  const title = `${TASK_TITLE_PREFIX} ${events.length} never ran (${iso(now).slice(0, 16)}Z)`;
  const prompt = `The hourly check /Users/evan/memory/Sonata/scripts/dropped-one-shots.mjs found one-shot calendar events that came due while Sonata was down or asleep. The scheduler drops a one-shot that is more than 1h late: the row still says enabled, but it will never run by itself.

${list}

For each one:
1. Read its full prompt (calendar_all, match the id). Check that it really didn't run: lastRunAt and runCount on the row, and mem_recent / AgentMail around its due time for what it was meant to do.
2. Re-read its premise against live state NOW. It is late, so the thing it checks or sends may be done, moot or wrong.
3. Still needed and safe late: calendar_update scheduledAt to 10 minutes from now, and add one line to the top of its prompt: "LATE: was due <time>, dropped in an outage; premise re-checked <time>". No longer needed: calendar_disable it. Don't carry out its work from this task, and don't email anyone about it unless its own prompt would have.
4. If its check partner was dropped too (an act and its verification often sit minutes apart), settle both together.
Complete this task listing, per id, what you found and whether you re-armed or disabled it.`;
  if (DRY_RUN) { console.log(`DRY RUN task: ${title}\n${prompt}`); return; }
  const res = await fetch(`${SONATA_API}/api/task/`, {
    method: "POST", headers: { "Content-Type": "application/json" }, signal: AbortSignal.timeout(HTTP_TIMEOUT_MS),
    body: JSON.stringify({ title, prompt, source: "live", status: "pending", priority: "high", project: "sonata", tags: ["dropped-one-shot", "automated"] }),
  });
  const body = await res.text();
  if (!res.ok) throw new Error(`task create → HTTP ${res.status}: ${body.slice(0, 300)}`);
  const ledger = loadLedger();
  for (const e of events) ledger[e._id] = { scheduledAt: Number(e.scheduledAt), filedAt: now };
  fs.mkdirSync(path.dirname(LEDGER_PATH), { recursive: true });
  fs.writeFileSync(LEDGER_PATH, JSON.stringify(ledger, null, 2) + "\n");
  console.log(`act: filed pending task ${body.trim().replace(/\s+/g, " ")}`);
}

async function main() {
  const testOk = selfTest();
  if (args.has("--self-test")) process.exit(testOk ? 0 : 2);
  if (!testOk) process.exit(2);

  const now = Date.now();
  const rows = await loadEvents();
  // An empty or reshaped response would read as "none dropped", so prove the
  // rows carry the fields the rule needs before trusting a zero.
  const armed = rows.filter((e) => e.enabled === true && Number.isFinite(Number(e.scheduledAt)) && Number(e.scheduledAt) > now);
  if (!armed.length) throw new Error(`CONTROL FAILED: ${rows.length} events, none enabled with a future time; can't trust a zero`);

  const dropped = rows.filter((e) => isDropped(e, now));
  for (const e of dropped) console.log(`DROPPED ${e._id} due ${iso(Number(e.scheduledAt))} "${String(e.title).slice(0, 100)}"`);
  const fresh = toFile(dropped, loadLedger(), now);
  if (args.has("--act") && fresh.length) await fileTask(fresh, now);
  console.log(`dropped-one-shots ${iso(now)}: ${dropped.length} dropped (${fresh.length} not filed in the last ${REFILE_HOURS}h) | CONTROL OK: ${armed.length} armed of ${rows.length} events`);
  process.exit(dropped.length ? 1 : 0);
}

main().catch((e) => { console.log(`BROKEN: ${e.message}`); process.exit(2); });
