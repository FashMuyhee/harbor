#!/usr/bin/env bash
# release.sh — bump, tag, build locally and submit a native release.
#
#   scripts/release.sh [--bump patch|minor|major|none | --version X.Y.Z]
#                      [--platform ios|android|all] [--track production|internal]
#                      [--branch NAME] [--no-submit] [--no-push] [--dry-run] [--yes]
#
#   --bump      semver part to bump (default patch); --version sets it exactly.
#               `none` releases the version already in app.version.json, as is
#               (bumped earlier but never released), with its build numbers
#   --platform  default all
#   --track     Play track (default production). iOS always lands in TestFlight.
#               Picks the eas.json submit profile of the same name
#   --branch    base branch to release from (default $HARBOR_BASE_BRANCH, main)
#   --no-submit build only
#   --no-push   keep the release commit, tag and branch local (for testing)
#   --dry-run   run the preflight and print every command; change nothing
#   --yes       don't ask before submitting (needed when stdin isn't a terminal)
#
# Steps: preflight → bump app.version.json → commit `chore(release): vX.Y.Z`,
# tag vX.Y.Z (with the native fingerprint), push → `eas build --local` per
# platform (build profile $HARBOR_BUILD_PROFILE) → `eas submit --path` per
# platform. No release branch: ota.sh makes
# release/X.Y.Z from the tag only if a hotfix ever has to be cherry-picked.
# Stops on the first failure; a failed build leaves the commit and tag in place
# (no rollback) and says how to rebuild.
#
# Logs go to stderr. The last stdout line is always `RESULT_JSON:{...}`, also on
# failure, which Harbor parses. EAS CLI and settings: see lib/harbor-common.sh.
# Submit env: EXPO_ASC_API_KEY_PATH, EXPO_ASC_KEY_ID, EXPO_ASC_ISSUER_ID (iOS);
# GOOGLE_SERVICE_ACCOUNT_KEY_PATH (Android, else $HARBOR_PLAY_KEY_FILE).
set -euo pipefail

BUMP=patch
EXPLICIT_VERSION=""
PLATFORM=all
TRACK=production
BASE=""
SUBMIT=1
PUSH=1
DRY_RUN=0
YES=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --bump) BUMP="${2:?--bump needs patch|minor|major}"; shift 2 ;;
    --version) EXPLICIT_VERSION="${2:?--version needs X.Y.Z}"; shift 2 ;;
    --platform) PLATFORM="${2:?--platform needs ios|android|all}"; shift 2 ;;
    --track) TRACK="${2:?--track needs production|internal}"; shift 2 ;;
    --branch) BASE="${2:?--branch needs a name}"; shift 2 ;;
    --no-submit) SUBMIT=0; shift ;;
    --no-push) PUSH=0; shift ;;
    --dry-run) DRY_RUN=1; shift ;;
    --yes|-y) YES=1; shift ;;
    -h|--help) awk 'NR > 1 { if (!/^#/) exit; sub(/^# ?/, ""); print }' "$0"; exit 0 ;;
    *) echo "release.sh: unknown option $1" >&2; exit 2 ;;
  esac
done

case "$BUMP" in patch|minor|major|none) ;; *) echo "release.sh: --bump must be patch|minor|major|none" >&2; exit 2 ;; esac
case "$PLATFORM" in
  ios|android) PLATFORMS=("$PLATFORM") ;;
  all) PLATFORMS=(ios android) ;;
  *) echo "release.sh: --platform must be ios|android|all" >&2; exit 2 ;;
esac
case "$TRACK" in
  production) SUBMIT_PROFILE=production ;;
  internal) SUBMIT_PROFILE=internal ;;
  *) echo "release.sh: --track must be production|internal" >&2; exit 2 ;;
esac

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"
# shellcheck source=lib/harbor-common.sh
source "$ROOT/scripts/lib/harbor-common.sh"
BASE="${BASE:-$HARBOR_BASE_BRANCH}"
PROFILE="$HARBOR_BUILD_PROFILE"

