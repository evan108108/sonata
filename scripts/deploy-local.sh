#!/usr/bin/env bash
# deploy-local.sh — rebuild Sonata and deploy the new binary into the local
# /Applications/Sonata.app, then relaunch.
#
# Why this isn't just `cp`: SwiftPM puts the resource bundle (Sonata_Sonata.bundle)
# as a SIBLING of Contents/ at the .app root. That makes a naive in-place
# `codesign` fail with "unsealed contents present in the bundle root", and
# swapping the Mach-O without re-sealing leaves Contents/_CodeSignature pointing
# at the OLD binary's page hashes -> AMFI does cs_invalid_page -> SIGKILL the
# moment the app launches (POSIX 162 "Launchd job spawn failed", no stderr).
#
# Fix (mirrors deploy-scout's codesign discipline): move the resource bundle out
# of the app root, re-sign the whole .app (re-signs the main exec to plain adhoc
# AND regenerates CodeResources to match), then move the resource bundle back.
#
# Bridge port race: after a restart the in-app MCP server must re-bind :3211. If
# we relaunch before the old instance fully releases the port, the new instance
# comes up degraded ("Cannot reach Sonata server" in the Plugins tab). So we wait
# for :3211 to free before relaunch, and after launch poll :3211 and auto-restart
# once if it didn't bind.
#
# Live progress: when run in a terminal, the build phase shows an animated bar.
# When run non-interactively (backgrounded to a log), it prints plain build output.
# To watch a backgrounded run from another terminal:
#   ! /Users/evan/memory/Sonata/scripts/build-status.sh
#
# Usage:
#   ./scripts/deploy-local.sh                # swift build -c release + deploy + relaunch
#   ./scripts/deploy-local.sh --no-build     # deploy the existing .build/release binary
#   ./scripts/deploy-local.sh --no-launch    # swap the binary but don't relaunch
#   ./scripts/deploy-local.sh --skip-plugins # skip the managed-plugin drift check + rebuild
#   ./scripts/deploy-local.sh --check-holds  # list what would ship, check holds, exit (no build)
#   ./scripts/deploy-local.sh --release-hold <sha> --approval <id of Evan's reply>
#
# Holds: before building, the script lists every commit since the last deploy
# and stops if one is in deploy-holds.json (see scripts/deploy-hold-check.mjs).
#
# Managed-plugin drift: by default the script checks whether any registered
# plugin's source repo is ahead of the installed release at
# ~/.sonata/plugins/<name>/. Any drifted plugin is rebuilt and reinstalled
# via scripts/deploy-plugin-local.sh BEFORE the Sonata binary swap, so the
# running Sonata always matches the current source tree. --skip-plugins
# bypasses this (Sonata-only change, staged rollout, etc). A plugin that fails
# to build, or is HELD because reinstalling it would erase a live skill from an
# open PR branch, is reported at the end; it doesn't fail the deploy.
set -euo pipefail

REPO="/Users/evan/memory/Sonata"
APP="/Applications/Sonata.app"
BIN_DST="$APP/Contents/MacOS/Sonata"
BIN_SRC="$REPO/.build/release/Sonata"
RESOURCE_BUNDLE="$APP/Sonata_Sonata.bundle"
TMP_BUNDLE="/tmp/Sonata_Sonata.bundle.deploytmp"
BRIDGE_URL="http://localhost:3211/mcp"
RUNTIME_DIR="/Users/evan/memory/claude/runtime"
DEPLOY_RECORD="$RUNTIME_DIR/last-sonata-deploy.json"
DEPLOY_HOLDS="$RUNTIME_DIR/deploy-holds.json"
HOLD_RELEASE_LOG="$RUNTIME_DIR/deploy-hold-releases.jsonl"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

BUILD=1; LAUNCH=1; BAR=0
SKIP_PLUGINS=0
CHECK_HOLDS_ONLY=0
HOLD_ARGS=()
WANTS_VALUE=""
for a in "$@"; do
  if [ -n "$WANTS_VALUE" ]; then HOLD_ARGS+=("$WANTS_VALUE" "$a"); WANTS_VALUE=""; continue; fi
  case "$a" in
    --check-holds)  CHECK_HOLDS_ONLY=1 ;;
    --release-hold|--approval) WANTS_VALUE="$a" ;;
    --no-build)     BUILD=0 ;;
    --no-launch)    LAUNCH=0 ;;
    --bar|--live)   BAR=1 ;;   # force the animated build bar even without a TTY
    --skip-plugins) SKIP_PLUGINS=1 ;;
    -h|--help)   sed -n '1,39p' "$0"; exit 0 ;;
    *) echo "unknown flag: $a" >&2; exit 2 ;;
  esac
