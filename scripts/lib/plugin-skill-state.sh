#!/usr/bin/env bash
# plugin-skill-state.sh — how a plugin's declared skills compare with the live
# copies in ~/.claude/skills. Shared by check-plugin-drift.sh (reports it) and
# deploy-plugin-local.sh (refuses to overwrite unmerged work). Never invoke
# directly; source it after plugin-deploy-common.sh.
#
# States, per declared skill:
#   (nothing)             live equals the source tree
#   skills ahead of main  every differing live file is byte-identical to one
#                         open (unmerged) origin branch: installed on purpose,
#                         ahead of its PR. A reinstall would erase it.
#   skills drift          anything else
#   both                  ahead, AND main has since edited a differing file, so
#                         agents are missing a merged edit too
#
# Why: on 2026-12-18 deploy-local reinstalled prstar and silently replaced
# PR #13's ci-gate.sh with main's older copy (memory c7017f4b).

# Overridable so a test can point at a COPY of the skills dir instead of the
# live one agents read.
LIVE_SKILLS_DIR="${PLUGIN_DRIFT_SKILLS_DIR:-$HOME/.claude/skills}"
SKILLS_AHEAD_PREFIX="skills ahead of main:"
SKILLS_DRIFT_PREFIX="skills drift:"
SKILL_GIT_TIMEOUT_S=60

# declared_skills <source-dir> <name> → newline-separated slugs from the
# manifest's "skills" array (empty if none). plutil ships with macOS, so the
# scheduled run needs nothing on PATH.
declared_skills() {
    local manifest="$1/$2.plugin.json" i=0 slug
    [ -f "$manifest" ] || return 0
    while slug="$(/usr/bin/plutil -extract "skills.$i" raw -o - "$manifest" 2>/dev/null)"; do
        printf '%s\n' "$slug"
        i=$((i + 1))
    done
}

# _git_net <source-dir> <git args...> → git that can't prompt or hang (macOS has
# no `timeout`). stdin is /dev/null because ssh would otherwise swallow the
# plugin list deploy-local's loop is reading.
_git_net() {
    local src="$1"; shift
    GIT_TERMINAL_PROMPT=0 GIT_SSH_COMMAND="${GIT_SSH_COMMAND:-ssh} -o BatchMode=yes -o ConnectTimeout=10" \
        /usr/bin/perl -e 'alarm shift; exec @ARGV or exit 127' "$SKILL_GIT_TIMEOUT_S" \
        /usr/bin/git -C "$src" "$@" </dev/null 2>/dev/null
}

# open_branches <source-dir> → "<sha> main", then "<sha> <branch>" for each
# origin branch not merged into it. Returns 1 if origin can't be read.
# The list comes from ls-remote, not refs/remotes: a local ref outlives a
# branch deleted on GitHub, and pruning someone's refs isn't a check's job.
open_branches() {
    local src="$1" heads main sha ref
    heads="$(_git_net "$src" ls-remote --heads origin)" || return 1
    main="$(printf '%s\n' "$heads" | /usr/bin/awk '$2 == "refs/heads/main" { print $1 }')"
    [ -n "$main" ] || return 1
    while read -r sha ref; do
        if ! /usr/bin/git -C "$src" cat-file -e "${sha}^{commit}" 2>/dev/null; then
            _git_net "$src" fetch --quiet --no-tags --no-recurse-submodules origin \
                '+refs/heads/*:refs/remotes/origin/*' || return 1
            break
        fi
    done <<< "$heads"
    printf '%s main\n' "$main"
    while read -r sha ref; do
        [ "$ref" = "refs/heads/main" ] && continue
        /usr/bin/git -C "$src" cat-file -e "${sha}^{commit}" 2>/dev/null || continue
        /usr/bin/git -C "$src" merge-base --is-ancestor "$sha" "$main" 2>/dev/null && continue
        printf '%s %s\n' "$sha" "${ref#refs/heads/}"
    done <<< "$heads"
}

# differing_files <live-dir> <source-skill-dir> → relative paths whose content
# differs or that exist on one side only.
differing_files() {
    local live="$1" srcdir="$2" rel
    { (cd "$live" && /usr/bin/find . \( -type f -o -type l \))
      (cd "$srcdir" && /usr/bin/find . \( -type f -o -type l \)); } |
        /usr/bin/sed 's|^\./||' | /usr/bin/grep -vE '(^|/)(\.plugin-owner|\.DS_Store)$' | /usr/bin/sort -u |
        while IFS= read -r rel; do
            /usr/bin/cmp -s "$live/$rel" "$srcdir/$rel" || printf '%s\n' "$rel"
        done
}

