#!/usr/bin/env bash
# native-check.sh — does this code need a new store build, or can it go out as
# an OTA? Answered by Expo's native fingerprint, as one JSON document on stdout.
#
#   scripts/native-check.sh (--current | --targets X.Y.Z[,…] | --ref REF)
#                           [--against X.Y.Z] [--cherry-pick SHA[,SHA…]]
#                           [--force-runtime] [--branch NAME] [--pretty]
#
#   --current       origin/<branch> against its own version's store build
#   --targets       released versions (release/<v> or tag v<v>, plus any
#                   --cherry-pick), each against its own store build; with
#                   --force-runtime, origin/<branch> against each of them
#   --ref           any commit-ish (e.g. origin/dev), against --against or its
#                   own version's store build
#   --branch        base branch for --current/--force-runtime (default
#                   $HARBOR_BASE_BRANCH, main)
#   --worktree NAME check --ref in .worktrees/check-NAME (default from REF), so
#                   repeated checks of moving commits reuse one install
#
# Takes ota.sh's arguments too and ignores the ones it doesn't need, so Harbor
# can pass the OTA form as is. For each target it checks out exactly what would
# ship (detached, in .worktrees/check-*, cherry-picks applied, dependencies
# installed), fingerprints it, and compares that with the store build's
# fingerprint (tag v<version>; computed at the tag and cached when the tag
# doesn't record it). verdict is same (same native code; patches/ may differ in
# JavaScript only), gitignore-only (only .gitignore differs,
# which Expo hashes but can't change the build), native, or error. `changes`
# lists every fingerprint source that differs, labelled, with the commits that
# changed it.
#
# Read-only for the repo and the remote: no branches, pushes or EAS calls.
# Progress goes to stderr. Exits 0 when it could answer, whatever the verdict.
set -euo pipefail

TARGETS_ARG=""
CURRENT=0
REF=""
AGAINST=""
CHERRY_ARG=""
FORCE=0
WT_NAME=""
BASE=""
JQ_FLAGS=(-c)

usage() { echo "native-check.sh: $*" >&2; exit 2; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    --targets) TARGETS_ARG="${2:?--targets needs X.Y.Z[,X.Y.Z]}"; shift 2 ;;
    --current) CURRENT=1; shift ;;
    --ref) REF="${2:?--ref needs a commit-ish}"; shift 2 ;;
    --against) AGAINST="${2:?--against needs X.Y.Z}"; shift 2 ;;
    --cherry-pick) CHERRY_ARG="${2:?--cherry-pick needs SHA[,SHA]}"; shift 2 ;;
    --force-runtime) FORCE=1; shift ;;
    --branch) BASE="${2:?--branch needs a name}"; shift 2 ;;
    --worktree) WT_NAME="${2:?--worktree needs a name}"; shift 2 ;;
    --pretty) JQ_FLAGS=(); shift ;;
    # ota.sh's arguments, accepted so Harbor can pass the OTA form unchanged.
    --channel|--platform|--message|--rollout) shift 2 ;;
    --critical|--skip-fingerprint|--dry-run|--yes) shift ;;
    -h|--help) awk 'NR > 1 { if (!/^#/) exit; sub(/^# ?/, ""); print }' "$0"; exit 0 ;;
    *) usage "unknown option $1" ;;
  esac