done
[ -z "$WANTS_VALUE" ] || { echo "$WANTS_VALUE needs a value" >&2; exit 2; }

# A non-zero exit here (held, unknown, or no node) stops the deploy via set -e.
hold_check() {
  node "$SCRIPT_DIR/deploy-hold-check.mjs" --target local --repo "$REPO" --record "$DEPLOY_RECORD" \
    --holds "$DEPLOY_HOLDS" --log "$HOLD_RELEASE_LOG" \
    ${HOLD_ARGS[@]+"${HOLD_ARGS[@]}"} "$@"
}
if [ "$CHECK_HOLDS_ONLY" -eq 1 ]; then hold_check --dry-run; exit 0; fi

# Plugin drift check runs AFTER Sonata is confirmed healthy at the bottom
# of the script — see the "managed-plugin drift" block near EOF. The check
# needs the bridge up so plugin_install can be called, and putting it
# after the swap+relaunch means it always has a running Sonata to talk to.

# The new binary is staged next to the old one (same dir = same volume, so the
# final `mv` is an atomic rename). 2026-11-19: a plain `cp` onto $BIN_DST was
# SIGKILLed mid-write and left a 36 MiB half-binary macOS refused to open.
BIN_STAGE="$APP/Contents/MacOS/.Sonata.deploy-new"
DEPLOY_LOCAL_EXIT_MARKER="==> deploy-local exit"

# Always restore the resource bundle to the app root, even if signing aborts,
# so a failed run never leaves the .app structurally broken. A leftover stage
# file in Contents/MacOS would break the next codesign seal, so drop it too.
restore_bundle() { [ -d "$TMP_BUNDLE" ] && mv "$TMP_BUNDLE" "$RESOURCE_BUNDLE" 2>/dev/null || true; }
# Set once Sonata has been quit and cleared again right before the launch
# loop: any failure in between (swap, rsync, codesign) would otherwise exit
# with Sonata down. 2026-11-21 12:37: the 782cf62 deploy's `mv` failed after
# the quit, exit 1, and Sonata stayed down ~45h until a manual launch.
RELAUNCH_ON_FAIL=0
# Only remove a stage file this run wrote: a run stopped by the hold check must
# not delete the binary another deploy has staged.
STAGED=0
on_exit() {
  local rc=$?
  restore_bundle
  if [ "$STAGED" -eq 1 ]; then rm -f "$BIN_STAGE"; fi
  if [ "$rc" -ne 0 ] && [ "$RELAUNCH_ON_FAIL" -eq 1 ]; then
    echo "==> deploy failed after quitting Sonata — relaunching whatever binary is installed" >&2
    open "$APP" || echo "ERROR: relaunch failed; Sonata is DOWN — open $APP by hand" >&2
  fi
  # The non-detached caller polls the log for this line to learn our exit code.
  if [ -n "${DEPLOY_LOCAL_DETACHED:-}" ]; then echo "$DEPLOY_LOCAL_EXIT_MARKER $rc"; fi
}
trap on_exit EXIT

# Run from a shell Sonata spawned (a worker, a Sonata terminal tab), this
# script quits its own ancestor: Sonata SIGTERMs its sessions, the session's
# claude SIGKILLs its in-flight Bash child, and the deploy dies wherever it is
# (2026-11-19 08:25, worker 786ee775: exit 137 mid-swap). So under Sonata we
# re-launch ourselves fully detached — perl fork + setsid + exec reparents the
# deploy to launchd, out of reach of both process-group kills and descendant
# tree walks — and just follow its log. If quitting Sonata kills this caller,
# the detached deploy carries on; its log path is printed first.
under_sonata() {
  local p=$$
  while [ "$p" -gt 1 ]; do
    p=$(ps -o ppid= -p "$p" 2>/dev/null | tr -d ' ')
    [ -n "$p" ] || return 1
    [ "$(ps -o command= -p "$p" 2>/dev/null)" = "$BIN_DST" ] && return 0
  done
  return 1
}