# matching_branch <source-dir> <slug> <open_branches output> → if every
# differing live file matches one open branch, prints two lines: the branch, and
# the differing files main has edited since it forked (comma-separated, may be
# empty). Returns 1 when no branch matches. Prefers a branch missing nothing.
matching_branch() {
    local src="$1" slug="$2" branches="$3"
    local live="$LIVE_SKILLS_DIR/$slug" prefix main files rel path blob base_blob
    local sha name base is_new behind best="" best_behind="" blobs=""
    prefix="$(/usr/bin/git -C "$src" rev-parse --show-prefix 2>/dev/null)" || return 1
    prefix="${prefix}skills/$slug"
    files="$(differing_files "$live" "$src/skills/$slug")"
    [ -n "$files" ] || return 1

    # One "<blob> <relpath>" row per differing file; "-" = absent from live.
    while IFS= read -r rel; do
        if [ -e "$live/$rel" ]; then
            blob="$(/usr/bin/git -C "$src" hash-object --path="$prefix/$rel" "$live/$rel" 2>/dev/null)" || return 1
        else
            blob="-"
        fi
        blobs="$blobs$blob $rel"$'\n'
    done <<< "$files"
    blobs="${blobs%$'\n'}"
    main="$(printf '%s\n' "$branches" | /usr/bin/awk 'NR == 1 { print $1 }')"

    while read -r sha name; do
        [ -n "$sha" ] && [ "$sha" != "$main" ] || continue
        base="$(/usr/bin/git -C "$src" merge-base "$main" "$sha" 2>/dev/null)" || continue
        is_new=0; behind=""
        while read -r blob rel; do
            path="$prefix/$rel"
            [ "$(_blob_at "$src" "$sha" "$path")" = "$blob" ] || continue 2
            # A match only means "ahead" if the branch introduced this content.
            # Otherwise live is just an OLD main copy, which any stale branch
            # also holds, or one main already took (a squash merge).
            base_blob="$(_blob_at "$src" "$base" "$path")"
            if [ "$blob" != "$base_blob" ] && ! _on_main_since "$src" "$base" "$main" "$blob" "$path"; then
                is_new=1
            fi
            [ "$(_blob_at "$src" "$main" "$path")" = "$base_blob" ] || behind="${behind:+$behind, }$rel"
        done <<< "$blobs"
        [ "$is_new" = "1" ] || continue
        if [ -z "$best" ] || [ -z "$behind" ]; then best="$name"; best_behind="$behind"; fi
        [ -z "$behind" ] && break
    done <<< "$branches"
    [ -n "$best" ] || return 1
    printf '%s\n%s\n' "$best" "$best_behind"
}

# _blob_at <source-dir> <commit> <repo-path> → blob sha, or "-" if absent
_blob_at() {
    /usr/bin/git -C "$1" rev-parse --quiet --verify "$2:$3" 2>/dev/null || printf '%s\n' -
}

# _on_main_since <source-dir> <base> <main> <blob> <repo-path> → 0 if main held
# exactly this content at that path at some commit after <base>.
_on_main_since() {
    [ "$4" != "-" ] || return 1
    [ -n "$(/usr/bin/git -C "$1" log -1 --format=%H --find-object="$4" "$2..$3" -- ":(top,literal)$5" 2>/dev/null)" ]
}

# skill_state_lines <source-dir> <name> → one line per declared skill that isn't
# clean, starting with SKILLS_AHEAD_PREFIX or SKILLS_DRIFT_PREFIX (two lines when
# both hold). Touches the network only if a skill differs, once per plugin.
skill_state_lines() {
    local src="$1" name="$2" slug live owner match branch behind
    local branches="" origin_state="unread"
    while IFS= read -r slug; do
        [ -n "$slug" ] || continue
        live="$LIVE_SKILLS_DIR/$slug"
        if [ ! -d "$src/skills/$slug" ]; then
            printf '%s %s (declared but no %s/skills/%s)\n' "$SKILLS_DRIFT_PREFIX" "$slug" "$src" "$slug"
            continue
        elif [ ! -d "$live" ]; then
            printf '%s %s (not installed at %s)\n' "$SKILLS_DRIFT_PREFIX" "$slug" "$live"
            continue
        elif /usr/bin/diff -rq --exclude=.plugin-owner --exclude=.DS_Store "$live" "$src/skills/$slug" >/dev/null 2>&1; then
            continue
        fi

        owner="$(/bin/cat "$live/.plugin-owner" 2>/dev/null | /usr/bin/tr -d '[:space:]')" || true
        if [ "$owner" != "$name" ]; then
            # installPluginSkills skips a slot it doesn't own, so a reinstall
            # will NOT fix (or erase) this one; say so.
            printf "%s %s (live copy owned by '%s', reinstall won't overwrite)\n" "$SKILLS_DRIFT_PREFIX" "$slug" "${owner:-nobody}"
            continue
        fi

        if [ "$origin_state" = "unread" ]; then
            if branches="$(open_branches "$src")"; then origin_state="ok"; else origin_state="failed"; fi
        fi
        if [ "$origin_state" = "failed" ]; then
            printf "%s %s (couldn't fetch origin, so open branches were NOT compared)\n" "$SKILLS_DRIFT_PREFIX" "$slug"
        elif match="$(matching_branch "$src" "$slug" "$branches")"; then
            branch="${match%%$'\n'*}"
            behind=""
            case "$match" in *$'\n'*) behind="${match#*$'\n'}" ;; esac
            printf '%s %s (matches origin/%s)\n' "$SKILLS_AHEAD_PREFIX" "$slug" "$branch"
            if [ -n "$behind" ]; then
                printf "%s %s (installed from origin/%s, which lacks main's newer edits to: %s)\n" \
                    "$SKILLS_DRIFT_PREFIX" "$slug" "$branch" "$behind"
            fi
        else
            printf '%s %s\n' "$SKILLS_DRIFT_PREFIX" "$slug"
        fi
    done <<< "$(declared_skills "$src" "$name")"
}
