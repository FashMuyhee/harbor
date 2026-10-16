#!/usr/bin/env bash
# status.sh — read-only release status for this app, as one JSON document on stdout.
#
#   scripts/status.sh [--limit N] [--no-eas] [--pretty]
#
#   --limit N   how many builds, tags and updates per channel+runtime (default 5)
#   --no-eas    skip the EAS network calls (local + git only; fast)
#   --pretty    indent the JSON
#
# Harbor runs this for the project screen; CI can run it unchanged. It never
# writes to the repo, the remote or EAS. Progress/errors go to stderr; stdout is
# only the JSON. A failed EAS call doesn't fail the script — that section becomes
# {"error": "..."} so the rest of the status still renders.
#
# EAS CLI and settings: see lib/harbor-common.sh.
set -euo pipefail

LIMIT=5
WITH_EAS=1
JQ_FLAGS=(-c)

while [[ $# -gt 0 ]]; do
  case "$1" in
    --limit) LIMIT="${2:?--limit needs a number}"; shift 2 ;;
    --no-eas) WITH_EAS=0; shift ;;
    --pretty) JQ_FLAGS=(); shift ;;
    -h|--help) awk 'NR > 1 { if (!/^#/) exit; sub(/^# ?/, ""); print }' "$0"; exit 0 ;;
    *) echo "status.sh: unknown option $1" >&2; exit 2 ;;
  esac
done

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

command -v jq >/dev/null || { echo "status.sh: jq is required" >&2; exit 1; }

# shellcheck source=lib/harbor-common.sh
source "$ROOT/scripts/lib/harbor-common.sh"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# ── EAS (started first, in the background — these are the slow part) ─────────

# run_eas <name> <args...>: writes $TMP/<name>.json, or $TMP/<name>.err on failure.
run_eas() {
  local name="$1"; shift
  local status=0
  "${EAS[@]}" "$@" --json --non-interactive >"$TMP/$name.json" 2>"$TMP/$name.log" || status=$?
  [[ "$status" == 0 ]] && return 0
  { tail -n 5 "$TMP/$name.log"; echo "eas $1 exited with status $status"; } >"$TMP/$name.err"
}

if [[ "$WITH_EAS" == 1 ]]; then
  run_eas builds build:list --limit "$LIMIT" &
  run_eas updates update:list --all --limit 50 &
fi

# ── Local version (app.version.json is the single source of truth) ──────────
if [[ -f app.version.json ]]; then
  LOCAL="$(jq -c '{version, iosBuildNumber: (.iosBuildNumber|tostring), androidVersionCode: (.androidVersionCode|tonumber)}' app.version.json)"
else
  LOCAL='{"error":"app.version.json not found"}'
fi

# ── Git ──────────────────────────────────────────────────────────────────────
BRANCH="$(git rev-parse --abbrev-ref HEAD)"
HEAD_SHA="$(git rev-parse HEAD)"
DIRTY=false
[[ -n "$(git status --porcelain --untracked-files=no)" ]] && DIRTY=true

# Latest vX.Y.Z tags by semver. `%(*objectname)` is the commit an annotated tag
# points at (empty for a lightweight tag), so the first 40 chars are the commit.
TAGS="$(git for-each-ref 'refs/tags/v*' --sort=-v:refname --count="$LIMIT" \
  --format='%(refname:short)%09%(*objectname)%(objectname)%09%(creatordate:iso-strict)' |
  jq -R -s -c 'split("\n") | map(select(length > 0) | split("\t") |
    {tag: .[0], version: (.[0] | ltrimstr("v")), commit: .[1][0:40], date: .[2]})')"