if [ -z "${DEPLOY_LOCAL_DETACHED:-}" ] && under_sonata; then
  # This caller owns no cleanup: the detached run stages, swaps and cleans up.
  # Disarm on_exit BEFORE forking. Bash runs an EXIT trap on SIGTERM/SIGHUP,
  # so a caller killed by Sonata's quit ran `rm -f $BIN_STAGE` and deleted the
  # detached run's staged binary between its cmp and its mv (2026-11-21 12:37,
  # log /tmp/sonata-deploy-local.50355.log: "mv: rename ... No such file").
  trap - EXIT
  SELF="$(cd "$(dirname "$0")" && pwd)/$(basename "$0")"
  DLOG="/tmp/sonata-deploy-local.$$.log"; : > "$DLOG"
  DEPLOY_LOCAL_DETACHED=1 /usr/bin/perl -MPOSIX=setsid -e '
    defined(my $pid = fork) or die "fork: $!";
    exit 0 if $pid;
    setsid() or die "setsid: $!";
    exec @ARGV or die "exec: $!";
  ' "$SELF" "$@" >> "$DLOG" 2>&1 < /dev/null
  echo "==> running under Sonata — deploy detached so quitting Sonata can't kill it"
  echo "==> log: $DLOG"
  tail -n +1 -f "$DLOG" &
  TAIL_PID=$!
  rc=""
  while [ -z "$rc" ]; do
    sleep 1
    rc=$(sed -n "s/^${DEPLOY_LOCAL_EXIT_MARKER} \([0-9][0-9]*\)$/\1/p" "$DLOG" | tail -1)
  done
  sleep 1; kill "$TAIL_PID" 2>/dev/null || true
  trap - EXIT
  exit "$rc"
fi

port_3211_bound() { lsof -nP -iTCP:3211 -sTCP:LISTEN >/dev/null 2>&1; }

# Server-up check: the bridge answering with ANY http code (even 401 for a bad
# token) means it bound :3211. Connection-refused (000) means it didn't.
bridge_up() {
  local code
  code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 4 -X POST "$BRIDGE_URL" \
    -H "Authorization: Bearer ${SONA_SESSION_ID:-probe}" \
    -H 'Content-Type: application/json' -H 'Accept: application/json, text/event-stream' \
    -d '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05","capabilities":{},"clientInfo":{"name":"deploy-local","version":"1"}}}' \
    2>/dev/null) || true
  [ -n "$code" ] && [ "$code" != "000" ]
}

# Anchored to Sonata's own command line: an unanchored `pkill -KILL -f "$BIN_DST"`
# also matches any shell whose command line merely mentions the binary path.
SONATA_CMD_RE="^${BIN_DST}( |\$)"
quit_app() {
  osascript -e 'tell application "Sonata" to quit' 2>/dev/null || true
  for _ in $(seq 1 15); do pgrep -f "$SONATA_CMD_RE" >/dev/null || break; sleep 1; done
  pkill -KILL -f "$SONATA_CMD_RE" 2>/dev/null || true
  for _ in $(seq 1 20); do port_3211_bound || break; sleep 1; done
}

