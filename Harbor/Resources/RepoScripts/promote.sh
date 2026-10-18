#!/usr/bin/env bash
# promote.sh — move what's been tested on the dev branch to the base branch,
# so OTAs can ship it.
#
#   scripts/promote.sh [--from BRANCH] [--to BRANCH] [--dry-run] [--yes]
#
#   --from      default $HARBOR_DEV_BRANCH (dev)
#   --to        default $HARBOR_BASE_BRANCH (main)
#
# Local first: promotes your local <from> branch, commits not pushed yet
# included, and pushes it to origin/<from> first. When local <from> is only
# behind origin/<from>, origin/<from> is promoted (it has everything yours
# does); when they've diverged it stops, so you can pull first. <to> works the
# same way: unpushed commits on local <to> go out with the promotion.
#
# The promotion is a fast-forward push when <to> is behind, else a merge
# commit made in .worktrees/promote (this checkout's files are never touched).
# Every push names an exact commit, so it's rejected rather than merged if
# someone pushed meanwhile. Stops on a merge conflict without pushing.
# Uncommitted changes can't be promoted; they're reported so you can commit
# them first.
#
# Also reports, exactly (Expo's native fingerprint, via native-check.sh),
# whether <to> as it will be after the promotion has native changes since its
# last release tag. The would-be merge is checked as a temporary commit, so a
# merge is covered too. If it's native, OTAs from <to> are blocked until the
# next store release, and fixes for the live version go out as cherry-pick
# hotfixes (scripts/ota.sh --targets).
#
# Logs go to stderr. The last stdout line is always `RESULT_JSON:{...}`.
set -euo pipefail

FROM=""
TO=""
DRY_RUN=0
YES=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --from) FROM="${2:?--from needs a branch}"; shift 2 ;;
    --to) TO="${2:?--to needs a branch}"; shift 2 ;;
    --dry-run) DRY_RUN=1; shift ;;
    --yes|-y) YES=1; shift ;;
    -h|--help) awk 'NR > 1 { if (!/^#/) exit; sub(/^# ?/, ""); print }' "$0"; exit 0 ;;
    *) echo "promote.sh: unknown option $1" >&2; exit 2 ;;
  esac
done

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
# shellcheck source=lib/harbor-common.sh
source "$ROOT/scripts/lib/harbor-common.sh"
FROM="${FROM:-$HARBOR_DEV_BRANCH}"
TO="${TO:-$HARBOR_BASE_BRANCH}"
[[ "$FROM" != "$TO" ]] || { echo "promote.sh: --from and --to are the same branch ($FROM)" >&2; exit 2; }

log() { printf '%s\n' "$*" >&2; }
section() { log ""; log "── $* ──"; }
ok() { log "✓ $1"; }
run() { local q; q="$(printf '%q ' "$@")"; log "+ ${q% }"; [[ "$DRY_RUN" == 1 ]] || "$@"; }

STAGE=preflight
START=$SECONDS
TMP="$(mktemp -d)"
WT="$ROOT/.worktrees/promote"
FROM_COMMIT="" TO_COMMIT="" NEW_HEAD="" FF=false PUSHED=false LAST_TAG=""
FROM_SOURCE=origin TO_SOURCE=origin FROM_UNPUSHED=0 FROM_BEHIND=0 TO_UNPUSHED=0 UNCOMMITTED=0 CHECKED_OUT=""
echo '[]' >"$TMP/commits.json"
echo 'null' >"$TMP/native.json"
echo '[]' >"$TMP/conflicts.json"

str_or_null() { if [[ -n "$1" ]]; then jq -Rn --arg s "$1" '$s'; else echo null; fi; }

