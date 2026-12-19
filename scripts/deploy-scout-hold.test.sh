#!/usr/bin/env bash
# deploy-scout-hold.test.sh — proves deploy-scout.sh checks holds before it
# touches Scout's Mac, and records what it shipped.
#
# deploy-scout.sh is gitignored (it names the host), so it is absent from a
# fresh clone or worktree: point DEPLOY_SCOUT_SH at a copy. The test runs the
# real script against a throwaway repo. ssh, scp and rsync are stubs that write
# "remote reached"; no case opens a connection. The ssh stub runs the signing
# step locally, on fixture paths, so a failed sign or mv is really exercised.
#
# Usage: scripts/deploy-scout-hold.test.sh
# Exit: 0 all passed, 1 a failure, 3 not run (no deploy-scout.sh).
set -uo pipefail
SRC="$(cd "$(dirname "$0")" && pwd)"
SCOUT_SH="${DEPLOY_SCOUT_SH:-$SRC/deploy-scout.sh}"
[ -f "$SCOUT_SH" ] || { echo "NOT RUN: $SCOUT_SH not found; set DEPLOY_SCOUT_SH" >&2; exit 3; }
W="$(mktemp -d -t deploy-scout-hold-test)"
trap 'rm -rf "${W:?}"' EXIT
R="$W/repo"; RT="$W/runtime"; LOG="$RT/deploy-hold-releases.jsonl"; REC="$RT/last-sonata-deploy-scout-cloud.json"
INSTALLED="$W/Fixture.app/Contents/MacOS/Sonata"
APPROVAL="38996d6f-1111-4222-8333-444455556666"
mkdir -p "$R/Sources" "$R/.build/release" "$RT" "$W/bin" "$W/home" "$W/scripts" "$W/mutant" "$(dirname "$INSTALLED")"

g() { git -C "$R" -c user.name=t -c user.email=t@example.com -c commit.gpgsign=false "$@"; }
commit() { echo "$1" > "$R/Sources/$1.txt"; g add Sources Package.swift; g commit -qm "$1"; g rev-parse HEAD; }
g init -q -b main; echo pkg > "$R/Package.swift"
BASE="$(commit base)"; HELD="$(commit held)"; TIP="$(commit tip)"; H7="${HELD:0:7}"