done
[[ $((CURRENT + (${#TARGETS_ARG} > 0 ? 1 : 0) + (${#REF} > 0 ? 1 : 0))) == 1 ]] || usage "use one of --current, --targets or --ref"

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
# shellcheck source=lib/harbor-common.sh
source "$ROOT/scripts/lib/harbor-common.sh"
BASE="${BASE:-$HARBOR_BASE_BRANCH}"
command -v jq >/dev/null || { echo "native-check.sh: jq is required" >&2; exit 1; }

TARGETS=()
[[ -z "$TARGETS_ARG" ]] || IFS=',' read -r -a TARGETS <<<"${TARGETS_ARG// /}"
CHERRIES=()
[[ -z "$CHERRY_ARG" ]] || IFS=',' read -r -a CHERRIES <<<"${CHERRY_ARG// /}"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

git fetch --quiet --tags origin 2>/dev/null || echo "native-check.sh: couldn't fetch origin; using local refs" >&2

ROWS=()
# check <target> <runtime> <source-ref> <worktree-name> [cherry-pick…]
check() {
  local target="$1" rt="$2" src="$3" name="$4" wt src_commit commit="" tag_commit="" changes='[]'
  shift 4
  wt="$ROOT/.worktrees/check-$name"
  src_commit="$(git rev-parse -q --verify "$src^{commit}" || true)"
  NC_VERDICT=error NC_ERROR="" NC_HASH="" NC_BASE_HASH="" NC_JS_PATCHES=""
  mkdir -p "$TMP/$name"
  echo "── $target: $src against v$rt ──" >&2
  if [[ -z "$src_commit" ]]; then
    NC_ERROR="$src not found"
  elif ! tag_commit="$(git rev-parse -q --verify "v$rt^{commit}")"; then
    NC_ERROR="no tag v$rt: $rt was never released, so there's no store build to compare with"
  elif ! harbor_detached_worktree "$wt" "$src_commit" "$@"; then
    NC_ERROR="couldn't check out $src in ${wt#"$ROOT"/}"
    [[ $# -eq 0 ]] || NC_ERROR="couldn't apply the cherry-picks onto $src in ${wt#"$ROOT"/} (conflict?)"
  else
    commit="$(git -C "$wt" rev-parse HEAD)"
    if native_compare "$wt" "$rt" "$TMP/$name"; then
      changes="$(native_changes "$TMP/$name/diff.json" "$tag_commit" "$commit")"
    fi
  fi
  case "$NC_VERDICT" in
    same) echo "✓ same native code as the v$rt store build${NC_JS_PATCHES:+ (JS-only patches changed)}" >&2 ;;
    gitignore-only) echo "✓ only .gitignore differs from the v$rt store build (not native)" >&2 ;;
    native) echo "✗ native changes since the v$rt store build: needs a store release" >&2 ;;
    *) echo "✗ $NC_ERROR" >&2 ;;
  esac
  ROWS+=("$(jq -cn --arg target "$target" --arg runtimeVersion "$rt" --arg source "$src" \
    --arg sourceCommit "$src_commit" --arg commit "$commit" --arg tagCommit "$tag_commit" \
    --arg verdict "$NC_VERDICT" --arg error "$NC_ERROR" --arg hash "$NC_HASH" --arg baseHash "$NC_BASE_HASH" \
    --argjson changes "$changes" --argjson cherryPicks "$(printf '%s\n' ${@+"$@"} | jq -R . | jq -sc 'map(select(length > 0))')" \
    'def n: if . == "" then null else . end;
     {target: $target, runtimeVersion: $runtimeVersion, tag: ("v" + $runtimeVersion), tagCommit: ($tagCommit | n),
      source: $source, sourceCommit: ($sourceCommit | n), cherryPicks: $cherryPicks, checkedCommit: ($commit | n),
      verdict: $verdict, native: ($verdict == "native"), error: ($error | n),
      hash: ($hash | n), baseHash: ($baseHash | n), changes: $changes}')")
}

if [[ -n "$REF" ]]; then
  config_at "$REF"
  check "$REF" "${AGAINST:-$CFG_RUNTIME}" "$REF" "${WT_NAME:-ref-$(tr -c 'A-Za-z0-9._-' '-' <<<"$REF" | sed 's/-*$//')}"
elif [[ "$CURRENT" == 1 ]]; then
  config_at "origin/$BASE"
  check current "${AGAINST:-$CFG_RUNTIME}" "origin/$BASE" current
elif [[ "$FORCE" == 1 ]]; then
  for v in "${TARGETS[@]}"; do check "$v" "$v" "origin/$BASE" "force-$v"; done
else
  for v in "${TARGETS[@]}"; do
    if resolve_release_ref "$v"; then
      check "$v" "$v" "$RR_REF" "$v" ${CHERRIES[@]+"${CHERRIES[@]}"}
    else
      ROWS+=("$(jq -cn --arg v "$v" --arg e "$RR_ERROR" \
        '{target: $v, runtimeVersion: $v, tag: ("v" + $v), verdict: "error", native: false, error: $e, changes: []}')")
    fi
  done
fi

rows='[]'
[[ ${#ROWS[@]} -eq 0 ]] || rows="$(printf '%s\n' "${ROWS[@]}" | jq -sc .)"
jq -n ${JQ_FLAGS[@]+"${JQ_FLAGS[@]}"} --argjson targets "$rows" \
  '{schema: 1, generatedAt: (now | todate), targets: $targets,
    native: ($targets | any(.verdict == "native")), errors: ($targets | map(select(.error) | .error))}'
