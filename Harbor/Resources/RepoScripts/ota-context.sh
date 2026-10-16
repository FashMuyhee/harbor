#!/usr/bin/env bash
# ota-context.sh — what an OTA would ship, as one JSON document on stdout.
#
#   scripts/ota-context.sh (--targets X.Y.Z[,…] | --current) --channel NAME
#                          [--cherry-pick SHA[,SHA…]] [--force-runtime] [--branch NAME]
#                          [--max-diff-kb N] [--pretty]
#
# Same arguments as ota.sh. For each target it finds the source (release/<v> or
# tag v<v>, or origin/<branch> for --current/--force-runtime) and the "since"
# point: the commit of the last OTA on that channel+runtime (EAS records it),
# else the build tag v<runtime>. It then reports the commits and changed files in between, the
# files that can affect native code, a diff (lockfiles and binaries left out,
# truncated to --max-diff-kb, default 60), and a draft update message built
# from the commit subjects.
#
# Read-only: no worktrees, no pushes, no EAS writes. Harbor uses it for the
# "Draft" and "Ask Claude" buttons. Progress/errors go to stderr.
set -euo pipefail

TARGETS_ARG=""
CURRENT=0
CHANNEL=""
CHERRY_ARG=""
FORCE=0
BASE=""
MAX_DIFF_KB=60
JQ_FLAGS=(-c)

usage() { echo "ota-context.sh: $*" >&2; exit 2; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    --targets) TARGETS_ARG="${2:?--targets needs X.Y.Z[,X.Y.Z]}"; shift 2 ;;
    --current) CURRENT=1; shift ;;
    --channel) CHANNEL="${2:?--channel needs a name}"; shift 2 ;;
    --cherry-pick) CHERRY_ARG="${2:?--cherry-pick needs SHA[,SHA]}"; shift 2 ;;
    --force-runtime) FORCE=1; shift ;;
    --branch) BASE="${2:?--branch needs a name}"; shift 2 ;;
    --max-diff-kb) MAX_DIFF_KB="${2:?--max-diff-kb needs a number}"; shift 2 ;;
    --pretty) JQ_FLAGS=(); shift ;;
    # Accepted so Harbor can pass ota.sh's arguments unchanged.
    --platform|--message|--rollout) shift 2 ;;
    --critical|--skip-fingerprint|--dry-run|--yes) shift ;;
    -h|--help) awk 'NR > 1 { if (!/^#/) exit; sub(/^# ?/, ""); print }' "$0"; exit 0 ;;
    *) usage "unknown option $1" ;;
  esac
done

[[ -n "$CHANNEL" ]] || usage "--channel is required"
[[ "$CURRENT" == 1 || -n "$TARGETS_ARG" ]] || usage "--targets or --current is required"

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
# shellcheck source=lib/harbor-common.sh
source "$ROOT/scripts/lib/harbor-common.sh"
BASE="${BASE:-$HARBOR_BASE_BRANCH}"
command -v jq >/dev/null || { echo "ota-context.sh: jq is required" >&2; exit 1; }

TARGETS=()
[[ -z "$TARGETS_ARG" ]] || IFS=',' read -r -a TARGETS <<<"${TARGETS_ARG// /}"
CHERRIES=()
[[ -z "$CHERRY_ARG" ]] || IFS=',' read -r -a CHERRIES <<<"${CHERRY_ARG// /}"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

git fetch --quiet --tags origin 2>/dev/null || echo "ota-context.sh: couldn't fetch origin; using local refs" >&2

# Left out of the diff: lockfiles and binary/generated assets.
DIFF_EXCLUDES=(':(exclude)package-lock.json' ':(exclude)yarn.lock' ':(exclude)pnpm-lock.yaml'
  ':(exclude)*.png' ':(exclude)*.jpg' ':(exclude)*.jpeg' ':(exclude)*.gif' ':(exclude)*.webp'
  ':(exclude)*.ttf' ':(exclude)*.otf' ':(exclude)*.mp3' ':(exclude)*.mp4' ':(exclude)*.lottie' ':(exclude)*.snap')

