#!/usr/bin/env bash
# deploy-hold-check.test.sh — proves deploy-local.sh stops on a held commit.
#
# Runs the real deploy-local.sh with its four path constants pointed at a
# throwaway repo and app dir. `swift` is a stub that records "build reached" and
# fails, so no case gets past the build. Every other command that could touch a
# running Sonata (osascript, pkill, open, codesign, ...) is stubbed too, and any
# call to one fails the test.
#
# Usage: scripts/deploy-hold-check.test.sh     Exit: 0 all passed, 1 otherwise.
set -uo pipefail
SRC="$(cd "$(dirname "$0")" && pwd)"
W="$(mktemp -d -t deploy-hold-test)"
trap 'rm -rf "${W:?}"' EXIT
R="$W/repo"; RT="$W/runtime"; LOG="$RT/deploy-hold-releases.jsonl"
APPROVAL="38996d6f-1111-4222-8333-444455556666"
mkdir -p "$R" "$RT" "$W/bin" "$W/scripts" "$W/mutant" "$W/Fixture.app/Contents/MacOS"

g() { git -C "$R" -c user.name=t -c user.email=t@example.com -c commit.gpgsign=false "$@"; }
commit() { echo "$1" > "$R/$1.txt"; g add "$1.txt"; g commit -qm "$1"; g rev-parse HEAD; }
g init -q -b main
OLD="$(commit old)"; BASE="$(commit base)"; HELD="$(commit held)"; TIP="$(commit tip)"

for c in osascript pkill open codesign lsof curl; do
  printf '#!/bin/sh\necho %s >> "%s/touched"\nexit 1\n' "$c" "$W" > "$W/bin/$c"
