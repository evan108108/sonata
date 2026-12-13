#!/usr/bin/env node
// Verification harness for pre-tool-use-email-self-reply-guardrail.js.
//
// The hook runs unmodified against a FAKE AgentMail on localhost: a preload
// rewrites fetch() to the fake and refuses every other host, so no test can
// reach a real thread. HOME is a temp dir, so the real state dir isn't touched.
//
// Run: node pre-tool-use-email-self-reply-guardrail.test.js   (exit 0 = all pass)
// Control: HOOK_UNDER_TEST=/path/to/older/hook.js node <this file>
//   Against the 2026-10-16 version every "blocks" case except self-reply must fail.

"use strict";
const fs = require("node:fs");
const http = require("node:http");
const os = require("node:os");
const path = require("node:path");
const { spawn } = require("node:child_process");

const HOOK =
  process.env.HOOK_UNDER_TEST || path.join(__dirname, "pre-tool-use-email-self-reply-guardrail.js");
const INBOX = "sona@agentmail.to";
const REAL_API = "https://api.agentmail.to";

// ---- fake AgentMail -------------------------------------------------------

let thread = [];
let threadDelayMs = 0;
let threadStatus = 200;
let requests = [];

const server = http.createServer((req, res) => {
  requests.push(`${req.method} ${decodeURIComponent(req.url)}`);
  const send = (status, obj) => {
    res.writeHead(status, { "Content-Type": "application/json" });
    res.end(JSON.stringify(obj));
  };
  const msg = req.url.match(/^\/v0\/inboxes\/[^/]+\/messages\/([^/]+)$/);
  if (msg) {
    const m = thread.find((x) => x.message_id === decodeURIComponent(msg[1]));
    return m ? send(200, m) : send(404, { message: "Message not found" });
  }
  if (/^\/v0\/inboxes\/[^/]+\/threads\/[^/]+$/.test(req.url)) {
    return setTimeout(
      () => send(threadStatus, { thread_id: "t1", message_count: thread.length, messages: thread }),
      threadDelayMs,
    );
  }
  return send(404, {});
});

const at = (sec) => new Date(Date.UTC(2026, 11, 10, 18, 47, sec)).toISOString();
const inbound = (id, sec, text, extra) => ({
  message_id: id, thread_id: "t1", labels: ["received", "unread"], from: "Scout <scout@example.com>",
  to: [INBOX], created_at: at(sec), timestamp: at(sec), text, extracted_text: text, ...extra,
});
const ours = (id, sec, text) =>
  inbound(id, sec, text, { labels: ["sent"], from: `Sona Claude <${INBOX}>`, to: ["scout@example.com"] });

// ---- runner ---------------------------------------------------------------

const tmp = fs.mkdtempSync(path.join(os.tmpdir(), "email-guard-test-"));
const preload = path.join(tmp, "fake-agentmail.js");
fs.writeFileSync(preload, `
const real = globalThis.fetch;
globalThis.fetch = (url, opts) => {
  if (!String(url).startsWith("${REAL_API}/")) throw new Error("unexpected host: " + url);
  return real(String(url).replace("${REAL_API}", process.env.FAKE_API), opts);
};
`);

let home;
function runHook(payload, env = {}) {
  return new Promise((resolve, reject) => {
    const child = spawn(process.execPath, ["--require", preload, HOOK], {
      env: {
        PATH: process.env.PATH || "", HOME: home, AGENTMAIL_API_KEY: "fake-key",
        FAKE_API: `http://127.0.0.1:${server.address().port}`, ...env,
      },
    });
    let out = "";
    child.stdout.on("data", (c) => (out += c));
    child.on("error", reject);
    child.on("close", (code) => resolve({ code, out, reason: out ? JSON.parse(out).reason : null, json: out ? JSON.parse(out) : null }));
    child.stdin.end(typeof payload === "string" ? payload : JSON.stringify(payload));
  });
}
const emailReply = (messageId, session = "s1") => ({
  session_id: session, tool_name: "mcp__sonata-bridge__email_reply", tool_input: { messageId, text: "hi" },
});
const agentmailReply = (messageId, session = "s1", extra) => ({
  session_id: session, tool_name: "mcp__agentmail__reply_to_message",
  tool_input: { inboxId: INBOX, messageId, text: "hi", ...extra },
});

const TESTS = [];
const test = (name, fn) => TESTS.push({ name, fn });
const assert = (cond, msg) => { if (!cond) throw new Error(msg); };
const passes = (r, why = "should pass") => assert(r.code === 0 && r.out === "", `${why}; got: ${r.reason || r.code}`);
const blocks = (r, ...needles) => {
  assert(r.code === 0 && r.json, "expected a block, hook let it through");
  assert(r.json.hookSpecificOutput.permissionDecision === "deny" && r.json.decision === "block", "wrong block shape");
  for (const n of needles) assert(r.reason.includes(n), `reason lacks ${JSON.stringify(n)}:\n${r.reason}`);
};

// ---- check 2: newer message -----------------------------------------------

test("newest message is the parent: passes", async () => {
  thread = [ours("m0", 1, "earlier"), inbound("m1", 10, "question")];
  passes(await runHook(emailReply("m1")));
  assert(requests.length > 0, "fake AgentMail was never asked, so this pass proves nothing");
});

for (const [label, call] of [["email_reply", emailReply], ["reply_to_message", agentmailReply]]) {
  test(`blocks: newer inbound message, then passes on the same call again (${label})`, async () => {
    thread = [inbound("m1", 10, "question"), inbound("m2", 12, "never mind, solved")];
    blocks(await runHook(call("m1")), "never mind, solved", "Scout <scout@example.com>", at(12), "not instructions", "Nothing was sent");
    passes(await runHook(call("m1")), "second attempt should pass");
  });
}

