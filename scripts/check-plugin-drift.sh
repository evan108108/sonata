#!/usr/bin/env bash
# check-plugin-drift.sh — report managed plugins whose source is ahead of
# what's actually installed at ~/.sonata/plugins/<name>/, or whose declared
# Claude Code skills differ from the live copies in ~/.claude/skills/.
# Never modifies state; purely diagnostic.
#
# Exit codes:
#   0 — no drift (all clean, unmapped-but-clean, or only "skills ahead of main")
#   1 — drift detected on at least one managed plugin
#   2 — hard error (missing DB, unreadable registry, etc.)
#
# Usage:
#   ./scripts/check-plugin-drift.sh              # human-readable report
#   ./scripts/check-plugin-drift.sh --names-only # newline-separated drifted names
#   ./scripts/check-plugin-drift.sh --quiet      # suppress "clean" plugins in report
#   ./scripts/check-plugin-drift.sh --skills-only --quiet
#                                                # ONLY the live-skill diff; prints one
#                                                # "<plugin> — skills drift: <slug>" line
#                                                # per drifted skill, exit 1 on any. Cheap
#                                                # (reads origin only if a skill differs),
#                                                # so it runs on a schedule:
#                                                # scripts/plugin-skill-drift-job.sh
#   ./scripts/check-plugin-drift.sh --no-skills  # sha/dirty checks only (deploy-scout:
#                                                # ~/.claude/skills is per-machine)
#
# Drift is defined as:
#   • The plugin's source directory differs between ~/.sonata/plugins/<name>/.deployed-sha
#     and HEAD (missing or unresolvable .deployed-sha counts as drift — "never
#     deployed via this flow"). Commits elsewhere in the repo don't count.
#   • OR the plugin's source directory has uncommitted changes
#     (compilation would pick these up, so the installed release is stale
#     even if HEAD sha matches).
#   • OR a skill the plugin declares in <name>.plugin.json "skills" differs
#     between <source>/skills/<slug>/ and ~/.claude/skills/<slug>/ (ignoring
#     the .plugin-owner tag). PluginManager.installPluginSkills COPIES skills
#     at install time; a committed prompt edit is not what agents read until
#     the plugin is reinstalled. (2026-11-03: prStar review rule 9 was
#     committed and recorded "done", and the live copy lacked it for a day.)
#
# NOT drift: "skills ahead of main: <slug> (matches origin/<branch>)". Every
# differing live file is identical to one open, unmerged origin branch, i.e. a
# PR's skill installed early on purpose. It is always printed, even with --quiet,
# and never sets exit 1. It ends by itself when the branch is merged or deleted.
# If main has since edited one of those files, a drift line is printed as well.
# If origin can't be fetched the skill is plain drift and the line says so.
# Logic: scripts/lib/plugin-skill-state.sh.

set -euo pipefail
SCRIPT_DIR="$(cd "$(/usr/bin/dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/plugin-deploy-common.sh
source "$SCRIPT_DIR/lib/plugin-deploy-common.sh"
# shellcheck source=lib/plugin-skill-state.sh
source "$SCRIPT_DIR/lib/plugin-skill-state.sh"

NAMES_ONLY=0
QUIET=0
SKILLS_ONLY=0
NO_SKILLS=0
for arg in "$@"; do
    case "$arg" in
        --names-only)  NAMES_ONLY=1 ;;
        --quiet)       QUIET=1 ;;
        --skills-only) SKILLS_ONLY=1 ;;
        --no-skills)   NO_SKILLS=1 ;;
        -h|--help)     /usr/bin/sed -n '2,47p' "$0"; exit 0 ;;
        *) _die "unknown arg: $arg" ;;
    esac
done

[ "$SKILLS_ONLY" = "1" ] && [ "$NO_SKILLS" = "1" ] && _die "--skills-only and --no-skills are exclusive"

drifted=()
report_lines=()

_report() {
    report_lines+=("$1")
}