# Animated build bar (terminal only). $1=build pid, $2=build log.
render_build() {
  local bpid=$1 log=$2 start si=0 maxm=0 bw=34
  start=$(date +%s)
  local SPIN='⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏' C_C=$'\033[36m' C_G=$'\033[32m' C_D=$'\033[2m' C_R=$'\033[0m'
  while kill -0 "$bpid" 2>/dev/null; do
    local sp=${SPIN:si++%${#SPIN}:1} e=$(( $(date +%s) - start ))
    local nm n m label
    nm=$(grep -oE '\[[0-9]+/[0-9]+\]' "$log" 2>/dev/null | tail -1 | tr -d '[]' || true)
    n=${nm%/*}; m=${nm#*/}
    label=$(grep -oE '\[[0-9]+/[0-9]+\][^[]*' "$log" 2>/dev/null | tail -1 | sed -E 's/\[[0-9]+\/[0-9]+\] *//' | cut -c1-36 || true)
    local pct=0 tag="compiling"
    if [ -n "${n:-}" ] && [ -n "${m:-}" ] && [ "$m" -gt 0 ]; then
      if [ "$m" -ge "$maxm" ]; then maxm=$m; pct=$(( n * 100 / m ));
      else pct=99; tag="linking"; fi      # small counter after the big build = final link
    fi
    local fill=$(( pct * bw / 100 )) bar="" i
    for ((i=0;i<bw;i++)); do [ $i -lt $fill ] && bar+="█" || bar+="░"; done
    printf '\r\033[K  %s building %s[%s]%s %s%3d%%%s %02d:%02d %s%s%s' \
      "$sp" "$C_C" "$bar" "$C_R" "$C_G" "$pct" "$C_R" $((e/60)) $((e%60)) "$C_D" "${label:-$tag}" "$C_R"
    sleep 2
  done
  printf '\r\033[K'
}

cd "$REPO"

hold_check
CHECKED_HEAD="$(git rev-parse HEAD)"

if [ "$BUILD" -eq 1 ]; then
  if [ -t 1 ] || [ "$BAR" -eq 1 ]; then
    # Interactive terminal: build in the background and animate a progress bar.
    BLOG="/tmp/sonata-build.$$.log"; : > "$BLOG"
    swift build -c release > "$BLOG" 2>&1 &
    bpid=$!
    render_build "$bpid" "$BLOG"
    if ! wait "$bpid"; then echo "ERROR: swift build failed:"; tail -25 "$BLOG"; exit 1; fi
    echo "==> $(grep -aE 'Build complete' "$BLOG" | tail -1 | sed 's/^ *//' || true)"
  else
    # Non-interactive (backgrounded to a log): plain streaming output.
    echo "==> swift build -c release"
    swift build -c release
  fi
fi
# The checkout is shared: if someone moved HEAD during the build, the binary may
# hold commits the first check never saw.
if [ "$(git rev-parse HEAD)" != "$CHECKED_HEAD" ]; then
  echo "==> HEAD moved during the build; checking holds again"
  hold_check
fi
[ -f "$BIN_SRC" ] || { echo "ERROR: $BIN_SRC not found — build first (drop --no-build)"; exit 1; }

echo "==> HEAD: $(git -C "$REPO" log -1 --format='%h %s')"
[ -f "$BIN_DST" ] && cp "$BIN_DST" "/tmp/Sonata.binary.backup.$$" 2>/dev/null || true

# Stage + verify BEFORE quitting: if the copy fails, Sonata is still running
# its old binary and nothing in the .app has changed.
echo "==> staging binary ($(stat -f '%z' "$BIN_SRC") bytes) → $BIN_STAGE"
STAGED=1
cp "$BIN_SRC" "$BIN_STAGE"
cmp -s "$BIN_SRC" "$BIN_STAGE" || { echo "ERROR: staged binary doesn't match $BIN_SRC — Sonata left untouched" >&2; exit 1; }

echo "==> quitting Sonata.app (and waiting for :3211 to free)"
RELAUNCH_ON_FAIL=$LAUNCH
quit_app

echo "==> swapping binary (atomic rename)"
mv -f "$BIN_STAGE" "$BIN_DST"

# Resources go into BOTH bundle paths — Bundle.main.resourcePath resolves to
# Contents/Resources/ (web assets), Bundle.module resolves to Sonata_Sonata.bundle/
# (sonata-bridge.ts + web/*). Same discipline as deploy-scout.sh (which fixed the
# same class of bug after 2026-05-05 / 2026-05-06 incidents). Without this the
# binary swaps but any resource file NEW since the last install never lands —
# 2026-07-21: pulpie-simplify.js / pulpie-markdown.js hit this exactly.
#
# --delete, because copy-only leaves DELETED resources behind forever. Phase D
# removed Resources/mcp/ from the repo on 2026-07-21 and both installed copies
# still held mem-server.ts + sonata-bridge.ts afterwards: the source of truth
# said "gone", the running app said "here". Harmless that time; a stale script
# the app still knows how to execute would not be.
#
# The excludes are load-bearing, not tidiness. Contents/Resources/ is a real
# .app resource directory that holds things this repo does not ship — AppIcon.icns
# and bin/ (meilisearch) — so a bare --delete against a source tree that
# contains neither would delete the app icon and the search binary on every
# deploy. Sonata_Sonata.bundle/ holds nothing but these resources, so it needs
# no exclusions. Anything added to Contents/Resources/ from outside this repo
# must be added here too.
echo "==> rsync resources → Contents/Resources/ AND Sonata_Sonata.bundle/ (pruning removed files)"
/usr/bin/rsync -a --delete \
  --exclude 'AppIcon.icns' \
  --exclude 'bin/' \
  "$REPO/Sources/Sonata/Resources/" "$APP/Contents/Resources/"
/usr/bin/rsync -a --delete "$REPO/Sources/Sonata/Resources/" "$APP/Sonata_Sonata.bundle/"

# bin/ is merge-not-mirror: the repo ships some of Contents/Resources/bin/ (mem,
# versioned 2026-07-22) but NOT all of it (meilisearch is installed from outside
# this repo). The 'bin/' exclude above keeps the --delete pass away from those
# unversioned neighbors; this separate non-delete pass installs/updates the
# repo-shipped files. A file removed from the repo's bin/ must be deleted from
# the installed app by hand — that is the price of sharing the dir.
echo "==> rsync repo bin/ → Contents/Resources/bin/ (merge, no delete)"
/usr/bin/rsync -a "$REPO/Sources/Sonata/Resources/bin/" "$APP/Contents/Resources/bin/"

echo "==> re-sealing bundle (move resource bundle out, sign .app, move back)"
mv "$RESOURCE_BUNDLE" "$TMP_BUNDLE"
codesign --force --sign - "$APP"
mv "$TMP_BUNDLE" "$RESOURCE_BUNDLE"

# Deploy record: which commits this binary shipped. A deploy ships EVERY
# commit since the last one, not just the change that prompted it, and the
# MCP fingerprint monitor attaches this record to a tool-definition alert so
# the change can be traced to its commits (2026-10-09: 13 commits shipped,
# 3 tool definitions flagged, triaged by hand).
# Every step here is best-effort: a missing record or git hiccup must never
# abort a deploy (set -e applies to failing command substitutions).
DEPLOY_SHA="$(git -C "$REPO" rev-parse HEAD 2>/dev/null || echo unknown)"
PREV_SHA="$( (sed -n 's/.*"sha": *"\([0-9a-f]*\)".*/\1/p' "$DEPLOY_RECORD" 2>/dev/null || true) | head -1)"
if [ -n "$PREV_SHA" ] && git -C "$REPO" cat-file -e "${PREV_SHA}^{commit}" 2>/dev/null; then
  SHIPPED="$(git -C "$REPO" log --format='%h %s' "${PREV_SHA}..${DEPLOY_SHA}" 2>/dev/null || true)"
else
  # No usable previous record: list what isn't on origin/main yet.
  SHIPPED="$(git -C "$REPO" log --format='%h %s' "origin/main..${DEPLOY_SHA}" 2>/dev/null || true)"
fi
mkdir -p "$(dirname "$DEPLOY_RECORD")"
printf '%s\n' "$SHIPPED" | node -e '
  const lines = require("fs").readFileSync(0, "utf8").split("\n").filter(Boolean);
  const [sha, prev, file] = process.argv.slice(1);
  require("fs").writeFileSync(file, JSON.stringify({
    deployedAt: new Date().toISOString(), deployedAtMs: Date.now(),
    sha, previousSha: prev || null, commits: lines,
  }, null, 2) + "\n");
' "$DEPLOY_SHA" "$PREV_SHA" "$DEPLOY_RECORD" \
  && echo "==> deploy record: ${DEPLOY_SHA:0:9} ($(printf '%s\n' "$SHIPPED" | grep -c .) commits) → $DEPLOY_RECORD" \
  || echo "==> WARN: could not write deploy record" >&2

if [ "$LAUNCH" -eq 0 ]; then
  echo "==> binary swapped (--no-launch); not relaunching"
  echo "==> deploy-local done"
  exit 0
fi

# Launch, then verify the bridge actually bound :3211. If not (port-bind race),
# restart once. This is the failure that otherwise needs a manual restart.
RELAUNCH_ON_FAIL=0  # the launch loop owns launching from here on
for attempt in 1 2; do
  echo "==> launch attempt $attempt"
  open "$APP"
  ok=0
  for _ in $(seq 1 25); do
    if bridge_up; then ok=1; break; fi
    sleep 1
  done
  if [ "$ok" -eq 1 ]; then
    echo "==> bridge up on :3211; pid $(pgrep -f "$BIN_DST" | head -1)"
    break
  fi
  echo "WARN: bridge not reachable on :3211 after launch attempt $attempt (port-bind race) — restarting"
  quit_app
done

if ! bridge_up; then
  echo "ERROR: Sonata bridge (:3211) not reachable after 2 launch attempts — check the Plugins tab / Console" >&2
  exit 1
fi
echo "==> Sonata bridge healthy"

# Listener inheritance. Interactive sessions resumed before the listener gets
# FD_CLOEXEC inherit :3211 (10/25: 3 sessions held it; a liveness restart then
# hit EADDRINUSE 8 times and HTTP gave up, ~4 min fleet outage). Plugin
# reinstalls are what tripped the liveness probe, so skip them while any other
# process holds the listener. Remove once task 683a5829 (resume after CLOEXEC)
# has shipped and this has stayed quiet for a few deploys.
# Classify holders by command line: pgrep -f misses Sonata's pid when this
# runs from a shell Sonata spawned (seen 10/26 from a worker).
SONATA_PID=""
HOLDERS=""
for p in $(lsof -nP -iTCP:3211 -sTCP:LISTEN -t 2>/dev/null | sort -u); do
  if [ "$(ps -o command= -p "$p")" = "$BIN_DST" ]; then SONATA_PID=$p; else HOLDERS="$HOLDERS $p"; fi
done
if [ -n "$HOLDERS" ]; then
  echo "WARN: :3211 listener is also held by pid(s) other than Sonata (${SONATA_PID:-none}):" >&2
  for p in $HOLDERS; do echo "     $p $(ps -o command= -p "$p" | cut -c1-100)" >&2; done
  echo "     An HTTP restart now would hit EADDRINUSE. Skipping plugin reinstalls; SIGTERM those pids" >&2
  echo "     (they are resumed sessions), then run deploy-plugin-local.sh for any drifted plugin." >&2
  SKIP_PLUGINS=1
else
  echo "==> :3211 listener held only by Sonata ($SONATA_PID)"
fi

# Managed-plugin drift. Runs AFTER Sonata is confirmed healthy so
# plugin_install has a live bridge to talk to. Default: rebuild + install
# any plugin whose source is ahead of the installed release, so the
# running Sonata matches the current source tree.
#
# Failure policy: WARN (don't exit non-zero). Sonata itself is already
# deployed and healthy at this point — an exit code would suggest the
# whole deploy failed, which isn't accurate. The user gets a clear
# "plugin X is stale, run deploy-plugin-local.sh X" summary instead.
if [ "$SKIP_PLUGINS" -eq 0 ]; then
  echo "==> checking managed plugin drift"
  DRIFTED=$("$REPO/scripts/check-plugin-drift.sh" --names-only --quiet 2>/dev/null || true)
  if [ -n "$DRIFTED" ]; then
    echo "==> plugins with drift — rebuilding + reinstalling:"
    while IFS= read -r p; do [ -n "$p" ] && echo "     - $p"; done <<< "$DRIFTED"
    FAILED=()
    HELD=()
    PLUGIN_EXIT_HELD=90  # deploy-plugin-local.sh's EXIT_HELD
    while IFS= read -r p; do
      [ -z "$p" ] && continue
      plugin_rc=0
      "$REPO/scripts/deploy-plugin-local.sh" "$p" || plugin_rc=$?
      case "$plugin_rc" in
        0) ;;
        "$PLUGIN_EXIT_HELD") HELD+=("$p") ;;
        *) FAILED+=("$p") ;;
      esac
    done <<< "$DRIFTED"
    if [ "${#HELD[@]}" -gt 0 ]; then
      echo >&2
      echo "==> HELD: Sonata is deployed, but ${#HELD[@]} plugin(s) were NOT updated, to keep live skills from an" >&2
      echo "    open PR branch (named above). Merge the branch, or overwrite them with:" >&2
      for p in "${HELD[@]}"; do echo "     ./scripts/deploy-plugin-local.sh $p --overwrite-ahead-skills" >&2; done
    fi
    if [ "${#FAILED[@]}" -gt 0 ]; then
      echo >&2
      echo "==> WARN: Sonata is deployed, but ${#FAILED[@]} plugin(s) FAILED to rebuild/install:" >&2
      for p in "${FAILED[@]}"; do echo "     - $p" >&2; done
      echo "==> retry each with:  ./scripts/deploy-plugin-local.sh <name>" >&2
    else
      echo "==> plugin rebuild pass complete"
    fi
  else
    echo "==> managed plugins: clean"
  fi
fi

echo "==> deploy-local done"