emit_result() {
  local code=$? ok=true error=null
  if [[ "$code" != 0 ]]; then
    ok=false
    error="$(jq -Rn --arg s "${FAIL_REASON:-failed during $STAGE (exit $code)}" '$s')"
  fi
  printf 'RESULT_JSON:%s\n' "$(jq -cn --argjson ok "$ok" --argjson error "$error" \
    --argjson dryRun "$([[ $DRY_RUN == 1 ]] && echo true || echo false)" \
    --arg from "$FROM" --arg to "$TO" \
    --argjson fromCommit "$(str_or_null "$FROM_COMMIT")" --argjson toCommit "$(str_or_null "$TO_COMMIT")" \
    --argjson newHead "$(str_or_null "$NEW_HEAD")" --argjson fastForward "$FF" --argjson pushed "$PUSHED" \
    --argjson lastRelease "$(str_or_null "$LAST_TAG")" \
    --arg fromSource "$FROM_SOURCE" --arg toSource "$TO_SOURCE" \
    --argjson fromUnpushed "$FROM_UNPUSHED" --argjson fromBehind "$FROM_BEHIND" --argjson toUnpushed "$TO_UNPUSHED" \
    --argjson uncommitted "$UNCOMMITTED" --argjson checkedOut "$(str_or_null "$CHECKED_OUT")" \
    --slurpfile commits "$TMP/commits.json" --slurpfile native "$TMP/native.json" \
    --slurpfile conflicts "$TMP/conflicts.json" \
    --argjson durationSec "$((SECONDS - START))" \
    '{$ok, $error, $dryRun, $from, $to, $fromCommit, $toCommit, $newHead, $fastForward, $pushed, $lastRelease,
      $fromSource, $toSource, $fromUnpushed, $fromBehind, $toUnpushed, $uncommitted, $checkedOut,
      commits: $commits[0], native: $native[0],
      conflicts: $conflicts[0], $durationSec}')"
  if [[ -d "$WT" ]]; then git worktree remove --force "$WT" >/dev/null 2>&1 || true; fi
  rmdir "$ROOT/.worktrees" 2>/dev/null || true
  rm -rf "$TMP"
}
command -v jq >/dev/null || { echo "promote.sh: jq is required" >&2; exit 1; }
trap emit_result EXIT
trap 'exit 143' TERM
trap 'exit 130' INT

fail() { FAIL_REASON="$1"; log "✗ $1"; exit 1; }