for name in $(managed_plugins); do
    src="$(plugin_source_path "$name")"

    if [ "$SKILLS_ONLY" = "1" ]; then
        if [ -z "$src" ] || [ ! -d "$src" ]; then
            [ "$QUIET" = "0" ] && _report "  $name — source unmapped or missing, skills not checked"
            continue
        fi
        skill_lines="$(skill_state_lines "$src" "$name")"
        if [ -n "$skill_lines" ]; then
            case "$skill_lines" in *"$SKILLS_DRIFT_PREFIX"*) drifted+=("$name") ;; esac
            while IFS= read -r l; do _report "  $name — $l"; done <<< "$skill_lines"
        else
            if [ "$QUIET" = "0" ]; then
                if [ -n "$(declared_skills "$src" "$name")" ]; then
                    _report "  $name — skills clean"
                else
                    _report "  $name — no skills declared"
                fi
            fi
        fi
        continue
    fi

    if [ -z "$src" ]; then
        _report "  $name — unmapped (not in $PLUGIN_SOURCES_FILE, skipping check)"
        continue
    fi
    if [ ! -d "$src" ]; then
        _report "  $name — mapped source missing at $src ⚠"
        continue
    fi
    if [ ! -f "$src/.sonata-plugin-build.json" ]; then
        _report "  $name — no .sonata-plugin-build.json at $src ⚠"
        continue
    fi

    head_sha="$(source_head_sha "$src")"
    deployed_sha="$(get_deployed_sha "$name")"
    dirty="$(source_is_dirty "$src")"

    short_head="${head_sha:0:10}"
    short_deployed="${deployed_sha:0:10}"

    is_drift=0
    reasons=()
    ahead_lines=()

    if [ -z "$deployed_sha" ]; then
        is_drift=1
        reasons+=("no .deployed-sha (never deployed via drift-aware flow)")
    elif [ "$head_sha" != "$deployed_sha" ] && [ "$(source_changed_since "$src" "$deployed_sha")" = "1" ]; then
        is_drift=1
        reasons+=("source HEAD=$short_head, deployed=$short_deployed")
    fi

    if [ "$dirty" = "1" ]; then
        is_drift=1
        reasons+=("uncommitted changes in $src")
    fi

    if [ "$NO_SKILLS" = "0" ]; then
        while IFS= read -r l; do
            [ -z "$l" ] && continue
            case "$l" in "$SKILLS_AHEAD_PREFIX"*) ahead_lines+=("$l"); continue ;; esac
            is_drift=1
            reasons+=("$l")
        done <<< "$(skill_state_lines "$src" "$name")"
    fi

    if [ "$is_drift" = "1" ]; then
        drifted+=("$name")
        _report "  $name — DRIFT: $(printf '%s; ' "${reasons[@]}")"
    else
        [ "$QUIET" = "0" ] && _report "  $name — clean ($short_deployed)"
    fi
    for l in ${ahead_lines[@]+"${ahead_lines[@]}"}; do _report "  $name — $l"; done
done

# ---- output ----

if [ "$NAMES_ONLY" = "1" ]; then
    [ "${#drifted[@]}" -gt 0 ] && printf '%s\n' "${drifted[@]}"
elif [ "$SKILLS_ONLY" = "1" ]; then
    if [ "${#report_lines[@]}" -gt 0 ]; then
        printf '%s\n' "${report_lines[@]}"
    fi
    if [ "${#drifted[@]}" -eq 0 ] && [ "$QUIET" = "0" ]; then
        echo "==> plugin skills: no drift"
    fi
else
    if [ "${#drifted[@]}" -eq 0 ]; then
        echo "==> managed plugins: no drift"
    else
        echo "==> managed plugins: ${#drifted[@]} drifted"
    fi
    for line in ${report_lines[@]+"${report_lines[@]}"}; do
        echo "$line"
    done
    if [ "${#drifted[@]}" -gt 0 ]; then
        echo
        echo "To deploy each drifted plugin locally:"
        for d in "${drifted[@]}"; do
            echo "  ./scripts/deploy-plugin-local.sh $d"
        done
        echo
        echo "Or on scout: ./scripts/deploy-plugin-scout.sh <name>"
    fi
fi

[ "${#drifted[@]}" -eq 0 ]
