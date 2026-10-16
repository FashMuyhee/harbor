# shellcheck shell=bash
# Shared helpers for the Harbor scripts (status, release, ota, ota-context,
# promote). Source it from the repo root; it defines settings, functions, $EAS
# and $NATIVE_RE only. Bash 3.2-safe (macOS /bin/bash).

# ── Settings ─────────────────────────────────────────────────────────────────
# Per-repo settings: scripts/harbor.env, which Harbor writes from the project's
# eas.json and git setup when it adds these scripts. It's sourced as bash, so
# write `: "${NAME:=value}"` to let the environment win.
if [[ -f "$PWD/scripts/harbor.env" ]]; then
  # shellcheck source=/dev/null
  source "$PWD/scripts/harbor.env"
fi
# Branch releases and --current OTAs come from ($RELEASE_BRANCH is the old name).
HARBOR_BASE_BRANCH="${HARBOR_BASE_BRANCH:-${RELEASE_BRANCH:-main}}"
# Branch promote.sh moves to the base branch by default.
HARBOR_DEV_BRANCH="${HARBOR_DEV_BRANCH:-dev}"
# eas.json build profile release.sh builds (and checks build numbers against).
HARBOR_BUILD_PROFILE="${HARBOR_BUILD_PROFILE:-production}"
# EAS Update channels ota.sh accepts (space-separated). Harbor's OTA tab offers
# preview and production.
HARBOR_OTA_CHANNELS="${HARBOR_OTA_CHANNELS:-production preview}"
# Play service-account JSON used when GOOGLE_SERVICE_ACCOUNT_KEY_PATH isn't set
# (Harbor sets it from its Keychain). Relative to the repo root; keep it out of
# git and out of EAS uploads (.gitignore and .easignore).
HARBOR_PLAY_KEY_FILE="${HARBOR_PLAY_KEY_FILE:-google-service-account.json}"
# Gitignored files the build needs (e.g. Firebase config), copied into the
# worktrees OTAs and fingerprints are made in so they see what the store build saw.
HARBOR_LOCAL_FILES="${HARBOR_LOCAL_FILES:-google-services.json GoogleService-Info.plist}"

# ── EAS CLI ──────────────────────────────────────────────────────────────────
# `$EAS_BIN`, else the repo's node_modules/.bin/eas (a pinned devDependency),
# else `eas` on PATH, else npx.
if [[ -n "${EAS_BIN:-}" ]]; then
  read -r -a EAS <<<"$EAS_BIN"
elif [[ -x "$PWD/node_modules/.bin/eas" ]]; then
  # The version pinned in devDependencies (absolute: later steps cd into worktrees).
  EAS=("$PWD/node_modules/.bin/eas")
elif command -v eas >/dev/null; then
  EAS=(eas)
else
  EAS=(npx --yes eas-cli)
fi

# Paths whose change can make an OTA unsafe for an installed binary (a hint;
# Expo's fingerprint is the real check).
NATIVE_RE='^(package\.json|app\.config\.(ts|js)|app\.json|eas\.json|react-native\.config\.js|Podfile|.*\.podspec|.*expo-module\.config\.json|(plugins|patches)/.*|(.*/)?(ios|android)/.*)$'

# copy_local_files <from-dir> <to-dir>: the $HARBOR_LOCAL_FILES that exist in
# <from-dir> and not yet in <to-dir>.
copy_local_files() {
  local f
  for f in $HARBOR_LOCAL_FILES; do
    if [[ -f "$1/$f" && ! -e "$2/$f" ]]; then cp -p "$1/$f" "$2/$f"; fi
  done
}

# config_at <ref>: sets CFG_VERSION and CFG_RUNTIME for the commit, from its
# app.version.json. The runtime policy is appVersion, so runtime = version.
config_at() {
  CFG_VERSION="" CFG_RUNTIME=""
  CFG_VERSION="$(git show "$1:app.version.json" 2>/dev/null | jq -r '.version // empty' 2>/dev/null || true)"
  CFG_RUNTIME="$CFG_VERSION"
}

# resolve_release_ref <version>: where version <v>'s code lives. Release
# branches are created lazily (the first time a hotfix is cherry-picked), so:
# whichever of release/<v> and origin/release/<v> is ahead, else the build tag
# v<v> (RR_FROM_TAG=1). Sets RR_REF, RR_HAS_LOCAL, RR_HAS_REMOTE, RR_FROM_TAG.
# On failure sets RR_ERROR and returns 1. Never falls back to the base branch.
resolve_release_ref() {
  local v="$1"
  RR_REF="" RR_ERROR="" RR_HAS_LOCAL=0 RR_HAS_REMOTE=0 RR_FROM_TAG=0
  git rev-parse -q --verify "refs/remotes/origin/release/$v" >/dev/null && RR_HAS_REMOTE=1
  git rev-parse -q --verify "refs/heads/release/$v" >/dev/null && RR_HAS_LOCAL=1
  if [[ "$RR_HAS_REMOTE$RR_HAS_LOCAL" == 00 ]]; then
    if git rev-parse -q --verify "refs/tags/v$v" >/dev/null; then
      RR_REF="v$v" RR_FROM_TAG=1
      return 0
    fi
    RR_ERROR="$v was never released: no tag v$v or release/$v branch (never falls back to $HARBOR_BASE_BRANCH)"
    return 1
  fi
  RR_REF="release/$v"
  [[ "$RR_HAS_REMOTE" == 1 ]] && RR_REF="origin/release/$v"
  if [[ "$RR_HAS_REMOTE$RR_HAS_LOCAL" == 11 ]]; then
    if git merge-base --is-ancestor "origin/release/$v" "release/$v"; then
      RR_REF="release/$v"
    elif ! git merge-base --is-ancestor "release/$v" "origin/release/$v"; then
      RR_ERROR="release/$v has diverged from origin/release/$v; reconcile it first"
      return 1
    fi
  fi
}

# fingerprint_of <dir> <out.json>: Expo's native fingerprint of a checkout with
# node_modules installed. OTA_*/RUNTIME_OVERRIDE change the resolved config and
# therefore the hash, so they're unset: both sides of a comparison must match.
fingerprint_of() {
  (cd "$1" && env -u OTA_LABEL -u OTA_CRITICAL -u RUNTIME_OVERRIDE \
    npx --no-install @expo/fingerprint . 2>/dev/null) >"$2" && jq -e '.hash' "$2" >/dev/null 2>&1
}

# tag_fingerprint <version>: the hash release.sh recorded on tag v<version>.
tag_fingerprint() {
  git for-each-ref "refs/tags/v$1" --format='%(contents)' | sed -nE 's/^fingerprint: ([0-9a-f]+)$/\1/p' | sed -n 1p
}

# fingerprint_at_commit <commit> <out.json>: the fingerprint of <commit> as EAS
# builds it — a clean checkout, so no generated ios/ android/ or .env files
# (which this checkout may have and .easignore excludes) — reusing this
# checkout's node_modules instead of reinstalling.
fingerprint_at_commit() {
  local root wt status=0
  root="$(git rev-parse --show-toplevel)"
  wt="$root/.worktrees/fingerprint-tmp-$$"
  git worktree add --quiet --detach "$wt" "$1" >/dev/null 2>&1 || return 1
  ln -s "$root/node_modules" "$wt/node_modules"
  copy_local_files "$root" "$wt"
  fingerprint_of "$wt" "$2" || status=1
  git worktree remove --force "$wt" >/dev/null 2>&1 || true
  rmdir "$root/.worktrees" 2>/dev/null || true
  return "$status"
}