# last_ota_commit <runtime>: sets LAST_COMMIT / LAST_LABEL from the newest update
# on this channel+runtime, if EAS recorded a commit we have locally.
last_ota_commit() {
  LAST_COMMIT="" LAST_LABEL=""
  local group msg
  group="$("${EAS[@]}" update:list --branch "$CHANNEL" --runtime-version "$1" --limit 1 --json --non-interactive 2>/dev/null |
    jq -r '(.currentPage? // .)[0] | .group // empty' 2>/dev/null || true)"
  [[ -n "$group" ]] || return 0
  "${EAS[@]}" update:view "$group" --json >"$TMP/view.json" 2>/dev/null || return 0
  LAST_COMMIT="$(jq -r '.[0].gitCommitHash // empty' "$TMP/view.json")"
  msg="$(jq -r '.[0].message // empty' "$TMP/view.json")"
  LAST_LABEL="$(sed -nE 's/^([0-9]+\.[0-9]+\.[0-9]+\+ota\.[0-9]+) — .*/\1/p' <<<"$msg")"
  if [[ -n "$LAST_COMMIT" ]] && ! git cat-file -e "$LAST_COMMIT^{commit}" 2>/dev/null; then
    echo "ota-context.sh: last OTA commit ${LAST_COMMIT:0:7} isn't in this clone" >&2
    LAST_COMMIT=""
  fi
}

# draft_message <commits.json>: commit subjects as one short update message.
draft_message() {
  jq -r '[.[] | .subject | select(test("^chore\\(release\\)") | not) | sub(" \\(#[0-9]+\\)$"; "")] as $s
    | if ($s | length) == 0 then ""
      elif ($s | length) == 1 then $s[0]
      else ($s[0:3] | join("; ")) + (if ($s | length) > 3 then " (+\(($s | length) - 3) more)" else "" end)
      end' "$1"
}