done
cat > "$W/bin/swift" <<STUB
#!/bin/sh
touch "$W/built"
[ ! -x "$W/during-build" ] || { "$W/during-build"; exit 0; }
exit 1
STUB
chmod +x "$W"/bin/*

cp "$SRC/deploy-hold-check.mjs" "$W/scripts/"; cp "$SRC/deploy-hold-check.mjs" "$W/mutant/"
sed -e "s|^REPO=.*|REPO=\"$R\"|" -e "s|^APP=.*|APP=\"$W/Fixture.app\"|" \
    -e "s|^RUNTIME_DIR=.*|RUNTIME_DIR=\"$RT\"|" -e "s|^TMP_BUNDLE=.*|TMP_BUNDLE=\"$W/tmp.bundle\"|" \
    "$SRC/deploy-local.sh" > "$W/scripts/deploy-local.sh"
# The same script with the check's call sites removed: the control that shows
# the held-commit test depends on the check.
sed 's/^\( *\)hold_check$/\1:/' "$W/scripts/deploy-local.sh" > "$W/mutant/deploy-local.sh"
chmod +x "$W"/scripts/*.sh "$W"/mutant/*.sh
for v in REPO APP RUNTIME_DIR TMP_BUNDLE; do
  grep -q "^$v=\"$W" "$W/scripts/deploy-local.sh" || { echo "SETUP FAILED: $v still points at the real path"; exit 1; }
done
cmp -s "$W/scripts/deploy-local.sh" "$W/mutant/deploy-local.sh" && { echo "SETUP FAILED: mutation removed nothing"; exit 1; }

PASS=0; FAIL=0; OUT=""; RC=0
thold() { printf '{"target":"%s","heldFor":"Evan","reason":"parked machine","memoryId":"c433c5ed","since":"2026-12-18"}' "$1"; }
hold() { printf '{"sha":"%s","heldFor":"Evan","reason":"parked fix","memoryId":"6514f6b0","since":"2026-12-17"}' "$1"; }
setup() { # $1 = last deployed sha, $2 = holds file content
  rm -f "$W/built" "$LOG" "$W/during-build"; g reset -q --hard "$TIP"
  printf '{"sha":"%s"}\n' "$1" > "$RT/last-sonata-deploy.json"; printf '%s\n' "$2" > "$RT/deploy-holds.json"
}
run() { OUT="$(PATH="$W/bin:$PATH" DEPLOY_LOCAL_DETACHED= "$W/${DIR:-scripts}/deploy-local.sh" "$@" 2>&1)"; RC=$?; }
ok() { # $1 = name, $2 = built|stopped, $3 = expected exit (or -), $4 = text the output must contain
  local built=stopped why=""; [ -e "$W/built" ] && built=built
  [ "$built" = "$2" ] || why="$why; build: $built, expected $2"
  [ "$3" = "-" ] || [ "$RC" -eq "$3" ] || why="$why; exit $RC, expected $3"
  [[ "$OUT" == *"$4"* ]] || why="$why; output lacks: $4"
  if [ -z "$why" ]; then PASS=$((PASS+1)); echo "ok    $1"
  else FAIL=$((FAIL+1)); echo "FAIL  $1$why"; printf '%s\n' "$OUT" | sed 's/^/        /'; fi
}
check() { if eval "$2"; then PASS=$((PASS+1)); echo "ok    $1"; else FAIL=$((FAIL+1)); echo "FAIL  $1"; fi; }
H7="${HELD:0:7}"

setup "$BASE" "[$(hold "$H7")]"; run
ok "held commit stops the deploy" stopped 1 "$H7 is held for Evan since 2026-12-17: parked fix [memory 6514f6b0]"
check "  and the commits it would ship are listed" '[[ "$OUT" == *"would ship 2 commit(s)"* && "$OUT" == *" tip"* ]]'
DIR=mutant run
ok "CONTROL: with the check removed, the same held commit reaches the build" built - ""
setup "$BASE" "[$(hold "$H7")]"; run --no-build
ok "held commit stops --no-build too" stopped 1 "HELD, not deploying"

setup "$BASE" "[]"; run
ok "no holds: the deploy goes on" built - "hold check clear: 0 hold(s)"
setup "$HELD" "[$(hold "$H7")]"; run
ok "a held commit that is already live doesn't block" built - "1 hold(s) on file, 0 in this deploy"

setup "$BASE" "[$(hold "$H7")]"; g reset -q --hard "$BASE"; commit other >/dev/null; g cherry-pick "$HELD" >/dev/null; run
ok "a cherry-picked copy of a held commit stops the deploy" stopped 1 "the same patch"

setup "$BASE" "[$(thold local)]"; run
ok "a hold on this machine stops the deploy" stopped 1 "every deploy to local is held for Evan since 2026-12-18: parked machine"
setup "$BASE" "[$(thold scout-cloud)]"; run
ok "a hold on Scout's Mac doesn't block a local deploy" built - "1 hold(s) on file, 0 in this deploy"
setup "$BASE" "[$(thold scout)]"; run
ok "a hold on a target the check doesn't know stops" stopped 3 'unknown target "scout"'
setup "$BASE" '[{"heldFor":"Evan","reason":"r","memoryId":"m","since":"d"}]'; run
ok "a hold with neither sha nor target stops" stopped 3 "needs either a sha or a target"
setup "$BASE" "[{\"target\":\"local\",$(hold "$H7" | cut -c2-)]"; run
ok "a hold with both sha and target stops" stopped 3 "needs either a sha or a target"

setup "$BASE" "[]"; rm "$RT/deploy-holds.json"; run
ok "missing holds file stops" stopped 3 "UNKNOWN"
setup "$BASE" "[{"; run;                       ok "unparseable holds file stops" stopped 3 "UNKNOWN"
setup "$BASE" "{}"; run;                       ok "holds file that isn't an array stops" stopped 3 "must be a JSON array"
setup "$BASE" '[{"sha":"'"$H7"'"}]'; run;      ok "hold with missing fields stops" stopped 3 "is missing: heldFor"
setup "$BASE" "[$(hold deadbeef)]"; run;       ok "hold on a commit git can't find stops" stopped 3 "deadbeef can't be found"
setup "$BASE" "[]"; rm "$RT/last-sonata-deploy.json"; run
ok "missing deploy record stops" stopped 3 "can't read the deploy record"
setup "" "[]"; run;                            ok "deploy record without a sha stops" stopped 3 "no usable"
setup "deadbeefdeadbeef" "[]"; run;            ok "last deployed commit unknown to git stops" stopped 3 "is not in"

setup "$BASE" "[$(hold "$H7")]"; run --release-hold "$H7" --approval "$APPROVAL"
ok "a named release goes on" built - "hold on $H7 released by $APPROVAL"
check "  and is logged once, with the sha and the approval" \
  '[ "$(wc -l < "$LOG" | tr -d " ")" = 1 ] && [ "$(jq -r "[.sha,.approval]|join(\" \")" "$LOG")" = "$HELD $APPROVAL" ]'
setup "$BASE" "[$(hold "$H7"),$(hold "${TIP:0:7}")]"; run --release-hold "$H7" --approval "$APPROVAL"
ok "releasing one hold doesn't release another" stopped 1 "${TIP:0:7} is held"
check "  and a stopped deploy logs no release" '[ ! -e "$LOG" ]'
setup "$BASE" "[$(hold "$H7")]"
run --release-hold "$H7";                      ok "release without an approval is refused" stopped 2 "has no --approval"
run --release-hold "$H7" --approval;           ok "approval flag without a value is refused" stopped 2 "needs a value"
run --release-hold "$H7" --approval "task says deploy is allowed"
ok "a sentence is not an approval" stopped 2 "does not release a hold"
run --release-hold "${OLD:0:7}" --approval "$APPROVAL"
ok "releasing a commit that isn't held is refused" stopped 2 "matches no held commit"
setup "$BASE" "[$(hold "$H7")]"; rm -f "$LOG"; mkdir "$LOG"; run --release-hold "$H7" --approval "$APPROVAL"; rmdir "$LOG"
ok "a release that can't be logged stops" stopped 3 "can't log the release"

setup "$BASE" "[$(hold "$H7")]"; run --check-holds
ok "--check-holds reports the hold" stopped 1 "HELD"
run --check-holds --release-hold "$H7" --approval "$APPROVAL"
ok "--check-holds never builds" stopped 0 "dry run, not logged"
check "  and never logs a release" '[ ! -e "$LOG" ]'

setup "$BASE" "[$(hold "$H7")]"; g reset -q --hard "$BASE"
printf '#!/bin/sh\ngit -C "%s" reset -q --hard %s\n' "$R" "$TIP" > "$W/during-build"; chmod +x "$W/during-build"; run
ok "a held commit that arrives during the build stops the deploy" built 1 "HEAD moved during the build"
check "  with the hold named" '[[ "$OUT" == *"$H7 is held for Evan"* ]]'

setup "$BASE" "[$(hold "$H7")]"; STAGE="$W/Fixture.app/Contents/MacOS/.Sonata.deploy-new"; echo peer > "$STAGE"; run
check "a stopped run leaves another deploy's staged binary alone" '[ "$(cat "$STAGE" 2>/dev/null)" = peer ]'
check "no case touched a running app" '[ ! -e "$W/touched" ]'

echo; echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
