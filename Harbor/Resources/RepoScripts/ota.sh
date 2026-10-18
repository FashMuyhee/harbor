#!/usr/bin/env bash
# ota.sh — publish an EAS Update to installed store versions.
#
#   scripts/ota.sh (--targets X.Y.Z[,X.Y.Z…] | --current)
#                  --channel NAME --message "…"
#                  [--platform ios|android|all] [--critical] [--rollout 1-100]
#                  [--cherry-pick SHA[,SHA…]] [--force-runtime] [--branch NAME]
#                  [--dry-run] [--yes]
#
#   --current       publish origin/<branch> to its own runtime: the usual way,
#                   while that branch has no native changes since that
#                   version's store build (the fingerprint check decides)
#   --targets       hotfix released versions instead: each is published from
#                   release/<v> if it exists, else from its tag v<v>, in
#                   .worktrees/release-<v> (never from the base branch). Use with
#                   --cherry-pick when the base branch has moved on natively
#   --channel       EAS channel/branch, one of $HARBOR_OTA_CHANNELS (default
#                   "production preview"); also the EAS environment for env vars
#                   ($OTA_EAS_ENVIRONMENT overrides)
#   --critical      sets extra.otaCritical, so the app applies it on this launch
#   --rollout       percentage of users (default 100)
#   --cherry-pick   commits to apply onto each target first. Creates release/<v>
#                   from the tag the first time; the branch is pushed
#   --force-runtime publish origin/<branch> JS to the --targets runtimes instead.
#                   Only safe for pure-JS changes those binaries can run. Needs the
#                   targets typed to confirm, even with --yes; without a terminal,
#                   pass them in $OTA_FORCE_RUNTIME_CONFIRM
#   --skip-fingerprint
#                   don't compare Expo's native fingerprint with the build's
#                   (tag v<runtime>). Without it, a native-incompatible update is
#                   blocked before publishing
#   --branch        base branch for --current/--force-runtime (default
#                   $HARBOR_BASE_BRANCH, main)
#   --dry-run       check everything and print every command; publish, push and
#                   branch nothing. The native fingerprint check still runs for
#                   real (in a detached .worktrees/ checkout), so a dry run that
#                   passes means the real run's check passes too
#   --yes           don't ask before publishing (needed when stdin isn't a terminal)
#
# Each update is labelled <runtime>+ota.<n> (n = updates already on that channel
# and runtime + 1) and its message is "<label> — <message>", which status.sh
# parses. Logs go to stderr; the last stdout line is always `RESULT_JSON:{...}`.
# Each update's `fingerprint` there is match, gitignore-only (the only change
# since the store build is .gitignore, which Expo hashes but can't affect the
# native build), mismatch (blocked), skipped or unchecked.
# EAS CLI and settings: see lib/harbor-common.sh.
set -euo pipefail

TARGETS_ARG=""
CURRENT=0
PLATFORM=all
CHANNEL=""
MESSAGE=""
CRITICAL=false
ROLLOUT=""
CHERRY_ARG=""
FORCE=0
SKIP_FP=0
BASE=""
DRY_RUN=0
YES=0

usage() { echo "ota.sh: $*" >&2; exit 2; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    --targets) TARGETS_ARG="${2:?--targets needs X.Y.Z[,X.Y.Z]}"; shift 2 ;;
    --current) CURRENT=1; shift ;;
    --platform) PLATFORM="${2:?--platform needs ios|android|all}"; shift 2 ;;
    --channel) CHANNEL="${2:?--channel needs a name}"; shift 2 ;;
    --message) MESSAGE="${2:?--message needs text}"; shift 2 ;;
    --critical) CRITICAL=true; shift ;;
    --rollout) ROLLOUT="${2:?--rollout needs 1-100}"; shift 2 ;;
    --cherry-pick) CHERRY_ARG="${2:?--cherry-pick needs SHA[,SHA]}"; shift 2 ;;
    --force-runtime) FORCE=1; shift ;;
    --skip-fingerprint) SKIP_FP=1; shift ;;
    --branch) BASE="${2:?--branch needs a name}"; shift 2 ;;
    --dry-run) DRY_RUN=1; shift ;;
    --yes|-y) YES=1; shift ;;
    -h|--help) awk 'NR > 1 { if (!/^#/) exit; sub(/^# ?/, ""); print }' "$0"; exit 0 ;;
    *) usage "unknown option $1" ;;
  esac
done