ROWS=()
add_target() {  # target runtime source
  local target="$1" rt="$2" src="$3" since="" kind="none" label="" sha i
  local src_commit; src_commit="$(git rev-parse "$src^{commit}")"

  last_ota_commit "$rt"
  if [[ -n "$LAST_COMMIT" ]]; then
    since="$LAST_COMMIT" kind="lastOTA" label="$LAST_LABEL"
  elif git rev-parse -q --verify "refs/tags/v$rt" >/dev/null; then
    since="$(git rev-parse "v$rt^{commit}")" kind="buildTag" label="v$rt"
  fi

  # Commits: since..source (newest first), then any cherry-picks on top.
  if [[ -n "$since" ]]; then
    git log --no-merges --format='%H%x1f%s%x1f%an%x1f%aI' "$since..$src_commit" >"$TMP/log.txt"
  else
    git log --no-merges -n 20 --format='%H%x1f%s%x1f%an%x1f%aI' "$src_commit" >"$TMP/log.txt"
  fi
  : >"$TMP/cherry.txt"
  for sha in ${CHERRIES[@]+"${CHERRIES[@]}"}; do
    git log -1 --format='%H%x1f%s%x1f%an%x1f%aI' "$sha" >>"$TMP/cherry.txt" 2>/dev/null || true
  done
  jq -R -s 'split("\n") | map(select(length > 0) | split("\u001f")
      | {sha: .[0], subject: .[1], author: .[2], date: .[3], cherryPick: false})' "$TMP/log.txt" >"$TMP/c1.json"
  jq -R -s 'split("\n") | map(select(length > 0) | split("\u001f")
      | {sha: .[0], subject: .[1], author: .[2], date: .[3], cherryPick: true})' "$TMP/cherry.txt" >"$TMP/c2.json"
  jq -s '.[1] + .[0]' "$TMP/c1.json" "$TMP/c2.json" >"$TMP/commits.json"

  # Files and diff. Without a since point there's nothing to diff against.
  : >"$TMP/numstat.txt"
  : >"$TMP/diff.txt"
  if [[ -n "$since" ]]; then
    git diff --numstat "$since" "$src_commit" >>"$TMP/numstat.txt"
    git diff "$since" "$src_commit" -- . "${DIFF_EXCLUDES[@]}" >>"$TMP/diff.txt"
  fi
  for sha in ${CHERRIES[@]+"${CHERRIES[@]}"}; do
    git show --numstat --format= "$sha" >>"$TMP/numstat.txt" 2>/dev/null || true
    git show --format='# cherry-pick %h %s' "$sha" -- . "${DIFF_EXCLUDES[@]}" >>"$TMP/diff.txt" 2>/dev/null || true
  done
  jq -R -s --arg re "$NATIVE_RE" 'split("\n") | map(select(length > 0) | split("\t")
      | {path: .[2], additions: (.[0] | tonumber? // null), deletions: (.[1] | tonumber? // null)})
    | group_by(.path) | map({path: .[0].path, additions: (map(.additions // 0) | add), deletions: (map(.deletions // 0) | add),
                              native: (.[0].path | test($re))})' "$TMP/numstat.txt" >"$TMP/files.json"

  local bytes max truncated=false
  bytes="$(wc -c <"$TMP/diff.txt" | tr -d ' ')"
  max=$((MAX_DIFF_KB * 1024))
  if (( bytes > max )); then head -c "$max" "$TMP/diff.txt" >"$TMP/diff.cut"; mv "$TMP/diff.cut" "$TMP/diff.txt"; truncated=true; fi

  ROWS+=("$(jq -n -c --arg target "$target" --arg runtimeVersion "$rt" --arg source "$src" --arg sourceCommit "$src_commit" \
    --arg kind "$kind" --arg sinceCommit "$since" --arg sinceLabel "$label" \
    --slurpfile commits "$TMP/commits.json" --slurpfile files "$TMP/files.json" \
    --rawfile diff "$TMP/diff.txt" --argjson diffTruncated "$truncated" --argjson diffBytes "$bytes" \
    --arg draft "$([[ -n "$since" || ${#CHERRIES[@]} -gt 0 ]] && draft_message "$TMP/commits.json" || true)" \
    '{target: $target, runtimeVersion: $runtimeVersion, source: $source, sourceCommit: $sourceCommit,
      since: {kind: $kind, commit: (if $sinceCommit == "" then null else $sinceCommit end),
              label: (if $sinceLabel == "" then null else $sinceLabel end)},
      commits: $commits[0], files: $files[0], nativeRiskFiles: ($files[0] | map(select(.native)) | map(.path)),
      draftMessage: $draft, diff: $diff, diffTruncated: $diffTruncated, diffBytes: $diffBytes}')")
}

ERRORS=()
if [[ "$CURRENT" == 1 || "$FORCE" == 1 ]]; then
  SRC="origin/$BASE"
  if ! git rev-parse -q --verify "$SRC" >/dev/null; then
    ERRORS+=("$SRC not found")
  else
    config_at "$SRC"
    if [[ "$CURRENT" == 1 ]]; then
      add_target current "$CFG_RUNTIME" "$SRC"
    else
      for v in "${TARGETS[@]}"; do add_target "$v" "$v" "$SRC"; done
    fi
  fi
else
  for v in "${TARGETS[@]}"; do
    if resolve_release_ref "$v"; then
      config_at "$RR_REF"
      add_target "$v" "${CFG_RUNTIME:-$v}" "$RR_REF"
    else
      ERRORS+=("$RR_ERROR")
    fi
  done
fi

rows='[]'
[[ ${#ROWS[@]} -eq 0 ]] || rows="$(printf '%s\n' "${ROWS[@]}" | jq -sc .)"
errors='[]'
[[ ${#ERRORS[@]} -eq 0 ]] || errors="$(printf '%s\n' "${ERRORS[@]}" | jq -R . | jq -sc .)"
jq -n "${JQ_FLAGS[@]}" --argjson targets "$rows" --argjson errors "$errors" --arg channel "$CHANNEL" \
  --argjson forceRuntime "$([[ $FORCE == 1 ]] && echo true || echo false)" \
  '{schema: 1, generatedAt: (now | todate), channel: $channel, forceRuntime: $forceRuntime, errors: $errors,
    targets: $targets, draftMessage: ($targets[0].draftMessage // "")}'