log() { printf '%s\n' "$*" >&2; }
section() { log ""; log "── $* ──"; }

# run <cmd...>: echo the command; execute it unless --dry-run.
run() {
  local q
  q="$(printf '%q ' "$@")"
  log "+ ${q% }"
  [[ "$DRY_RUN" == 1 ]] || "$@"
}

# ── Result (printed on every exit) ────────────────────────────────────────────
STAGE=args
START=$SECONDS
PREV_VERSION="" VERSION="" IOS_BUILD="" ANDROID_CODE="" COMMIT="" PUSHED=false BUMPED=true
ART_IOS="" ART_ANDROID="" SUBMIT_IOS=skipped SUBMIT_ANDROID=skipped
PROBLEMS=()
FAILED_SUBMITS=0

json_str_or_null() { if [[ -n "$1" ]]; then jq -Rn --arg s "$1" '$s'; else echo null; fi; }

emit_result() {
  local code=$?
  local ok=true error=null
  if [[ "$code" != 0 ]]; then
    ok=false
    error="$(jq -Rn --arg s "failed during $STAGE (exit $code)" '$s')"
  fi
  local problems='[]'
  if [[ ${#PROBLEMS[@]} -gt 0 ]]; then
    problems="$(printf '%s\n' "${PROBLEMS[@]}" | jq -R . | jq -sc .)"
  fi
  local platforms
  platforms="$(printf '%s\n' "${PLATFORMS[@]}" | jq -R . | jq -sc .)"
  printf 'RESULT_JSON:%s\n' "$(jq -cn \
    --argjson ok "$ok" --argjson error "$error" --argjson dryRun "$([[ $DRY_RUN == 1 ]] && echo true || echo false)" \
    --argjson previousVersion "$(json_str_or_null "$PREV_VERSION")" \
    --argjson version "$(json_str_or_null "$VERSION")" \
    --argjson iosBuildNumber "$(json_str_or_null "$IOS_BUILD")" \
    --argjson androidVersionCode "${ANDROID_CODE:-null}" \
    --argjson platforms "$platforms" --arg track "$TRACK" --arg branch "$BASE" \
    --argjson commit "$(json_str_or_null "$COMMIT")" --argjson pushed "$PUSHED" --argjson bumped "$BUMPED" \
    --argjson ios "$(json_str_or_null "$ART_IOS")" --argjson android "$(json_str_or_null "$ART_ANDROID")" \
    --arg submitIos "$SUBMIT_IOS" --arg submitAndroid "$SUBMIT_ANDROID" \
    --argjson problems "$problems" --argjson durationSec "$((SECONDS - START))" \
    '{$ok, $error, $dryRun, $previousVersion, $version, $iosBuildNumber, $androidVersionCode,
      $platforms, $track, $branch, $commit, $pushed,
      tag: (if $version then "v" + $version else null end), bumped: $bumped,
      artifacts: {ios: $ios, android: $android},
      submit: {ios: $submitIos, android: $submitAndroid},
      preflightProblems: $problems, $durationSec}')"
}
command -v jq >/dev/null || { echo "release.sh: jq is required" >&2; exit 1; }
trap emit_result EXIT
# A signal would otherwise reach the EXIT trap with $? == 0 and report ok:true.
trap 'exit 143' TERM
trap 'exit 130' INT

has_platform() { local p; for p in "${PLATFORMS[@]}"; do [[ "$p" == "$1" ]] && return 0; done; return 1; }
problem() { PROBLEMS+=("$1"); log "✗ $1"; }
ok() { log "✓ $1"; }

# semver_gt A B: true when A > B (X.Y.Z only).
semver_gt() {
  local a1 a2 a3 b1 b2 b3
  IFS=. read -r a1 a2 a3 <<<"$1"; IFS=. read -r b1 b2 b3 <<<"$2"
  (( a1 != b1 )) && { (( a1 > b1 )); return; }
  (( a2 != b2 )) && { (( a2 > b2 )); return; }
  (( a3 > b3 ))
}

# ── 1. Preflight ─────────────────────────────────────────────────────────────
STAGE=preflight
section "Preflight"

[[ -f app.version.json ]] || { log "app.version.json not found"; exit 1; }
PREV_VERSION="$(jq -r .version app.version.json)"
PREV_IOS="$(jq -r '.iosBuildNumber|tostring' app.version.json)"
PREV_ANDROID="$(jq -r '.androidVersionCode|tonumber' app.version.json)"

if [[ -n "$EXPLICIT_VERSION" ]]; then
  VERSION="$EXPLICIT_VERSION"
elif [[ "$BUMP" == none ]]; then
  VERSION="$PREV_VERSION" BUMPED=false
else
  IFS=. read -r MA MI PA <<<"$PREV_VERSION"
  case "$BUMP" in
    major) VERSION="$((MA + 1)).0.0" ;;
    minor) VERSION="$MA.$((MI + 1)).0" ;;
    patch) VERSION="$MA.$MI.$((PA + 1))" ;;
  esac