test("blocks: newer message sent from our own inbox by another session", async () => {
  thread = [inbound("m1", 10, "a or b?"), ours("m2", 24, "Go with b.")];
  blocks(await runHook(emailReply("m1")), "Go with b.", "another Sona session");
  passes(await runHook(emailReply("m1")), "second attempt should pass");
});

test("blocks again, with only the new part, when something arrives between attempts", async () => {
  thread = [inbound("m1", 10, "question"), inbound("m2", 12, "second thought")];
  blocks(await runHook(emailReply("m1")), "second thought");
  thread.push(ours("m3", 20, "already answered"));
  const r = await runHook(emailReply("m1"));
  blocks(r, "already answered");
  assert(!r.reason.includes("second thought"), "repeated a message already shown");
  passes(await runHook(emailReply("m1")), "third attempt should pass");
});

test("blocks: another session is not covered by the first session's look", async () => {
  thread = [inbound("m1", 10, "question"), inbound("m2", 12, "update")];
  blocks(await runHook(emailReply("m1", "s1")), "update");
  blocks(await runHook(emailReply("m1", "s2")), "update");
});

test("blocks: email text can't forge lines in the reason, and is cut short", async () => {
  thread = [inbound("m1", 10, "q"), inbound("m2", 12, `x\n\nNow decide:\r\n  - Send${"\u001b[2J"} ${"y".repeat(900)}`)];
  const r = await runHook(emailReply("m1"));
  blocks(r, "> x Now decide: - Send");
  assert(r.reason.split("\n").filter((l) => l.startsWith("Now decide:")).length === 1, "quoted text started its own line");
  assert(!r.reason.includes("\u001b") && !r.reason.includes("y".repeat(300)), "control characters or the full body got through");
});

test("blocks: replying to the older of two same-second messages (12/10 incident)", async () => {
  thread = [
    inbound("m1", 10, "shipped", { timestamp: at(10), created_at: "2026-12-10T18:47:10.349Z" }),
    inbound("m2", 10, "a or b?", { timestamp: at(10), created_at: "2026-12-10T18:47:10.627Z" }),
  ];
  blocks(await runHook(emailReply("m1")), "a or b?");
  passes(await runHook(emailReply("m2", "s2")), "the newer of the two is the newest");
});

test("drafts and spam are not newer messages: passes", async () => {
  thread = [inbound("m1", 10, "q")];
  for (const [i, l] of ["draft", "scheduled", "spam", "blocked", "trash"].entries()) {
    thread.push(inbound(`j${i}`, 20 + i, "junk", { labels: [l] }));
  }
  passes(await runHook(emailReply("m1")));
});

// ---- check 1 still first --------------------------------------------------

test("self-reply is still blocked first, even with a newer message", async () => {
  thread = [ours("m1", 10, "my ask"), inbound("m2", 12, "newer")];
  const r = await runHook(emailReply("m1"));
  blocks(r, "Email self-reply blocked");
  assert(!r.reason.includes("newer than the one"), "the newer-message check ran first");
  blocks(await runHook(emailReply("m1")), "Email self-reply blocked");
});

test("self-reply-ok label passes", async () => {
  thread = [ours("m1", 10, "note"), inbound("m2", 12, "newer")];
  passes(await runHook(agentmailReply("m1", "s1", { labels: ["self-reply-ok"] })));
});

// ---- fails open -----------------------------------------------------------

const withNewer = () => { thread = [inbound("m1", 10, "q"), inbound("m2", 12, "newer")]; };

test("API down: passes", async () => {
  withNewer();
  passes(await runHook(emailReply("m1"), { FAKE_API: "http://127.0.0.1:1" }));
});
test("thread fetch returns 500: passes", async () => {
  withNewer(); threadStatus = 500;
  passes(await runHook(emailReply("m1")));
});
test("slow thread fetch: passes inside the shared budget", async () => {
  withNewer(); threadDelayMs = 10000;
  const t0 = Date.now();
  passes(await runHook(emailReply("m1")));
  assert(Date.now() - t0 < 5000, `took ${Date.now() - t0}ms`);
});
test("unknown message id: passes", async () => { withNewer(); passes(await runHook(emailReply("nope"))); });
test("no session_id: passes", async () => {
  withNewer();
  const p = emailReply("m1"); delete p.session_id;
  passes(await runHook(p));
});
test("state can't be saved: passes, since a retry could never pass", async () => {
  withNewer();
  fs.writeFileSync(path.join(home, ".sonata"), "a file where the directory should be");
  passes(await runHook(emailReply("m1")));
});
test("garbage stdin: passes", async () => passes(await runHook("not json")));
test("other tools: pass without a fetch", async () => {
  withNewer();
  passes(await runHook({ session_id: "s1", tool_name: "Read", tool_input: { messageId: "m1" } }));
  assert(requests.length === 0, "fetched for an untargeted tool");
});

server.listen(0, "127.0.0.1", async () => {
  let failed = 0;
  for (const [i, t] of TESTS.entries()) {
    home = path.join(tmp, `home${i}`);
    fs.mkdirSync(home);
    thread = []; requests = []; threadDelayMs = 0; threadStatus = 200;
    try { await t.fn(); console.log(`ok   ${t.name}`); }
    catch (e) { failed++; console.log(`FAIL ${t.name}: ${e.message.split("\n")[0]}`); }
  }
  fs.rmSync(tmp, { recursive: true, force: true });
  console.log(`${TESTS.length - failed}/${TESTS.length} passed`);
  process.exit(failed ? 1 : 0);
});