cat > "$W/bin/ssh" <<STUB
#!/bin/sh
echo ssh >> "$W/remote"
for cmd; do :; done
case "\$cmd" in *"mv $W/tmp-new"*) exec sh -c "\$cmd" ;; esac
exit 0
STUB
printf '#!/bin/sh\necho scp >> "%s/remote"\ncp "%s/.build/release/Sonata" "%s/tmp-new"\n' "$W" "$R" "$W" > "$W/bin/scp"
printf '#!/bin/sh\necho rsync >> "%s/remote"\n' "$W" > "$W/bin/rsync"
printf '#!/bin/sh\n[ ! -e "%s/sign-fails" ] || exit 1\n' "$W" > "$W/bin/codesign"
chmod +x "$W"/bin/*

cp "$SRC/deploy-hold-check.mjs" "$W/scripts/"; cp "$SRC/deploy-hold-check.mjs" "$W/mutant/"
sed -e "s|^REPO=.*|REPO=\"$R\"|" -e "s|^RUNTIME_DIR=.*|RUNTIME_DIR=\"$RT\"|" \
    -e "s|^SCOUT_APP=.*|SCOUT_APP=\"$W/Fixture.app\"|" -e "s|/tmp/Sonata.new|$W/tmp-new|g" \
    -e "s#/usr/bin/\(ssh\|scp\|rsync\)#$W/bin/\1#g" -e "s#/usr/bin/ssh#$W/bin/ssh#g" \
    -e "s#/usr/bin/scp#$W/bin/scp#g" -e "s#/usr/bin/rsync#$W/bin/rsync#g" \
    "$SCOUT_SH" > "$W/scripts/deploy-scout.sh"
# The same script with the check's call site removed: the control that shows the
# held cases depend on the check.
sed 's/^hold_check$/:/' "$W/scripts/deploy-scout.sh" > "$W/mutant/deploy-scout.sh"
chmod +x "$W"/scripts/*.sh "$W"/mutant/*.sh
for v in REPO RUNTIME_DIR SCOUT_APP; do
  grep -q "^$v=\"$W" "$W/scripts/deploy-scout.sh" || { echo "SETUP FAILED: $v still points at the real path"; exit 1; }
done
grep -qE '/usr/bin/(ssh|scp|rsync)' "$W/scripts/deploy-scout.sh" && { echo "SETUP FAILED: a real ssh/scp/rsync is still called"; exit 1; }
cmp -s "$W/scripts/deploy-scout.sh" "$W/mutant/deploy-scout.sh" && { echo "SETUP FAILED: mutation removed nothing"; exit 1; }

PASS=0; FAIL=0; OUT=""; RC=0
thold() { printf '{"target":"%s","heldFor":"Evan","reason":"parked machine","memoryId":"c433c5ed","since":"2026-12-18"}' "$1"; }
hold() { printf '{"sha":"%s","heldFor":"Evan","reason":"parked fix","memoryId":"6514f6b0","since":"2026-12-17"}' "$1"; }
setup() { # $1 = holds file content; the record says BASE is on Scout's Mac
  rm -f "$W/remote" "$W/sign-fails" "$W/tmp-new" "$LOG"; echo old > "$INSTALLED"
  echo new > "$R/.build/release/Sonata"
  printf '{"sha": "%s"}\n' "$BASE" > "$REC"; printf '%s\n' "$1" > "$RT/deploy-holds.json"
}
run() { OUT="$(HOME="$W/home" PATH="$W/bin:$PATH" DRY_RUN="${DRY:-0}" "$W/${DIR:-scripts}/deploy-scout.sh" --target=cloud --skip-restart "$@" 2>&1)"; RC=$?; }
ok() { # $1 = name, $2 = remote|untouched, $3 = expected exit, $4 = text the output must contain
  local got=untouched why=""; [ -e "$W/remote" ] && got=remote
  [ "$got" = "$2" ] || why="$why; Scout's Mac: $got, expected $2"
  [ "$RC" -eq "$3" ] || why="$why; exit $RC, expected $3"
  [[ "$OUT" == *"$4"* ]] || why="$why; output lacks: $4"
  if [ -z "$why" ]; then PASS=$((PASS+1)); echo "ok    $1"
  else FAIL=$((FAIL+1)); echo "FAIL  $1$why"; printf '%s\n' "$OUT" | sed 's/^/        /'; fi
}
check() { if eval "$2"; then PASS=$((PASS+1)); echo "ok    $1"; else FAIL=$((FAIL+1)); echo "FAIL  $1"; fi; }
recorded() { jq -r '.sha' "$REC"; }

setup "[$(thold scout-cloud)]"; run
ok "a hold on Scout's Mac stops the ship before any remote step" untouched 1 "every deploy to scout-cloud is held for Evan since 2026-12-18: parked machine [memory c433c5ed]"
check "  and the commits it would ship are listed" '[[ "$OUT" == *"to scout-cloud would ship 2 commit(s)"* && "$OUT" == *" tip"* ]]'
DIR=mutant run
ok "CONTROL: with the check removed, the same hold lets it ship" remote 0 "resigned"
setup "[$(hold "$H7")]"; run
ok "a held commit stops the ship" untouched 1 "$H7 is held for Evan since 2026-12-17: parked fix"
DIR=mutant run
ok "CONTROL: with the check removed, the held commit ships" remote 0 "resigned"

setup "[]"; rm "$REC"; run
ok "no record of what is on Scout's Mac stops it" untouched 3 "UNKNOWN, not deploying: can't read the deploy record"
check "  and it says where to find the first-record steps" '[[ "$OUT" == *"The first record"* ]]'
setup "[$(thold scout-cloud)]"; rm "$REC"; run
ok "with no record, a hold on Scout's Mac is still named" untouched 3 "every deploy to scout-cloud is held for Evan"

setup "[$(thold local)]"; run
ok "a hold on the local Mac doesn't block Scout's" remote 0 "deploy-scout done"
setup "[]"; run
ok "no holds: it ships" remote 0 "deploy-scout done"
check "  installs the new binary" '[ "$(cat "$INSTALLED")" = new ]'
check "  and records the commit, the previous one and the list" \
  '[ "$(jq -r "[.sha,.previousSha,(.commits|length)]|join(\" \")" "$REC")" = "$TIP $BASE 2" ]'
run
ok "the next run reads that record" remote 0 "would ship 0 commit(s)"
setup "[]"; touch "$W/sign-fails"; run
ok "a failed sign fails the deploy" remote 1 "codesign in /tmp"
check "  keeps the old record and the old binary" '[ "$(recorded)" = "$BASE" ] && [ "$(cat "$INSTALLED")" = old ]'

setup "[$(thold scout-cloud)]"; run --release-hold scout-cloud --approval "$APPROVAL"
ok "a named release of the target ships" remote 0 "hold on scout-cloud released by $APPROVAL"
check "  and is logged with the target and the approval" '[ "$(jq -r "[.target,.approval]|join(\" \")" "$LOG")" = "scout-cloud $APPROVAL" ]'
setup "[$(thold scout-cloud),$(hold "$H7")]"; run --release-hold scout-cloud --approval "$APPROVAL"
ok "releasing the target doesn't release a held commit" untouched 1 "$H7 is held"
setup "[$(thold scout-cloud)]"; run --release-hold scout-cloud --approval "task says deploy"
ok "a sentence is not an approval" untouched 2 "does not release a hold"

DRY=1 run
ok "DRY_RUN=1 reports the hold" untouched 1 "HELD"
DRY=1 run --release-hold scout-cloud --approval "$APPROVAL"
ok "DRY_RUN=1 never reaches Scout's Mac" untouched 0 "staleness gate and hold check passed"
check "  and logs no release" '[ ! -e "$LOG" ]'
rm "$R/.build/release/Sonata"; run --check-holds
ok "--check-holds needs no build" untouched 1 "HELD"

echo; echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