# native_after <commit>: whether <commit> (what <to> will be) has native changes
# since $LAST_TAG, from native-check.sh. Writes {verdict, against, changes,
# error} to $TMP/native.json.
native_after() {
  local out
  if out="$("$ROOT/scripts/native-check.sh" --ref "$1" --against "${LAST_TAG#v}" --worktree promote-check)" &&
     jq -e '.targets[0]' <<<"$out" >/dev/null 2>&1; then
    jq -c --arg against "$LAST_TAG" '.targets[0] | {verdict, against: $against, changes, error}' <<<"$out" >"$TMP/native.json"
  else
    jq -cn --arg against "$LAST_TAG" '{verdict: "error", against: $against, changes: [], error: "native-check.sh failed"}' >"$TMP/native.json"
  fi
}

# ── Preflight ────────────────────────────────────────────────────────────────
section "Preflight"
git fetch --quiet --prune --tags origin 2>/dev/null || fail "couldn't fetch origin"
ok "fetched origin"

# pick <branch>: the commit to use for <branch>, local first. Sets PICK_COMMIT,
# PICK_SOURCE (local|origin), PICK_AHEAD (local commits not on origin) and
# PICK_BEHIND (origin commits not local).
pick() {
  local branch="$1" has_local=0 has_origin=0
  PICK_AHEAD=0 PICK_BEHIND=0
  git rev-parse -q --verify "refs/heads/$branch" >/dev/null && has_local=1
  git rev-parse -q --verify "refs/remotes/origin/$branch" >/dev/null && has_origin=1
  if [[ $has_local == 0 && $has_origin == 0 ]]; then fail "no $branch branch, locally or on origin"; fi
  if [[ $has_local == 0 ]]; then
    PICK_COMMIT="$(git rev-parse "origin/$branch")" PICK_SOURCE=origin
    return
  fi
  if [[ $has_origin == 0 ]]; then
    PICK_COMMIT="$(git rev-parse "$branch")" PICK_SOURCE=local PICK_AHEAD="$(git rev-list --count "$branch")"
    return
  fi
  PICK_AHEAD="$(git rev-list --count "origin/$branch..$branch")"
  PICK_BEHIND="$(git rev-list --count "$branch..origin/$branch")"
  if [[ "$PICK_AHEAD" != 0 && "$PICK_BEHIND" != 0 ]]; then
    fail "local $branch and origin/$branch have diverged ($PICK_AHEAD local, $PICK_BEHIND on origin); pull $branch first"
  fi
  if [[ "$PICK_AHEAD" != 0 ]]; then
    PICK_COMMIT="$(git rev-parse "$branch")" PICK_SOURCE=local
  else
    PICK_COMMIT="$(git rev-parse "origin/$branch")" PICK_SOURCE=origin
  fi
}

pick "$FROM"
FROM_COMMIT="$PICK_COMMIT" FROM_SOURCE="$PICK_SOURCE" FROM_UNPUSHED="$PICK_AHEAD" FROM_BEHIND="$PICK_BEHIND"
if [[ "$FROM_UNPUSHED" != 0 ]]; then
  log "! local $FROM has $FROM_UNPUSHED commit(s) not on origin/$FROM; they're promoted and $FROM is pushed first"
elif [[ "$FROM_BEHIND" != 0 ]]; then
  log "! local $FROM is $FROM_BEHIND commit(s) behind origin/$FROM; promoting origin/$FROM"
fi
pick "$TO"
TO_COMMIT="$PICK_COMMIT" TO_SOURCE="$PICK_SOURCE" TO_UNPUSHED="$PICK_AHEAD"
[[ "$TO_UNPUSHED" == 0 ]] || log "! local $TO has $TO_UNPUSHED commit(s) not on origin/$TO; they go out with the promotion"

CHECKED_OUT="$(git branch --show-current 2>/dev/null || true)"
UNCOMMITTED="$(git status --porcelain --untracked-files=no | wc -l | tr -d ' ')"
if [[ "$UNCOMMITTED" != 0 ]]; then
  log "! ${UNCOMMITTED} uncommitted change(s) on ${CHECKED_OUT:-a detached HEAD}; commit them to promote them"
fi

git log --no-merges --format='%H%x1f%s%x1f%an%x1f%aI' "$TO_COMMIT..$FROM_COMMIT" |
  jq -R -s 'split("\n") | map(select(length > 0) | split("\u001f") | {sha: .[0], subject: .[1], author: .[2], date: .[3]})' \
  >"$TMP/commits.json"
COUNT="$(jq length "$TMP/commits.json")"
if [[ "$(git rev-list --count "$TO_COMMIT..$FROM_COMMIT")" == 0 ]]; then
  ok "$TO already has everything on $FROM; nothing to promote"
  NEW_HEAD="$TO_COMMIT"
  STAGE=done
  exit 0
fi
ok "$COUNT commit(s) on $FROM that $TO doesn't have"
jq -r '.[] | "    \(.sha[0:7]) \(.subject)"' "$TMP/commits.json" | sed -n 1,30p >&2

if git merge-base --is-ancestor "$TO_COMMIT" "$FROM_COMMIT"; then
  FF=true
  ok "$TO can fast-forward to $FROM (no merge commit)"
else
  log "! $TO has $(git rev-list --count "$FROM_COMMIT..$TO_COMMIT") commit(s) $FROM doesn't; a merge commit will be made"
fi

LAST_TAG="$(git tag -l 'v[0-9]*.[0-9]*.[0-9]*' --sort=-v:refname --merged "$TO_COMMIT" | sed -n 1p)"
if [[ -n "$LAST_TAG" ]]; then
  # What <to> will be: <from> itself on a fast-forward, else the merge, built
  # as an unreferenced commit (no branch moves). A conflicting merge can't be
  # checked; the merge step below stops on it anyway.
  AFTER="$FROM_COMMIT"
  if [[ "$FF" != true ]]; then
    AFTER=""
    if TREE="$(git merge-tree --write-tree "$TO_COMMIT" "$FROM_COMMIT" 2>/dev/null | sed -n 1p)" && [[ -n "$TREE" ]]; then
      AFTER="$(git commit-tree "$TREE" -p "$TO_COMMIT" -p "$FROM_COMMIT" -m "Preview: merge $FROM into $TO")"
    fi
  fi
  if [[ -n "$AFTER" ]]; then
    log "Checking native changes since $LAST_TAG (Expo fingerprint)…"
    native_after "$AFTER"
    case "$(jq -r .verdict "$TMP/native.json")" in
      same) ok "no native changes since $LAST_TAG: OTAs from $TO stay possible" ;;
      gitignore-only) ok "only .gitignore differs from $LAST_TAG (not native): OTAs from $TO stay possible" ;;
      native)
        log "! after this, $TO has native changes since $LAST_TAG, so OTAs from $TO are blocked until the next"
        log "  store release; hotfix ${LAST_TAG#v} with cherry-picks instead. What changed:"
        jq -r '.changes[] | select(.category | startswith(".gitignore") | not) | "    • \(.category): \(.detail)"' "$TMP/native.json" | sed -n 1,20p >&2 ;;
      *) log "! couldn't check native changes since $LAST_TAG: $(jq -r '.error // "unknown error"' "$TMP/native.json")" ;;
    esac
  fi