# release/* branches, local and on origin, merged into one row per version.
RELEASES="$(git for-each-ref refs/heads/release refs/remotes/origin/release \
  --format='%(refname)%09%(objectname)%09%(committerdate:iso-strict)' |
  jq -R -s -c 'split("\n") | map(select(length > 0) | split("\t") |
      {ref: .[0], commit: .[1], date: .[2],
       version: (.[0] | sub("^refs/(heads|remotes/origin)/release/"; "")),
       remote: (.[0] | startswith("refs/remotes/"))})
    | group_by(.version)
    | map({branch: ("release/" + .[0].version), version: .[0].version,
           local: (map(select(.remote | not)) | .[0].commit // null),
           remote: (map(select(.remote)) | .[0].commit // null),
           date: (map(.date) | max)})
    | sort_by(.version | split(".") | map(tonumber? // 0)) | reverse')"

GIT="$(jq -n -c --arg branch "$BRANCH" --arg head "$HEAD_SHA" --argjson dirty "$DIRTY" \
  --argjson tags "$TAGS" --argjson releases "$RELEASES" \
  '{branch: $branch, head: $head, dirty: $dirty, tags: $tags, releaseBranches: $releases}')"

# ── Collect EAS ──────────────────────────────────────────────────────────────
eas_error() { jq -n -c --rawfile e "$TMP/$1.err" '{error: ($e | rtrimstr("\n"))}'; }

BUILDS='null'
UPDATES='null'
if [[ "$WITH_EAS" == 1 ]]; then
  wait

  if [[ -f "$TMP/builds.err" ]]; then
    BUILDS="$(eas_error builds)"
  else
    BUILDS="$(jq -c 'map({
        id, platform: (.platform | ascii_downcase), status, profile: .buildProfile,
        channel: (.updateChannel.name? // .updateChannel), appVersion, buildNumber: .appBuildVersion,
        runtimeVersion: (.runtime.version // null),
        commit: .gitCommitHash, createdAt, completedAt,
        artifact: (.artifacts.buildUrl // .artifacts.applicationArchiveUrl // null)})' "$TMP/builds.json")"
  fi

  if [[ -f "$TMP/updates.err" ]]; then
    UPDATES="$(eas_error updates)"
  else
    # update:list --all gives groups newest-first but no timestamps; the age is
    # only in the message text: '"<msg>" (6 days ago by someone)'. Messages from
    # ota.sh start with '<label> — ', which is where `label` comes from.
    UPDATES="$(jq -c --argjson limit "$LIMIT" '
      (.currentPage? // .) | map(
        (.message | capture("^\"(?<text>.*)\" \\((?<age>.+?)(?: by (?<actor>.+))?\\)$") // {text: ., age: null, actor: null}) as $m
        | {group, branch, runtimeVersion,
           platforms: (.platforms | split(", ")),
           rollBackToEmbedded: .isRollBackToEmbedded,
           message: $m.text, age: $m.age, actor: $m.actor, createdAt: null,
           label: ($m.text | capture("^(?<l>\\S+\\+ota\\.[0-9]+) — ").l // null)})
      | group_by(.branch) | map({
          channel: .[0].branch,
          runtimes: (group_by(.runtimeVersion) | map({runtimeVersion: .[0].runtimeVersion, updates: .[0:$limit]})
                     | sort_by(.runtimeVersion | split(".") | map(tonumber? // 0)) | reverse)})' \
      "$TMP/updates.json")"

    # Exact createdAt for the newest update on each channel (what the project
    # card shows as "last OTA"), looked up in parallel. Best-effort.
    i=0
    for group in $(jq -r '(.currentPage? // .) | unique_by(.branch) | .[].group' "$TMP/updates.json"); do
      ( "${EAS[@]}" update:view "$group" --json >"$TMP/view.$i.json" 2>/dev/null || rm -f "$TMP/view.$i.json" ) &
      i=$((i + 1))
    done
    wait
    if ls "$TMP"/view.*.json >/dev/null 2>&1; then
      DATES="$(jq -s -c 'map(.[0] | {key: .group, value: .createdAt}) | from_entries' "$TMP"/view.*.json)"
      UPDATES="$(jq -c --argjson d "$DATES" 'map(.runtimes |= map(.updates |= map(.createdAt = ($d[.group] // null))))' <<<"$UPDATES")"
    fi
  fi
fi

jq -n ${JQ_FLAGS[@]+"${JQ_FLAGS[@]}"} \
  --arg generatedAt "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
  --arg root "$ROOT" \
  --argjson local "$LOCAL" --argjson git "$GIT" \
  --argjson builds "$BUILDS" --argjson updates "$UPDATES" \
  '{schema: 1, generatedAt: $generatedAt, root: $root, local: $local, git: $git,
    eas: (if $builds == null then null else {builds: $builds, updates: $updates} end)}'
