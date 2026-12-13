#!/usr/bin/env node
/**
 * PreToolUse Hook — Email Self-Reply Guardrail (2026-10-16, daily-learnings idea 164dd88c)
 *
 * Blocks a reply whose parent message was SENT by the replying inbox. AgentMail
 * resolves the recipient of such a reply to the sender itself, so the mail lands
 * in our own inbox, the send still reports success, and the human never sees it.
 *
 * Why a hook and not another rule: the rule has been on the learnings wiki since
 * 2026-08-03 (a retraction to Evan that never arrived), and it recurred on
 * 2026-10-15: a permission ask to Evan went only to sona@agentmail.to and three
 * instances read 13 hours of "silence" as his answer (memory 781b3028). A rule in
 * a file nothing reads at send time does not fire; this check runs at the send.
 *
 * Targets: mcp__agentmail__reply_to_message and mcp__sonata-bridge__email_reply.
 * Detection: GET the parent message from AgentMail and check its `labels` for
 * "sent" (or its `from` address equal to the replying inbox).
 *
 * ESCAPE HATCHES (a self-reply is sometimes intended, e.g. a note-to-thread):
 *   labels: ["self-reply-ok"] on reply_to_message. Labels are inbox metadata and
 *     are not delivered to recipients.
 *   CLAUDE_ALLOW_SELF_REPLY=1 per session.
 *
 * Fails open on any internal error, missing key, timeout or non-200 fetch. A
 * guardrail that wedges every reply is worse than the mistake it guards.
 */

"use strict";

const fs = require("fs");

const TARGETED_TOOLS = new Set([
  "mcp__agentmail__reply_to_message",
  "mcp__sonata-bridge__email_reply",
]);
const DEFAULT_INBOX = "sona@agentmail.to";
const OVERRIDE_LABEL = "self-reply-ok";
const ENV_FILE = "/Users/evan/memory/.env";
const API_BASE = "https://api.agentmail.to/v0";
const FETCH_TIMEOUT_MS = 3500;

function pass() {
  process.exit(0);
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
  process.exit(0);
}

function apiKey() {
  if (process.env.AGENTMAIL_API_KEY) return process.env.AGENTMAIL_API_KEY;
  try {
    const m = fs.readFileSync(ENV_FILE, "utf8").match(/^AGENTMAIL_API_KEY=["']?([^"'\n]+)/m);
    return m ? m[1].trim() : null;
  } catch {
    return null;
  }
}

function addressOf(s) {
  const m = String(s || "").match(/<([^>]+)>/);
  return (m ? m[1] : String(s || "")).trim().toLowerCase();
}

async function main(raw) {
  let payload;
  try {
    payload = JSON.parse(raw);
  } catch {
    return pass();
  }
  const toolName = payload.tool_name;
  if (!TARGETED_TOOLS.has(toolName)) return pass();
  const input = payload.tool_input && typeof payload.tool_input === "object" ? payload.tool_input : {};

  if (process.env.CLAUDE_ALLOW_SELF_REPLY === "1") return pass();
  if (Array.isArray(input.labels) && input.labels.includes(OVERRIDE_LABEL)) {
    process.stderr.write(`[email-self-reply-guardrail] OVERRIDE label on ${toolName}\n`);
    return pass();
  }

  const inbox = String(input.inboxId || input.inbox || DEFAULT_INBOX).trim();
  const messageId = String(input.messageId || "").trim();
  const key = apiKey();
  if (!messageId || !key) return pass();

  let parent;
  try {
    const ctl = new AbortController();
    const t = setTimeout(() => ctl.abort(), FETCH_TIMEOUT_MS);
    const res = await fetch(
      `${API_BASE}/inboxes/${encodeURIComponent(inbox)}/messages/${encodeURIComponent(messageId)}`,
      { headers: { Authorization: `Bearer ${key}` }, signal: ctl.signal },
    );
    clearTimeout(t);
    if (!res.ok) return pass();
    parent = await res.json();
  } catch {
    return pass();
  }

  const labels = Array.isArray(parent.labels) ? parent.labels : [];
  const fromSelf = labels.includes("sent") || addressOf(parent.from) === addressOf(inbox);
  if (!fromSelf) return pass();

  const to = Array.isArray(parent.to) ? parent.to.join(", ") : String(parent.to || "");
  return block(
    [
      `Email self-reply blocked: message ${messageId} was SENT by ${inbox} (to: ${to}).`,
      `Replying to your own sent message addresses the reply to ${inbox} only. It reports`,
      `success and the other party never receives it (2026-08-03 and 2026-10-15 incidents).`,
      "",
      "To follow up with the other party, do one of these:",
      "  - reply to THEIR latest message on the thread (get_thread, pick a message whose from is not you), or",
      `  - send fresh: mcp__agentmail__send_message with to=[${to || "<recipient>"}] and subject "Re: <subject>".`,
      "",
      `If a self-addressed note really is intended, re-call reply_to_message with labels: ["${OVERRIDE_LABEL}"].`,
    ].join("\n"),
  );
}

let raw = "";
process.stdin.setEncoding("utf8");
process.stdin.on("data", (d) => (raw += d));
process.stdin.on("end", () => {
  main(raw).catch(() => pass());
});