case "$PLATFORM" in ios|android|all) ;; *) usage "--platform must be ios|android|all" ;; esac
[[ -n "$CHANNEL" ]] || usage "--channel is required"
[[ -n "${MESSAGE//[[:space:]]/}" ]] || usage "--message is required"
[[ "$CURRENT" == 1 && -n "$TARGETS_ARG" ]] && usage "use --targets or --current, not both"
[[ "$CURRENT" == 0 && -z "$TARGETS_ARG" ]] && usage "--targets or --current is required"
[[ "$FORCE" == 1 && "$CURRENT" == 1 ]] && usage "--force-runtime needs --targets (the runtimes to publish to)"
[[ -n "$CHERRY_ARG" && ( "$CURRENT" == 1 || "$FORCE" == 1 ) ]] && usage "--cherry-pick only applies to release branches (--targets without --force-runtime)"
if [[ -n "$ROLLOUT" ]]; then
  [[ "$ROLLOUT" =~ ^[0-9]+$ ]] && (( ROLLOUT >= 1 && ROLLOUT <= 100 )) || usage "--rollout must be 1-100"
  [[ "$ROLLOUT" == 100 ]] && ROLLOUT=""
fi

TARGETS=()
if [[ -n "$TARGETS_ARG" ]]; then
  IFS=',' read -r -a TARGETS <<<"${TARGETS_ARG// /}"
  for v in "${TARGETS[@]}"; do [[ "$v" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || usage "target '$v' isn't X.Y.Z"; done
fi
CHERRIES=()
[[ -z "$CHERRY_ARG" ]] || IFS=',' read -r -a CHERRIES <<<"${CHERRY_ARG// /}"

# EAS environment for server-side env vars (EXPO_PUBLIC_*); required on SDK 55+.
ENVIRONMENT="${OTA_EAS_ENVIRONMENT:-$CHANNEL}"

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

# shellcheck source=lib/harbor-common.sh
source "$ROOT/scripts/lib/harbor-common.sh"
BASE="${BASE:-$HARBOR_BASE_BRANCH}"
case " $HARBOR_OTA_CHANNELS " in *" $CHANNEL "*) ;; *) usage "--channel must be one of: $HARBOR_OTA_CHANNELS (HARBOR_OTA_CHANNELS)" ;; esac

log() { printf '%s\n' "$*" >&2; }
section() { log ""; log "── $* ──"; }
problem() { PROBLEMS+=("$1"); log "✗ $1"; }
ok() { log "✓ $1"; }
quote() { local q; q="$(printf '%q ' "$@")"; printf '%s' "${q% }"; }

# run <cmd...> / run_in <dir> <cmd...>: echo the command; execute it unless --dry-run.
run() { log "+ $(quote "$@")"; [[ "$DRY_RUN" == 1 ]] || "$@"; }
run_in() {
  local dir="$1"; shift
  log "+ (cd ${dir#"$ROOT"/} && $(quote "$@"))"
  [[ "$DRY_RUN" == 1 ]] || (cd "$dir" && "$@")
}

# ── Result (printed on every exit) ────────────────────────────────────────────
STAGE=preflight
START=$SECONDS
PROBLEMS=()
TMP="$(mktemp -d)"
# One row per update to publish (parallel arrays: bash 3.2 has no hashes).
R_TARGET=() R_RUNTIME=() R_LABEL=() R_REF=() R_COMMIT=() R_PUSHED=() R_STATUS=() R_GROUPS=() R_WT=() R_FP=() R_FROMTAG=()