fi

if [[ "$YES" != 1 && "$DRY_RUN" != 1 ]]; then
  if [[ -t 0 ]]; then
    read -r -p "Promote $COUNT commit(s) from $FROM to $TO and push? [y/N] " REPLY >&2
    [[ "$REPLY" =~ ^[Yy] ]] || { log "Not promoting; nothing was changed."; STAGE=done; exit 0; }
  else
    fail "stdin isn't a terminal, so promoting needs --yes"
  fi
fi

# ── Promote ──────────────────────────────────────────────────────────────────
if [[ "$FROM_UNPUSHED" != 0 ]]; then
  STAGE=push-$FROM
  section "Push $FROM"
  # An exact commit: a fast-forward of origin/$FROM, or rejected.
  run git push --quiet origin "$FROM_COMMIT:refs/heads/$FROM"
fi

if [[ "$FF" == true ]]; then
  STAGE=push
  section "Fast-forward $TO"
  # Pushing the exact commit (not a branch name) makes this a pure fast-forward;
  # if someone pushed to $TO meanwhile, the push is rejected rather than merged.
  run git push --quiet origin "$FROM_COMMIT:refs/heads/$TO"
  NEW_HEAD="$FROM_COMMIT"
else
  STAGE=merge
  section "Merge $FROM into $TO"
  run mkdir -p "$ROOT/.worktrees"
  if [[ -d "$WT" ]]; then git worktree remove --force "$WT" >/dev/null 2>&1 || true; fi
  run git worktree add --quiet --detach "$WT" "$TO_COMMIT"
  if ! run git -C "$WT" merge --quiet --no-ff --no-edit -m "Merge branch '$FROM' into $TO" "$FROM_COMMIT"; then
    git -C "$WT" diff --name-only --diff-filter=U | jq -R -s 'split("\n") | map(select(length > 0))' >"$TMP/conflicts.json"
    git -C "$WT" merge --abort 2>/dev/null || true
    log "Conflicting files:"
    jq -r '.[] | "    \(.)"' "$TMP/conflicts.json" >&2
    fail "merging $FROM into $TO conflicts; resolve it in a pull request, then promote again"
  fi
  [[ "$DRY_RUN" == 1 ]] || NEW_HEAD="$(git -C "$WT" rev-parse HEAD)"
  STAGE=push
  run git -C "$WT" push --quiet origin "HEAD:refs/heads/$TO"
fi
[[ "$DRY_RUN" == 1 ]] || PUSHED=true

# Keep the local branch in step when it isn't checked out (fetch refuses otherwise).
if [[ "$DRY_RUN" != 1 ]]; then
  git fetch --quiet origin "$TO:$TO" 2>/dev/null || git fetch --quiet origin "$TO" 2>/dev/null || true
fi

STAGE=done
section "Done"
log "$([[ $DRY_RUN == 1 ]] && echo 'Would promote' || echo 'Promoted') $COUNT commit(s) from $FROM to $TO in $((SECONDS - START))s."