fi
if [[ "$BUMPED" == true ]]; then
  IOS_BUILD="$((PREV_IOS + 1))"
  ANDROID_CODE="$((PREV_ANDROID + 1))"
else
  IOS_BUILD="$PREV_IOS"
  ANDROID_CODE="$PREV_ANDROID"
fi
TAG="v$VERSION"

if [[ ! "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  problem "version '$VERSION' isn't X.Y.Z"
elif [[ "$BUMPED" == false ]]; then
  ok "releasing $VERSION as is (iOS $IOS_BUILD, Android $ANDROID_CODE; no bump)"
elif ! semver_gt "$VERSION" "$PREV_VERSION"; then
  problem "version $VERSION isn't greater than the current $PREV_VERSION"
else
  ok "version $PREV_VERSION → $VERSION (iOS $PREV_IOS → $IOS_BUILD, Android $PREV_ANDROID → $ANDROID_CODE)"
fi

# Git: clean tree, right branch, not behind the remote, tag/branch unused.
CUR_BRANCH="$(git rev-parse --abbrev-ref HEAD)"
if [[ -n "$(git status --porcelain --untracked-files=no)" ]]; then
  problem "working tree has uncommitted changes"
else
  ok "working tree clean"
fi
UNTRACKED="$(git ls-files --others --exclude-standard | sed -n 1,5p)"
[[ -z "$UNTRACKED" ]] || log "! untracked files (EAS packs these unless .easignore excludes them): $(echo "$UNTRACKED" | tr '\n' ' ')"
if [[ "$CUR_BRANCH" != "$BASE" ]]; then
  problem "on branch $CUR_BRANCH, expected $BASE (use --branch to override)"
else
  ok "on $BASE"
fi
if git fetch --quiet --tags origin "$BASE" 2>/dev/null; then
  if ! git merge-base --is-ancestor "origin/$BASE" HEAD; then
    problem "HEAD is behind or diverged from origin/$BASE; pull first"
  else
    AHEAD="$(git rev-list --count "origin/$BASE..HEAD")"
    if [[ "$AHEAD" -gt 0 ]]; then log "! $AHEAD local commit(s) not on origin/$BASE yet; the push will include them"; fi
    ok "up to date with origin/$BASE"
  fi
else
  problem "couldn't fetch origin/$BASE"
fi
if git rev-parse -q --verify "refs/tags/$TAG" >/dev/null; then problem "tag $TAG already exists: $VERSION was already released"; fi
# Never release below the last release (tags are fetched above).
LAST_TAG="$(git tag -l 'v[0-9]*.[0-9]*.[0-9]*' --sort=-v:refname | sed -n 1p)"
if [[ -n "$LAST_TAG" && "$LAST_TAG" != "$TAG" ]] && [[ "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] && ! semver_gt "$VERSION" "${LAST_TAG#v}"; then
  problem "version $VERSION isn't above the last release ($LAST_TAG)"
fi

# Toolchain, per platform.
if has_platform ios; then
  if XC="$(xcodebuild -version 2>/dev/null | sed -n 1p)"; then ok "$XC"; else problem "Xcode (xcodebuild) not found"; fi
  if command -v pod >/dev/null; then ok "CocoaPods $(pod --version 2>/dev/null)"; else problem "CocoaPods (pod) not found"; fi
  if command -v fastlane >/dev/null; then ok "fastlane"; else problem "fastlane not found"; fi
fi
if has_platform android; then
  export ANDROID_HOME="${ANDROID_HOME:-$HOME/Library/Android/sdk}"
  if [[ -d "$ANDROID_HOME/platform-tools" ]]; then ok "Android SDK at $ANDROID_HOME"; else problem "Android SDK not found at $ANDROID_HOME"; fi
  if ! java -version 2>&1 | grep 'version "17' >/dev/null; then
    if J17="$(/usr/libexec/java_home -v 17 2>/dev/null)"; then export JAVA_HOME="$J17" PATH="$J17/bin:$PATH"; fi
  fi
  if java -version 2>&1 | grep 'version "17' >/dev/null; then ok "JDK 17"; else problem "JDK 17 not found"; fi
fi
# Gitignored files the app config refers to (e.g. Firebase) must be here: a
# local build only sees this checkout.
for f in $HARBOR_LOCAL_FILES; do
  if [[ ! -f "$f" ]] && grep -qF "$f" app.config.* app.json 2>/dev/null; then
    log "! $f is missing but the app config mentions it; the build may leave it out"
  fi
done

if WHO="$("${EAS[@]}" whoami 2>/dev/null | sed -n 1p)" && [[ -n "$WHO" ]]; then
  ok "eas-cli logged in as $WHO"
else
  problem "eas-cli not logged in (eas login)"
fi

# With --non-interactive, EAS can only sign in to Apple (using the App Store
# Connect key it keeps for the project) when it knows the team without asking.
# Signed out, it skips syncing the App ID's capabilities with the entitlements,
# so an entitlement added since the profile was made fails the archive.
if has_platform ios; then
  if [[ -z "${EXPO_APPLE_TEAM_ID:-}" ]]; then
    EXPO_BIN=(npx --yes expo); [[ -x node_modules/.bin/expo ]] && EXPO_BIN=(node_modules/.bin/expo)
    EXPO_APPLE_TEAM_ID="$("${EXPO_BIN[@]}" config --json --type public 2>/dev/null | jq -r '.ios.appleTeamId // empty' 2>/dev/null || true)"
  fi
  if [[ -n "${EXPO_APPLE_TEAM_ID:-}" ]]; then
    export EXPO_APPLE_TEAM_ID EXPO_APPLE_TEAM_TYPE="${EXPO_APPLE_TEAM_TYPE:-COMPANY_OR_ORGANIZATION}"
    ok "Apple team $EXPO_APPLE_TEAM_ID ($EXPO_APPLE_TEAM_TYPE), so EAS can sync capabilities"
  else
    log "! no Apple team ID (set ios.appleTeamId or EXPO_APPLE_TEAM_ID); EAS won't sync capabilities, so a new entitlement will fail the iOS archive"
  fi
fi

# The stores reject a build number that isn't above the last one. Local is the
# source of truth, but EAS remembers the last cloud build, so check against it.
for p in "${PLATFORMS[@]}"; do
  LAST="$("${EAS[@]}" build:list --platform "$p" --build-profile "$PROFILE" --limit 1 --json --non-interactive 2>/dev/null |
    jq -r '.[0].appBuildVersion // empty' 2>/dev/null || true)"
  NEW="$IOS_BUILD"; [[ "$p" == android ]] && NEW="$ANDROID_CODE"
  if [[ -z "$LAST" ]]; then
    log "! couldn't read the last EAS $p build number; skipping that check"
  elif (( NEW <= LAST )); then
    problem "$p build number $NEW isn't above the last EAS build ($LAST)"
  else
    ok "$p build number $NEW is above the last EAS build ($LAST)"
  fi
done

if [[ "$SUBMIT" == 1 ]]; then
  if has_platform ios; then
    if [[ -n "${EXPO_ASC_API_KEY_PATH:-}" && -f "${EXPO_ASC_API_KEY_PATH}" && -n "${EXPO_ASC_KEY_ID:-}" && -n "${EXPO_ASC_ISSUER_ID:-}" ]]; then
      ok "App Store Connect API key"
    else
      problem "iOS submit needs EXPO_ASC_API_KEY_PATH (an existing .p8), EXPO_ASC_KEY_ID and EXPO_ASC_ISSUER_ID"
    fi
  fi
  if has_platform android; then
    if [[ -z "${GOOGLE_SERVICE_ACCOUNT_KEY_PATH:-}" && -f "$HARBOR_PLAY_KEY_FILE" ]]; then
      export GOOGLE_SERVICE_ACCOUNT_KEY_PATH="$ROOT/$HARBOR_PLAY_KEY_FILE"
    fi
    if [[ -n "${GOOGLE_SERVICE_ACCOUNT_KEY_PATH:-}" && -f "$GOOGLE_SERVICE_ACCOUNT_KEY_PATH" ]]; then
      ok "Play service account key"
    else
      problem "Android submit needs GOOGLE_SERVICE_ACCOUNT_KEY_PATH pointing at a service-account JSON"
    fi
  fi
  if [[ "$YES" != 1 && ! -t 0 && "$DRY_RUN" != 1 ]]; then
    problem "stdin isn't a terminal, so submitting needs --yes (or use --no-submit)"
  fi
fi

if [[ ${#PROBLEMS[@]} -gt 0 ]]; then
  if [[ "$DRY_RUN" != 1 ]]; then log ""; log "Preflight failed (${#PROBLEMS[@]} problem(s)); nothing was changed."; exit 1; fi
  log ""; log "Dry run: preflight has ${#PROBLEMS[@]} problem(s); a real run would stop here. Showing the plan anyway."
fi

# ── 2. Bump ──────────────────────────────────────────────────────────────────
STAGE=bump
section "Bump app.version.json"
if [[ "$BUMPED" == false ]]; then
  log "(no bump: releasing app.version.json as committed)"
else
  log "+ jq '.version=\"$VERSION\" | .iosBuildNumber=\"$IOS_BUILD\" | .androidVersionCode=$ANDROID_CODE' app.version.json"
fi
if [[ "$DRY_RUN" != 1 && "$BUMPED" == true ]]; then
  TMPV="$(mktemp)"
  jq --arg v "$VERSION" --arg i "$IOS_BUILD" --argjson a "$ANDROID_CODE" \
    '.version = $v | .iosBuildNumber = $i | .androidVersionCode = $a' app.version.json >"$TMPV"
  mv "$TMPV" app.version.json
fi

# ── 3. Commit, tag, push ─────────────────────────────────────────────────────
STAGE=git
section "Commit and tag"
if [[ "$BUMPED" == true ]]; then
  run git add app.version.json
  run git commit --quiet -m "chore(release): $TAG" -m "iOS build $IOS_BUILD, Android versionCode $ANDROID_CODE."
fi
# Expo's native fingerprint of what's about to be built, so ota.sh can later
# refuse OTAs this binary can't run. Taken from a clean checkout of the commit,
# as EAS sees it (the version number doesn't affect it, so a dry run's matches).
FINGERPRINT=""
FP_FILE="$(mktemp)"
if fingerprint_at_commit HEAD "$FP_FILE"; then FINGERPRINT="$(jq -r '.hash // empty' "$FP_FILE")"; fi
rm -f "$FP_FILE"
if [[ -n "$FINGERPRINT" ]]; then
  log "native fingerprint ${FINGERPRINT:0:12} (recorded on $TAG)"
  run git tag -a "$TAG" -m "$TAG (iOS $IOS_BUILD, Android $ANDROID_CODE)" -m "fingerprint: $FINGERPRINT"
else
  log "! couldn't compute the native fingerprint; ota.sh will compute it from the tag instead"
  run git tag -a "$TAG" -m "$TAG (iOS $IOS_BUILD, Android $ANDROID_CODE)"
fi
[[ "$DRY_RUN" == 1 ]] || COMMIT="$(git rev-parse HEAD)"
if [[ "$PUSH" == 1 ]]; then
  STAGE=push
  run git push --atomic origin "HEAD:refs/heads/$BASE" "refs/tags/$TAG"
  [[ "$DRY_RUN" == 1 ]] || PUSHED=true
else
  log "(--no-push: commit and tag stay local)"
fi

# ── 4. Build ─────────────────────────────────────────────────────────────────
run mkdir -p build
for p in "${PLATFORMS[@]}"; do
  STAGE="build:$p"
  section "Build $p"
  EXT=aab; [[ "$p" == ios ]] && EXT=ipa
  OUT="$ROOT/build/$p-$VERSION.$EXT"
  if ! run "${EAS[@]}" build --local --profile "$PROFILE" --platform "$p" --output "$OUT" --non-interactive >&2; then
    log ""
    log "Build failed for $p. $TAG stays where it is$([[ $PUSHED == true ]] && echo ' (already pushed)'); nothing was rolled back."
    log "Fix the problem, then rebuild from the tag:"
    log "  git checkout $TAG && ${EAS[*]} build --local --profile $PROFILE --platform $p --output $OUT --non-interactive"
    exit 1
  fi
  if [[ "$p" == ios ]]; then ART_IOS="$OUT"; else ART_ANDROID="$OUT"; fi
done

# ── 5. Submit ────────────────────────────────────────────────────────────────
if [[ "$SUBMIT" == 1 ]]; then
  STAGE=submit
  section "Submit (profile $SUBMIT_PROFILE)"
  if [[ "$YES" != 1 && "$DRY_RUN" != 1 ]]; then
    read -r -p "Submit $VERSION (${PLATFORMS[*]}) to the stores, Play track $TRACK? [y/N] " REPLY >&2
    if [[ ! "$REPLY" =~ ^[Yy] ]]; then
      log "Not submitting. Artifacts are in build/."
      for p in "${PLATFORMS[@]}"; do if [[ "$p" == ios ]]; then SUBMIT_IOS=declined; else SUBMIT_ANDROID=declined; fi; done
      exit 0
    fi
  fi
  for p in "${PLATFORMS[@]}"; do
    STAGE="submit:$p"
    ART="$ART_ANDROID"; [[ "$p" == ios ]] && ART="$ART_IOS"
    [[ "$DRY_RUN" == 1 ]] && ART="$ROOT/build/$p-$VERSION.$([[ $p == ios ]] && echo ipa || echo aab)"
    if run "${EAS[@]}" submit --platform "$p" --profile "$SUBMIT_PROFILE" --path "$ART" --non-interactive >&2; then
      RESULT=submitted; [[ "$DRY_RUN" == 1 ]] && RESULT=dry-run
    else
      RESULT=failed; FAILED_SUBMITS=$((FAILED_SUBMITS + 1))
      log "Submit failed for $p; retry with: ${EAS[*]} submit --platform $p --profile $SUBMIT_PROFILE --path $ART"
    fi
    if [[ "$p" == ios ]]; then SUBMIT_IOS=$RESULT; else SUBMIT_ANDROID=$RESULT; fi
  done
fi

STAGE=done
if [[ "$FAILED_SUBMITS" -gt 0 ]]; then STAGE=submit; exit 1; fi
if [[ "$DRY_RUN" == 1 && ${#PROBLEMS[@]} -gt 0 ]]; then STAGE=preflight; exit 1; fi
section "Done"
log "$TAG built$([[ $SUBMIT == 1 ]] && echo ' and submitted') in $((SECONDS - START))s."