emit_result() {
  local code=$?
  local ok=true error=null rows='[]' problems='[]' i
  if [[ "$code" != 0 ]]; then
    ok=false
    error="$(jq -Rn --arg s "failed during $STAGE (exit $code)" '$s')"
  fi
  if [[ ${#R_TARGET[@]} -gt 0 ]]; then
    rows="$(for i in ${R_TARGET[@]+"${!R_TARGET[@]}"}; do
      jq -cn --arg target "${R_TARGET[$i]}" --arg runtimeVersion "${R_RUNTIME[$i]}" \
        --arg label "${R_LABEL[$i]}" --arg source "${R_REF[$i]}" --arg commit "${R_COMMIT[$i]}" \
        --argjson pushed "${R_PUSHED[$i]}" --arg status "${R_STATUS[$i]}" --argjson groups "${R_GROUPS[$i]}" \
        --arg fingerprint "${R_FP[$i]}" \
        '{target: $target, runtimeVersion: $runtimeVersion, label: (if $label == "" then null else $label end),
          source: $source, commit: (if $commit == "" then null else $commit end),
          pushed: $pushed, status: $status, groups: $groups, fingerprint: $fingerprint}'
    done | jq -sc .)"
  fi
  if [[ ${#PROBLEMS[@]} -gt 0 ]]; then problems="$(printf '%s\n' "${PROBLEMS[@]}" | jq -R . | jq -sc .)"; fi
  printf 'RESULT_JSON:%s\n' "$(jq -cn \
    --argjson ok "$ok" --argjson error "$error" \
    --argjson dryRun "$([[ $DRY_RUN == 1 ]] && echo true || echo false)" \
    --arg channel "$CHANNEL" --arg environment "$ENVIRONMENT" --arg platform "$PLATFORM" \
    --arg message "$MESSAGE" --argjson critical "$CRITICAL" --argjson rollout "${ROLLOUT:-100}" \
    --argjson forceRuntime "$([[ $FORCE == 1 ]] && echo true || echo false)" \
    --argjson updates "$rows" --argjson problems "$problems" --argjson durationSec "$((SECONDS - START))" \
    '{$ok, $error, $dryRun, $channel, $environment, $platform, $message, $critical, $rollout, $forceRuntime,
      $updates, preflightProblems: $problems, $durationSec}')"
  rm -rf "$TMP"
}
command -v jq >/dev/null || { echo "ota.sh: jq is required" >&2; exit 1; }
trap emit_result EXIT
# A signal would otherwise reach the EXIT trap with $? == 0 and report ok:true.
trap 'exit 143' TERM
trap 'exit 130' INT

# next_label <runtime>: <runtime>+ota.<n>. n follows both the number of update
# groups on this channel+runtime and the highest existing label, so a rolled-back
# group can't make a label repeat. Pages through update:list (50 per page).
next_label() {
  local rt="$1" offset=0 count=0 maxn=0 page len m
  while :; do
    if ! page="$("${EAS[@]}" update:list --branch "$CHANNEL" --runtime-version "$rt" --limit 50 --offset "$offset" \
        --json --non-interactive 2>"$TMP/ul.err")"; then
      # A channel with no updates yet can error instead of returning [].
      if grep -qi "no update" "$TMP/ul.err"; then break; fi
      tail -n 3 "$TMP/ul.err" >&2
      return 1
    fi
    len="$(jq '(.currentPage? // .) | length' <<<"$page")"
    m="$(jq --arg rt "$rt" '[(.currentPage? // .)[] | .message // ""
          | capture("^\"?(?<v>[0-9]+\\.[0-9]+\\.[0-9]+)\\+ota\\.(?<n>[0-9]+) — ") | select(.v == $rt) | .n | tonumber] | max // 0' <<<"$page")"
    count=$((count + len))
    (( m > maxn )) && maxn=$m
    (( len < 50 )) && break
    offset=$((offset + 50))
  done
  (( count > maxn )) && maxn=$count
  echo "$rt+ota.$((maxn + 1))"
}

# ── 1. Preflight ─────────────────────────────────────────────────────────────
section "Preflight"

if WHO="$("${EAS[@]}" whoami 2>/dev/null | sed -n 1p)" && [[ -n "$WHO" ]]; then
  ok "eas-cli logged in as $WHO"
else
  problem "eas-cli not logged in (eas login)"
fi

if git fetch --quiet --prune --tags origin 2>/dev/null; then
  ok "fetched origin"
else
  problem "couldn't fetch origin"
fi

for sha in ${CHERRIES[@]+"${CHERRIES[@]}"}; do
  if git cat-file -e "$sha^{commit}" 2>/dev/null; then
    ok "cherry-pick $(git log -1 --format='%h %s' "$sha")"
  else
    problem "cherry-pick commit $sha not found"
  fi
done

# Work out what to publish where. Release targets come from release/<v>;
# --current and --force-runtime come from origin/<base>.
add_row() {  # target runtime ref worktree [from-tag]
  R_TARGET+=("$1"); R_RUNTIME+=("$2"); R_REF+=("$3"); R_WT+=("$4"); R_FROMTAG+=("${5:-0}")
  R_LABEL+=(""); R_COMMIT+=("$(git rev-parse -q --verify "$3^{commit}" 2>/dev/null || true)")
  R_PUSHED+=(false); R_STATUS+=(planned); R_GROUPS+=('[]'); R_FP+=(unchecked)
}

if [[ "$CURRENT" == 1 || "$FORCE" == 1 ]]; then
  SRC="origin/$BASE"
  if ! git rev-parse -q --verify "$SRC" >/dev/null; then
    problem "$SRC not found"
  else
    config_at "$SRC"
    SRC_VERSION="$CFG_VERSION"
    ok "$SRC is at $(git rev-parse --short "$SRC") (version ${CFG_VERSION:-?}, runtime ${CFG_RUNTIME:-?})"
    if [[ "$CURRENT" == 1 ]]; then
      add_row "current" "$CFG_RUNTIME" "$SRC" "$ROOT/.worktrees/current"
    else
      for v in "${TARGETS[@]}"; do
        [[ "$v" == "$SRC_VERSION" ]] && log "! $v is $SRC's own version; --current does the same without forcing"
        add_row "$v" "$v" "$SRC" "$ROOT/.worktrees/current"
      done
    fi
  fi
else
  for v in "${TARGETS[@]}"; do
    if ! resolve_release_ref "$v"; then problem "$RR_ERROR"; continue; fi
    REF="$RR_REF" HAS_REMOTE="$RR_HAS_REMOTE" FROM_TAG="$RR_FROM_TAG"
    config_at "$REF"
    if [[ "$CFG_VERSION" != "$v" ]]; then
      problem "$REF is version ${CFG_VERSION:-unknown}, expected $v"
      continue
    fi
    if [[ "$FROM_TAG" == 1 ]]; then
      NOTE=", no release branch"
      [[ ${#CHERRIES[@]} -gt 0 ]] && NOTE=", no release branch yet: release/$v will be created from it and pushed"
      ok "$REF at $(git rev-parse --short "$REF^{commit}") (version $v, runtime $CFG_RUNTIME$NOTE)"
    else
      ok "$REF at $(git rev-parse --short "$REF") (version $v, runtime $CFG_RUNTIME)$([[ $HAS_REMOTE == 0 ]] && echo ', local only: will be pushed')"
    fi
    add_row "$v" "$CFG_RUNTIME" "$REF" "$ROOT/.worktrees/release-$v" "$FROM_TAG"
  done
fi

for i in ${R_TARGET[@]+"${!R_TARGET[@]}"}; do
  if [[ -z "${R_RUNTIME[$i]}" ]]; then problem "couldn't read the version at ${R_REF[$i]}"; continue; fi
  if LABEL="$(next_label "${R_RUNTIME[$i]}")"; then
    R_LABEL[$i]="$LABEL"
    ok "label $LABEL (channel $CHANNEL, runtime ${R_RUNTIME[$i]})"
  else
    problem "couldn't list updates for runtime ${R_RUNTIME[$i]} on $CHANNEL"
  fi
done

# Native compatibility is checked against the build's fingerprint on tag v<runtime>.
if [[ "$SKIP_FP" == 1 ]]; then
  log "! --skip-fingerprint: native compatibility won't be checked"
  for i in ${R_TARGET[@]+"${!R_TARGET[@]}"}; do R_FP[$i]=skipped; done
else
  for i in ${R_TARGET[@]+"${!R_TARGET[@]}"}; do
    rt="${R_RUNTIME[$i]}"
    [[ -n "$rt" ]] || continue
    if ! git rev-parse -q --verify "refs/tags/v$rt" >/dev/null; then
      if [[ "${R_TARGET[$i]}" == current ]]; then
        problem "$rt hasn't been released (no tag v$rt), so no installed app runs it yet. Release it first, or hotfix a released version with --targets"
      else
        problem "no tag v$rt to check native compatibility against: tag the commit the $rt store build came from, or pass --skip-fingerprint"
      fi
    elif FP="$(tag_fingerprint "$rt")" && [[ -n "$FP" ]]; then
      ok "v$rt records native fingerprint ${FP:0:12}"
    else
      log "! v$rt has no recorded fingerprint; it'll be computed from the tag (slower, then cached)"
    fi
  done
fi

if [[ "$FORCE" == 1 ]]; then
  log ""
  log "!!! FORCE RUNTIME: publishing $(git rev-parse --short "origin/$BASE" 2>/dev/null) ($BASE) JS to runtime(s) ${TARGETS_ARG}."
  log "!!! Only safe for pure-JS changes those binaries can run. A native mismatch crashes"
  log "!!! every user on that version until the next update or store release."
  if [[ -n "${OTA_FORCE_RUNTIME_CONFIRM:-}" ]]; then
    if [[ "$OTA_FORCE_RUNTIME_CONFIRM" == "$TARGETS_ARG" ]]; then ok "force-runtime confirmed"
    else problem "OTA_FORCE_RUNTIME_CONFIRM ($OTA_FORCE_RUNTIME_CONFIRM) doesn't match --targets ($TARGETS_ARG)"; fi
  elif [[ ! -t 0 ]]; then
    problem "--force-runtime needs the targets typed: run in a terminal or set OTA_FORCE_RUNTIME_CONFIRM=$TARGETS_ARG"
  fi
fi

if [[ "$YES" != 1 && "$DRY_RUN" != 1 && ! -t 0 ]]; then
  problem "stdin isn't a terminal, so publishing needs --yes"
fi

if [[ ${#PROBLEMS[@]} -gt 0 ]]; then
  if [[ "$DRY_RUN" != 1 ]]; then log ""; log "Preflight failed (${#PROBLEMS[@]} problem(s)); nothing was changed."; exit 1; fi
  log ""; log "Dry run: preflight has ${#PROBLEMS[@]} problem(s); a real run would stop here. Showing the plan anyway."
fi

# ── 2. Confirm ───────────────────────────────────────────────────────────────
section "Plan"
for i in ${R_TARGET[@]+"${!R_TARGET[@]}"}; do
  log "  ${R_LABEL[$i]:-?}  ←  ${R_REF[$i]}  → channel $CHANNEL, $PLATFORM$([[ -n $ROLLOUT ]] && echo ", ${ROLLOUT}%")$([[ $CRITICAL == true ]] && echo ', CRITICAL')"
done
if [[ "$DRY_RUN" != 1 ]]; then
  if [[ "$FORCE" == 1 && -z "${OTA_FORCE_RUNTIME_CONFIRM:-}" ]]; then
    read -r -p "Type $TARGETS_ARG to force-publish to those runtimes: " TYPED >&2
    [[ "$TYPED" == "$TARGETS_ARG" ]] || { log "Not confirmed; nothing was changed."; STAGE=confirm; exit 1; }
  fi
  if [[ "$YES" != 1 ]]; then
    read -r -p "Publish ${#R_TARGET[@]} update(s) to $CHANNEL? [y/N] " REPLY >&2
    [[ "$REPLY" =~ ^[Yy] ]] || { log "Not publishing; nothing was changed."; exit 0; }
  fi
fi

# ── 3. Per target: worktree, cherry-picks, push, deps, publish ───────────────
# prepare_worktree <index>: a clean worktree at the row's ref.
prepare_worktree() {
  local i="$1" wt="${R_WT[$1]}" ref="${R_REF[$1]}" v="${R_TARGET[$1]}"
  if [[ -d "$wt" ]]; then
    if [[ "$DRY_RUN" != 1 && -n "$(git -C "$wt" status --porcelain --untracked-files=no)" ]]; then
      log "$wt has uncommitted changes; clean it up or remove it (git worktree remove)."
      return 1
    fi
  fi
  if [[ "${R_TARGET[$i]}" == current || "$FORCE" == 1 ]]; then
    if [[ -d "$wt" ]]; then run git -C "$wt" checkout --quiet --detach "$ref"
    else run git worktree add --quiet --detach "$wt" "$ref"; fi
    return 0
  fi
  # Only a tag, nothing to cherry-pick: publish the tag as is.
  if [[ "${R_FROMTAG[$i]}" == 1 && ${#CHERRIES[@]} -eq 0 ]]; then
    if [[ -d "$wt" ]]; then run git -C "$wt" checkout --quiet --detach "$ref"
    else run git worktree add --quiet --detach "$wt" "$ref"; fi
    return 0
  fi
  # First hotfix for this version: create release/<v> from its tag.
  if [[ "${R_FROMTAG[$i]}" == 1 ]]; then
    log "Creating release/$v from $ref for the cherry-pick(s)."
    if [[ -d "$wt" ]]; then run git -C "$wt" checkout --quiet -b "release/$v" "$ref"
    else run git worktree add --quiet -b "release/$v" "$wt" "$ref"; fi
    return 0
  fi
  # Release branch: check out release/<v> itself so cherry-picks can be pushed.
  if [[ -d "$wt" ]]; then
    run git -C "$wt" checkout --quiet "release/$v"
  elif git rev-parse -q --verify "refs/heads/release/$v" >/dev/null; then
    run git worktree add --quiet "$wt" "release/$v"
  else
    run git worktree add --quiet --track -b "release/$v" "$wt" "origin/release/$v"
  fi
  if git rev-parse -q --verify "refs/remotes/origin/release/$v" >/dev/null; then
    run git -C "$wt" merge --quiet --ff-only "origin/release/$v"
  fi
}

# install_deps <dir>: reinstall only when the lockfile changed since last time.
install_deps() {
  local wt="$1" lock cmd sum stamp="$1/node_modules/.harbor-lockfile-sha"
  if [[ -f "$ROOT/yarn.lock" ]]; then lock=yarn.lock; cmd=(yarn install --frozen-lockfile)
  elif [[ -f "$ROOT/pnpm-lock.yaml" ]]; then lock=pnpm-lock.yaml; cmd=(pnpm install --frozen-lockfile)
  else lock=package-lock.json; cmd=(npm ci --no-audit --no-fund); fi
  if [[ "$DRY_RUN" != 1 ]]; then
    sum="$(shasum "$wt/$lock" | cut -c1-40)"
    if [[ -f "$stamp" && "$(cat "$stamp")" == "$sum" ]]; then log "dependencies up to date ($lock unchanged)"; return 0; fi
  fi
  run_in "$wt" "${cmd[@]}" >&2
  [[ "$DRY_RUN" == 1 ]] || { mkdir -p "$wt/node_modules" && echo "$sum" >"$stamp"; }
}

# check_fingerprint <index>: the worktree's native fingerprint must equal the
# store build's (tag v<runtime>). The hash recorded on the tag is the fast path;
# otherwise, or if it differs, the baseline is recomputed at the tag commit
# (cached per commit) so a drifted node_modules at release time can't block.
check_fingerprint() {
  local i="$1" rt="${R_RUNTIME[$1]}" wt="${R_WT[$1]}" current recorded base_commit cache bwt f
  fingerprint_of "$wt" "$TMP/fp-current.json" || { log "Couldn't compute the native fingerprint in $wt."; return 1; }
  current="$(jq -r .hash "$TMP/fp-current.json")"
  recorded="$(tag_fingerprint "$rt")"
  if [[ -n "$recorded" && "$recorded" == "$current" ]]; then
    ok "native fingerprint matches v$rt (${current:0:12})"
    R_FP[$i]=match
    return 0
  fi
  base_commit="$(git rev-parse "v$rt^{commit}")"
  cache="$ROOT/.worktrees/fingerprint-cache/$base_commit.json"
  if [[ ! -f "$cache" ]]; then
    log "Computing the v$rt build's fingerprint at ${base_commit:0:7}…"
    bwt="$ROOT/.worktrees/fingerprint-$rt"
    if [[ -d "$bwt" ]]; then run git -C "$bwt" checkout --quiet --detach "$base_commit"
    else run git worktree add --quiet --detach "$bwt" "$base_commit"; fi
    [[ "$DRY_RUN" == 1 ]] || copy_local_files "$ROOT" "$bwt"
    install_deps "$bwt"
    mkdir -p "$(dirname "$cache")"
    fingerprint_of "$bwt" "$cache" || { rm -f "$cache"; log "Couldn't compute the fingerprint at v$rt."; return 1; }
  fi
  if [[ "$(jq -r .hash "$cache")" == "$current" ]]; then
    ok "native fingerprint matches v$rt (${current:0:12}, computed from the tag)"
    R_FP[$i]=match
    return 0
  fi
  (cd "$wt" && npx --no-install @expo/fingerprint fingerprint:diff "$cache" "$TMP/fp-current.json" 2>/dev/null) >"$TMP/fp-diff.json" || true
  # Expo hashes .gitignore only to tell generated ios/ android/ (CNG) from
  # committed ones. Un-ignoring them in a clean checkout would add their own
  # sources to the diff, so a diff of nothing but .gitignore files can't change
  # the native build. Anything else, or a diff we can't read, still blocks.
  if jq -e '[.[]? | [.source, .addedSource, .removedSource, .beforeSource, .afterSource] | map(select(. != null))] as $d
      | ($d | length) > 0 and ($d | all(length > 0 and all(.type == "file" and ((.filePath // "") | test("(^|/)\\.gitignore$")))))' \
      "$TMP/fp-diff.json" >/dev/null 2>&1; then
    ok "native fingerprint differs from v$rt only in .gitignore, which doesn't change the native build"
    R_FP[$i]=gitignore-only
    return 0
  fi
  R_FP[$i]=mismatch
  log "✗ Native fingerprint differs from the v$rt store build: this needs a new store release, not an OTA."
  log "  What changed (Expo fingerprint diff):"
  jq -r '.[]? | "  • \(.op // "changed") \((.source // .addedSource // .removedSource // .afterSource // .beforeSource // {}) as $s | ($s.type // "?") + " " + ($s.filePath // $s.id // $s.name // ""))"' \
    "$TMP/fp-diff.json" 2>/dev/null | sed -n 1,25p >&2 || true
  return 1
}

# real <cmd...>: run a function for real during --dry-run. Only for local,
# read-only work (detached worktrees, dependency installs, fingerprints).
real() {
  local saved="$DRY_RUN" status=0
  DRY_RUN=0
  "$@" || status=$?
  DRY_RUN="$saved"
  return "$status"
}

# prepare_check_worktree <index>: for --dry-run, a detached checkout of exactly
# what a real run would publish (the ref plus any cherry-picks), so the native
# fingerprint check runs for real. Creates no branches and pushes nothing.
# --current reuses the real run's .worktrees/current (also detached).
prepare_check_worktree() {
  local i="$1" ref="${R_REF[$1]}" wt sha
  if [[ "${R_TARGET[$i]}" == current || "$FORCE" == 1 ]]; then
    wt="$ROOT/.worktrees/current"
    if [[ -d "$wt" && -n "$(git -C "$wt" status --porcelain --untracked-files=no)" ]]; then
      log "$wt has uncommitted changes; clean it up or remove it (git worktree remove)."
      return 1
    fi
  else
    wt="$ROOT/.worktrees/check-${R_TARGET[$i]}"
    # Harbor's own scratch checkout: drop a previous run's cherry-picks.
    if [[ -d "$wt" ]]; then git -C "$wt" cherry-pick --abort >/dev/null 2>&1 || true; git -C "$wt" reset --quiet --hard; fi
  fi
  mkdir -p "$ROOT/.worktrees"
  log "(dry run: checking the native fingerprint in ${wt#"$ROOT"/})"
  if [[ -d "$wt" ]]; then git -C "$wt" checkout --quiet --detach "$ref" || return 1
  else git worktree add --quiet --detach "$wt" "$ref" || return 1; fi
  for sha in ${CHERRIES[@]+"${CHERRIES[@]}"}; do
    if ! git -C "$wt" cherry-pick -x "$sha" >/dev/null 2>&1; then
      git -C "$wt" cherry-pick --abort >/dev/null 2>&1 || true
      log "✗ Cherry-pick of $sha onto ${R_REF[$i]} conflicts; a real run would stop here."
      return 1
    fi
  done
  R_WT[$i]="$wt"
  install_deps "$wt" &&
    for f in $HARBOR_LOCAL_FILES; do
      if [[ -f "$ROOT/$f" && ! -e "$wt/$f" ]]; then cp -p "$ROOT/$f" "$wt/$f"; fi
    done
}

# blocked_hint <index>: what to do when --current can't go out as an OTA.
blocked_hint() {
  [[ "${R_TARGET[$1]}" == current ]] || return 0
  log ""
  log "$BASE has native changes the ${R_RUNTIME[$1]} store build doesn't have, so it can't go out as an OTA."
  log "To fix users on ${R_RUNTIME[$1]} now: hotfix it with only the commits you need, e.g."
  log "  scripts/ota.sh --targets ${R_RUNTIME[$1]} --cherry-pick <sha> --channel $CHANNEL --message \"…\""
  log "The rest ships in the next store release."
}

DRY_BLOCKED=0

for i in ${R_TARGET[@]+"${!R_TARGET[@]}"}; do
  v="${R_TARGET[$i]}" wt="${R_WT[$i]}" label="${R_LABEL[$i]}"
  section "$label from ${R_REF[$i]}"

  STAGE="worktree:$v"
  run mkdir -p "$ROOT/.worktrees"
  prepare_worktree "$i"

  if [[ ${#CHERRIES[@]} -gt 0 ]]; then
    STAGE="cherry-pick:$v"
    for sha in "${CHERRIES[@]}"; do
      if ! run git -C "$wt" cherry-pick -x "$sha"; then
        git -C "$wt" cherry-pick --abort 2>/dev/null || true
        log "Cherry-pick of $sha onto release/$v failed (conflict?). Nothing was published for $v."
        if [[ "${R_FROMTAG[$i]}" == 1 && "$DRY_RUN" != 1 ]]; then
          git -C "$wt" checkout --quiet --detach "${R_REF[$i]}" 2>/dev/null || true
          git branch -D "release/$v" >/dev/null 2>&1 || true
        fi
        R_STATUS[$i]=failed
        exit 1
      fi
    done
  fi

  if [[ "$v" != current && "$FORCE" != 1 && ! ( "${R_FROMTAG[$i]}" == 1 && ${#CHERRIES[@]} -eq 0 ) ]]; then
    UNPUSHED=1
    if [[ "$DRY_RUN" != 1 ]] && git rev-parse -q --verify "refs/remotes/origin/release/$v" >/dev/null &&
       [[ "$(git -C "$wt" rev-parse HEAD)" == "$(git rev-parse "origin/release/$v")" ]]; then
      UNPUSHED=0
    fi
    [[ "$DRY_RUN" == 1 && ${#CHERRIES[@]} -eq 0 ]] && git rev-parse -q --verify "refs/remotes/origin/release/$v" >/dev/null && UNPUSHED=0
    if [[ "$UNPUSHED" == 1 ]]; then
      STAGE="push:$v"
      run git -C "$wt" push --quiet origin "release/$v:refs/heads/release/$v"
      [[ "$DRY_RUN" == 1 ]] || R_PUSHED[$i]=true
    fi
  fi
  [[ "$DRY_RUN" == 1 ]] || R_COMMIT[$i]="$(git -C "$wt" rev-parse HEAD)"

  STAGE="deps:$v"
  install_deps "$wt"
  # Gitignored native config that app.config.ts checks for: keep the update's
  # manifest identical to what the store build saw.
  for f in $HARBOR_LOCAL_FILES; do
    if [[ -f "$ROOT/$f" && ! -e "$wt/$f" ]]; then run cp -p "$ROOT/$f" "$wt/$f"; fi
  done

  STAGE="fingerprint:$v"
  if [[ "$SKIP_FP" == 1 ]]; then
    :
  elif [[ "$DRY_RUN" == 1 ]]; then
    # The check is local and read-only, so a dry run makes it for real: a
    # dry run that passes means the real run's check passes too.
    if ! git rev-parse -q --verify "refs/tags/v${R_RUNTIME[$i]}" >/dev/null; then
      log "(no tag v${R_RUNTIME[$i]}: the fingerprint can't be checked; see preflight)"
    elif ! real prepare_check_worktree "$i"; then
      R_STATUS[$i]=failed DRY_BLOCKED=1
      continue
    elif ! real check_fingerprint "$i"; then
      R_STATUS[$i]=blocked DRY_BLOCKED=1
      blocked_hint "$i"
      continue
    fi
  elif ! check_fingerprint "$i"; then
    R_STATUS[$i]=blocked
    blocked_hint "$i"
    exit 1
  fi

  STAGE="publish:$v"
  PUB_ENV=(env "OTA_LABEL=$label" "OTA_CRITICAL=$CRITICAL")
  [[ "$FORCE" == 1 ]] && PUB_ENV+=("RUNTIME_OVERRIDE=${R_RUNTIME[$i]}")
  PUB=("${PUB_ENV[@]}" "${EAS[@]}" update --branch "$CHANNEL" --platform "$PLATFORM"
       --message "$label — $MESSAGE" --environment "$ENVIRONMENT" --non-interactive --json)
  [[ -n "$ROLLOUT" ]] && PUB+=(--rollout-percentage "$ROLLOUT")
  if [[ "$DRY_RUN" == 1 ]]; then
    run_in "$wt" "${PUB[@]}"
    R_STATUS[$i]=dry-run
    continue
  fi
  log "+ (cd ${wt#"$ROOT"/} && $(quote "${PUB[@]}"))"
  if ! (cd "$wt" && "${PUB[@]}") >"$TMP/publish.json"; then
    R_STATUS[$i]=failed
    log "eas update failed for $label."
    exit 1
  fi
  R_GROUPS[$i]="$(jq -c '[(if type == "array" then . else [.] end)[] | .group // empty] | unique' "$TMP/publish.json" 2>/dev/null || echo '[]')"
  [[ -n "${R_GROUPS[$i]}" ]] || R_GROUPS[$i]="[]"
  GOT_RT="$(jq -r '[(if type == "array" then . else [.] end)[] | .runtimeVersion // empty] | unique | join(",")' "$TMP/publish.json" 2>/dev/null || true)"
  R_STATUS[$i]=published
  if [[ -n "$GOT_RT" && "$GOT_RT" != "${R_RUNTIME[$i]}" ]]; then
    log "!!! Published to runtime $GOT_RT, expected ${R_RUNTIME[$i]}. Check it (eas update:view) and roll back if wrong."
    STAGE="verify:$v"
    exit 1
  fi
  ok "published $label (group $(jq -r 'join(", ")' <<<"${R_GROUPS[$i]}"))"
done

STAGE=done
if [[ "$DRY_BLOCKED" == 1 ]]; then STAGE=fingerprint; exit 1; fi
if [[ "$DRY_RUN" == 1 && ${#PROBLEMS[@]} -gt 0 ]]; then STAGE=preflight; exit 1; fi
section "Done"
log "${#R_TARGET[@]} update(s) $([[ $DRY_RUN == 1 ]] && echo planned || echo published) on $CHANNEL in $((SECONDS - START))s."
