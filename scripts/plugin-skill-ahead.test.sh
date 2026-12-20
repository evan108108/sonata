#!/usr/bin/env bash
# plugin-skill-ahead.test.sh — a live skill installed from an open PR branch is
# "ahead of main", not drift, and a plugin reinstall must not erase it.
#
# Everything runs in a temp dir: its own HOME (plugin DB, source registry), its
# own origin repo, and its own skills dir via PLUGIN_DRIFT_SKILLS_DIR. The bridge
# URL points at a closed port, so no run can install a plugin. deploy-local.sh is
# never executed (it quits Sonata); only its plugin-drift block is, against the
# copied scripts.
#
# Usage: scripts/plugin-skill-ahead.test.sh
#        SCRIPTS_DIR=<other checkout>/scripts scripts/plugin-skill-ahead.test.sh
# Exit: 0 all passed, 1 a failure.
set -uo pipefail
SRC_SCRIPTS="${SCRIPTS_DIR:-$(cd "$(dirname "$0")" && pwd)}"
W="$(mktemp -d -t plugin-skill-ahead-test)"
trap 'rm -rf "${W:?}"' EXIT
PASS=0; FAIL=0; OUT=""; RC=0

mkdir -p "$W/repo/scripts/lib" "$W/home/.sonata/scripts-config"
cp "$SRC_SCRIPTS"/{check-plugin-drift,deploy-plugin-local,plugin-skill-drift-job,deploy-local}.sh "$W/repo/scripts/"
cp "$SRC_SCRIPTS"/lib/*.sh "$W/repo/scripts/lib/"
printf '#!/bin/sh\necho "OK: stub"\n' > "$W/repo/scripts/served-checkout-check.sh"
chmod +x "$W"/repo/scripts/*.sh
S="$W/repo/scripts"

export HOME="$W/home" PLUGIN_DRIFT_SKILLS_DIR="$W/skills" SONATA_BRIDGE_URL="http://127.0.0.1:1"
export GIT_CONFIG_NOSYSTEM=1 GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.com GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.com
sqlite3 "$HOME/.sonata/sonata.db" "CREATE TABLE plugins(name TEXT, mode TEXT, status TEXT); INSERT INTO plugins VALUES('demo','managed','running');"
P="$W/src"; LIVE="$W/skills/rev"
echo "demo=$P" > "$HOME/.sonata/scripts-config/plugin-sources.txt"

g() { git -C "$P" "$@"; }
save() { g add -A; g commit -qm "$1"; }
# on_branch <name> <start>: a branch commit is made by the caller, then publish.
on_branch() { g checkout -q -B "$1" "$2"; }
publish() { save "$1"; g push -q -f origin HEAD; g checkout -q main; }
install_from() { # <ref>: what PluginManager leaves in the live dir
  rm -rf "$W/skills"; mkdir -p "$W/skills"
  g archive "$1" skills | tar -x -C "$W/skills" --strip-components 1
  printf demo > "$LIVE/.plugin-owner"; printf demo > "$W/skills/other/.plugin-owner"
}
fixture() { # origin/main plus branch feat/gate: edits gate.sh, adds new.sh
  rm -rf "$P" "$W/origin.git" "$W/skills"
  git init -q --bare -b main "$W/origin.git"; git init -q -b main "$P"
  g remote add origin "$W/origin.git"
  mkdir -p "$P/skills/rev/bin" "$P/skills/other"
  echo '{"name":"demo","skills":["rev","other"]}' > "$P/demo.plugin.json"
  echo '{"name":"demo","buildCommand":"true","artifactDir":"."}' > "$P/.sonata-plugin-build.json"
  echo gate-v1 > "$P/skills/rev/bin/gate.sh"; echo doc-v1 > "$P/skills/rev/SKILL.md"
  echo old > "$P/skills/rev/old.md"; echo o > "$P/skills/other/SKILL.md"; echo srv > "$P/server.js"
  save base; g push -q origin main
  on_branch feat/gate main
  echo gate-STRICT > "$P/skills/rev/bin/gate.sh"; echo new > "$P/skills/rev/bin/new file.sh"
  publish feat/gate
  mkdir -p "$HOME/.sonata/plugins/demo"; g rev-parse HEAD > "$HOME/.sonata/plugins/demo/.deployed-sha"
}
main_edit() { echo "$2" > "$P/$1"; save "main: $1"; g push -q origin main; }

run() { OUT="$("$@" 2>&1)"; RC=$?; }
check() { run "$S/check-plugin-drift.sh" --skills-only --quiet; }
deploy_plugin() { run "$S/deploy-plugin-local.sh" demo "$@"; }
job() { run env PLUGIN_SKILL_DRIFT_DRY_RUN=1 PLUGIN_SKILL_DRIFT_TITLE_PREFIX="plugin-skill-ahead-test $$:" "$S/plugin-skill-drift-job.sh"; }
deploy_local_block() {
  { echo "set -euo pipefail; SKIP_PLUGINS=0; REPO='$W/repo'"
    awk '/^if \[ "\$SKIP_PLUGINS" -eq 0 \]/ {on=1} on {print} on && /^fi$/ {exit}' "$S/deploy-local.sh"
    echo 'echo block-finished'; } > "$W/block.sh"
  run bash "$W/block.sh"
}

t() { echo "- $1"; }
ok() { if [ "$1" = 0 ]; then PASS=$((PASS+1)); else FAIL=$((FAIL+1)); printf '  FAIL %s\n    exit %s: %s\n' "$2" "$RC" "${OUT//$'\n'/$'\n'    }"; fi; }
rc_is() { [ "$RC" -eq "$1" ]; ok $? "expected exit $1"; }
has() { case "$OUT" in *"$1"*) ok 0 ;; *) ok 1 "missing: $1" ;; esac; }
hasnt() { case "$OUT" in *"$1"*) ok 1 "unexpected: $1" ;; *) ok 0 ;; esac; }
AHEAD="skills ahead of main: rev (matches origin/feat/gate)"

t "live equals main: clean"
fixture; install_from main
check; rc_is 0; hasnt "skills"

t "matches an open branch: ahead, not drift"
fixture; install_from origin/feat/gate
check; rc_is 0; has "$AHEAD"; hasnt "skills drift"; hasnt "other"
run "$S/check-plugin-drift.sh" --names-only; hasnt demo
run "$S/check-plugin-drift.sh"; rc_is 0; has "no drift"; has "$AHEAD"
job; rc_is 0; has "$AHEAD"; hasnt "would file"

t "branch deletes a file: ahead"
fixture; on_branch feat/del main; rm "$P/skills/rev/old.md"; publish feat/del; install_from origin/feat/del
check; rc_is 0; has "ahead of main: rev (matches origin/feat/del)"

t "matches no branch: drift"
fixture; install_from main; echo hand-edit > "$LIVE/SKILL.md"
check; rc_is 1; has "skills drift: rev"; hasnt "ahead"
job; rc_is 0; has "would file"

t "one file matches, another doesn't: drift"
fixture; install_from origin/feat/gate; echo hand-edit > "$LIVE/SKILL.md"
check; rc_is 1; has "skills drift: rev"; hasnt "ahead"

t "files match two different branches, neither covers both: drift"
fixture; on_branch feat/doc main; echo doc-B > "$P/skills/rev/SKILL.md"; publish feat/doc
install_from origin/feat/gate; echo doc-B > "$LIVE/SKILL.md"
check; rc_is 1; has "skills drift: rev"; hasnt "ahead"

t "branch merged, live not yet refreshed past it: no ahead state"
fixture; install_from origin/feat/gate; g merge -q --no-ff -m merge origin/feat/gate; g push -q origin main
check; rc_is 0; hasnt "skills"
main_edit skills/rev/SKILL.md doc-v2
check; rc_is 1; has "skills drift: rev"; hasnt "ahead"

t "branch squash-merged but not deleted: ordinary drift resumes"
fixture; install_from origin/feat/gate; g merge -q --squash origin/feat/gate >/dev/null; save squash; g push -q origin main
main_edit skills/rev/bin/gate.sh gate-v3
check; rc_is 1; has "skills drift: rev"; hasnt "ahead"

t "branch deleted on origin (local ref still there): drift"
fixture; install_from origin/feat/gate; git -C "$W/origin.git" branch -q -D feat/gate
check; rc_is 1; has "skills drift: rev"; hasnt "ahead"; hasnt "couldn't fetch"

t "a stale branch holds main's old copy: still drift (live is behind)"
fixture; on_branch feat/unrelated main; echo x > "$P/server.js"; publish feat/unrelated
install_from main; main_edit skills/rev/SKILL.md doc-v2
check; rc_is 1; has "skills drift: rev"; hasnt "ahead"

t "ahead, and main edited the skill since (12/18 replay): both lines, held"
fixture; install_from origin/feat/gate; main_edit skills/rev/SKILL.md doc-v2
check; rc_is 1; has "$AHEAD"; has "skills drift: rev (installed from origin/feat/gate, which lacks main's newer edits to: SKILL.md)"
job; rc_is 0; has "would file"; has "title: Plugin skill drift: rev"
deploy_plugin; rc_is 90; has "$AHEAD"

t "fetch fails: plain drift, and says so"
fixture; install_from origin/feat/gate; g remote set-url origin "$W/nowhere.git"
check; rc_is 1; has "skills drift: rev (couldn't fetch origin"; hasnt "ahead of main:"
job; rc_is 0; has "would file"
deploy_plugin; rc_is 1; has "couldn't fetch origin"; has "unreachable"

t "branch pushed from another clone: fetched, then matched"
fixture; git clone -q "$W/origin.git" "$W/clone"; git -C "$W/clone" checkout -q -b feat/remote
echo gate-REMOTE > "$W/clone/skills/rev/bin/gate.sh"; git -C "$W/clone" commit -qam r; git -C "$W/clone" push -q origin feat/remote
install_from main; echo gate-REMOTE > "$LIVE/bin/gate.sh"; rm -rf "$W/clone"
check; rc_is 0; has "ahead of main: rev (matches origin/feat/remote)"

t "live copy owned by someone else: today's line"
fixture; install_from origin/feat/gate; printf someone > "$LIVE/.plugin-owner"
check; rc_is 1; has "owned by 'someone', reinstall won't overwrite"; hasnt "ahead"

t "deploy-plugin-local: held, names the branch and the override; override passes"
fixture; install_from origin/feat/gate
deploy_plugin; rc_is 90; has "HELD"; has "origin/feat/gate"; has "deploy-plugin-local.sh demo --overwrite-ahead-skills"
deploy_plugin --overwrite-ahead-skills; rc_is 1; has "unreachable"; has "replacing live skills"
install_from main; echo hand-edit > "$LIVE/SKILL.md"
deploy_plugin; rc_is 1; has "unreachable"; hasnt "HELD"

t "deploy-local: server code drifted while a skill is ahead: plugin held, deploy goes on"
fixture; install_from origin/feat/gate; main_edit server.js srv-v2
deploy_local_block; rc_is 0; has "HELD: demo not reinstalled"; has "1 plugin(s) were NOT updated"
has "deploy-plugin-local.sh demo --overwrite-ahead-skills"; hasnt "FAILED"; has "block-finished"

t "deploy-local: a real plugin failure is still FAILED"
fixture; install_from main; main_edit server.js srv-v2
deploy_local_block; rc_is 0; has "1 plugin(s) FAILED"; hasnt "HELD"; has "block-finished"

echo; echo "$PASS passed, $FAIL failed ($SRC_SCRIPTS)"
[ "$FAIL" -eq 0 ]
