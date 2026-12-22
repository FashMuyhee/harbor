# shellcheck shell=bash
# Shared helpers for the Harbor scripts (status, release, ota, ota-context,
# native-check, promote). Source it from the repo root; it defines settings,
# functions and $EAS only. Bash 3.2-safe (macOS /bin/bash).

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

# Deprecated: older copies of ota-context.sh and promote.sh read this to guess
# native files by name. Nothing in these scripts uses it any more; whether a
# change is native comes from Expo's fingerprint (below).
NATIVE_RE='^(package\.json|app\.config\.(ts|js)|app\.json|eas\.json|react-native\.config\.js|Podfile|.*\.podspec|.*expo-module\.config\.json|(plugins|patches)/.*|(.*/)?(ios|android)/.*)$'

# ── Native changes (Expo fingerprint) ───────────────────────────────────────
# Whether code can go out as an OTA is decided by Expo's native fingerprint,
# never by guessing from file names: the fingerprint hashes exactly what goes
# into the native build (resolved app config minus version numbers, files the
# config uses, config plugins, every autolinked native module's package and
# native code, the React Native version, package.json scripts, patches/, and
# .gitignore). These helpers compare a checkout with the store build's tag.

# harbor_install_deps <dir>: install <dir>'s dependencies with its lockfile,
# skipped when neither the lockfile nor patches/ (applied by postinstall) has
# changed since the last install there.
harbor_install_deps() {
  local dir="$1" lock cmd sum stamp="$1/node_modules/.harbor-lockfile-sha"
  if [[ -f "$dir/yarn.lock" ]]; then lock=yarn.lock; cmd=(yarn install --frozen-lockfile)
  elif [[ -f "$dir/pnpm-lock.yaml" ]]; then lock=pnpm-lock.yaml; cmd=(pnpm install --frozen-lockfile)
  else lock=package-lock.json; cmd=(npm ci --no-audit --no-fund); fi
  sum="$(shasum "$dir/$lock" 2>/dev/null | cut -c1-40)"
  if [[ -n "$sum" && -d "$dir/patches" ]]; then
    sum="$sum-$(cd "$dir" && find patches -type f -name '*.patch' -exec shasum {} + | LC_ALL=C sort | shasum | cut -c1-40)"
  fi
  if [[ -n "$sum" && -f "$stamp" && "$(cat "$stamp")" == "$sum" ]]; then
    echo "dependencies up to date in ${dir##*/} ($lock and patches unchanged)" >&2
    return 0
  fi
  echo "+ (cd ${dir#"$ROOT"/} && ${cmd[*]})" >&2
  (cd "$dir" && "${cmd[@]}") >&2 || return 1
  mkdir -p "$dir/node_modules" && echo "$sum" >"$stamp"
}

# harbor_detached_worktree <dir> <ref> [cherry-pick…]: a detached checkout of
# <ref> plus the cherry-picks, with dependencies and $HARBOR_LOCAL_FILES. No
# branch is created and nothing is pushed. Fails (cleanly) on a conflict.
harbor_detached_worktree() {
  local wt="$1" ref="$2" sha
  shift 2
  mkdir -p "$ROOT/.worktrees"
  if [[ -d "$wt" ]]; then
    git -C "$wt" cherry-pick --abort >/dev/null 2>&1 || true
    git -C "$wt" reset --quiet --hard && git -C "$wt" checkout --quiet --detach "$ref" || return 1
  else
    git worktree add --quiet --detach "$wt" "$ref" || return 1
  fi
  for sha in "$@"; do
    if ! git -C "$wt" cherry-pick -x "$sha" >/dev/null 2>&1; then
      git -C "$wt" cherry-pick --abort >/dev/null 2>&1 || true
      echo "✗ cherry-pick of $sha onto $ref conflicts" >&2
      return 1
    fi
  done
  harbor_install_deps "$wt" || return 1
  copy_local_files "$ROOT" "$wt"
}

# baseline_fingerprint <version> <out.json>: the full fingerprint of the
# v<version> store build, computed at the tag commit in a clean checkout and
# cached per commit in .worktrees/fingerprint-cache.
baseline_fingerprint() {
  local rt="$1" base cache bwt
  base="$(git rev-parse -q --verify "v$rt^{commit}")" || { echo "no tag v$rt" >&2; return 1; }
  cache="$ROOT/.worktrees/fingerprint-cache/$base.json"
  if [[ ! -f "$cache" ]]; then
    echo "Computing the v$rt build's fingerprint at ${base:0:7}…" >&2
    bwt="$ROOT/.worktrees/fingerprint-$rt"
    harbor_detached_worktree "$bwt" "$base" || return 1
    mkdir -p "$(dirname "$cache")"
    fingerprint_of "$bwt" "$cache" || { rm -f "$cache"; echo "couldn't compute the fingerprint at v$rt" >&2; return 1; }
  fi
  cp "$cache" "$2"
}

# patch_is_js_only: reads a patch-package patch on stdin; succeeds when every
# file it touches is JavaScript that only the app bundle uses, so an OTA carries
# it. Native code, config plugins, build tooling, codegen specs (Native*.ts),
# binary hunks and anything it can't read count as native.
patch_is_js_only() {
  awk '
    function check(p) {
      sub(/^[ab]\//, "", p)
      seen = 1
      if (p !~ /^node_modules\// || p !~ /\.(js|cjs|mjs|jsx|ts|cts|mts|tsx)(\.map)?$/) bad = 1
      if (p ~ /(^|\/)node_modules\/(@expo|@react-native)\// || p ~ /(^|\/)node_modules\/expo-modules-autolinking\//) bad = 1
      if (p ~ /\/(android|ios|apple|macos|tvos|visionos|windows|cpp|plugin|plugins|config-plugins|scripts|bin|cli|codegen)\//) bad = 1
      if (p ~ /\/(app\.plugin|Native[^\/]*|[^\/]*NativeComponent[^\/]*|[^\/]*\.config)\.[^\/]*$/) bad = 1
    }
    /^diff --git / { if (NF != 4) bad = 1; else { check($3); check($4) } }
    /^(GIT binary patch|Binary files )/ { bad = 1 }
    END { exit (seen && !bad) ? 0 : 1 }'
}

# js_only_patches <since-commit> <commit>: prints the patches/ files that differ
# between the commits; fails unless there are some and all are JS only. Both
# versions of a changed patch are read, so dropping its native part counts too.
js_only_patches() {
  local files f ref
  files="$(git -c core.quotePath=false diff --no-renames --name-only "$1" "$2" -- patches)" || return 1
  [[ -n "$files" ]] || return 1
  while IFS= read -r f; do
    [[ "$f" == *.patch ]] || return 1
    for ref in "$1" "$2"; do
      git cat-file -e "$ref:$f" 2>/dev/null || continue
      git show "$ref:$f" | patch_is_js_only || return 1
    done
  done <<<"$files"
  echo "$files"
}

# native_compare <dir> <version> <outdir>: compares the checkout in <dir> with
# the v<version> store build. Sets NC_VERDICT to same (the same native code;
# JS-only patches may differ, listed in NC_JS_PATCHES), gitignore-only (only
# .gitignore differs; Expo hashes it to tell generated ios/ android/ from
# committed ones, so it can't change the build), native, or error (with
# NC_ERROR), plus NC_HASH and NC_BASE_HASH. Writes <outdir>/diff.json, without
# patches/ when only JS patches changed.
native_compare() {
  local dir="$1" rt="$2" out="$3" recorded patches='[.source, .addedSource, .removedSource, .beforeSource, .afterSource] | map(select(. != null)) | length > 0 and all(.type == "dir" and .filePath == "patches")'
  NC_VERDICT=error NC_ERROR="" NC_HASH="" NC_BASE_HASH="" NC_JS_PATCHES=""
  echo '[]' >"$out/diff.json"
  fingerprint_of "$dir" "$out/current.json" || { NC_ERROR="couldn't compute the native fingerprint of ${dir#"$ROOT"/}"; return 1; }
  NC_HASH="$(jq -r .hash "$out/current.json")"
  recorded="$(tag_fingerprint "$rt")"
  if [[ -n "$recorded" && "$recorded" == "$NC_HASH" ]]; then
    NC_BASE_HASH="$recorded" NC_VERDICT=same
    return 0
  fi
  baseline_fingerprint "$rt" "$out/base.json" || { NC_ERROR="couldn't compute the v$rt store build's fingerprint"; return 1; }
  NC_BASE_HASH="$(jq -r .hash "$out/base.json")"
  if [[ "$NC_BASE_HASH" == "$NC_HASH" ]]; then NC_VERDICT=same; return 0; fi
  if ! (cd "$dir" && npx --no-install @expo/fingerprint fingerprint:diff "$out/base.json" "$out/current.json" 2>/dev/null) >"$out/diff.json" ||
     ! jq -e 'type == "array" and length > 0' "$out/diff.json" >/dev/null 2>&1; then
    # Hashes differ but no readable diff: treat as native (fail closed).
    echo '[]' >"$out/diff.json"
    NC_VERDICT=native
    return 0
  fi
  if jq -e "any(.[]; $patches)" "$out/diff.json" >/dev/null 2>&1 &&
     NC_JS_PATCHES="$(js_only_patches "v$rt^{commit}" "$(git -C "$dir" rev-parse HEAD)")"; then
    jq "map(select($patches | not))" "$out/diff.json" >"$out/diff.tmp" && mv "$out/diff.tmp" "$out/diff.json"
    if jq -e 'length == 0' "$out/diff.json" >/dev/null; then NC_VERDICT=same; return 0; fi
  else
    NC_JS_PATCHES=""
  fi
  if jq -e '[.[] | [.source, .addedSource, .removedSource, .beforeSource, .afterSource] | map(select(. != null))]
      | all(length > 0 and all(.type == "file" and ((.filePath // "") | test("(^|/)\\.gitignore$"))))' \
      "$out/diff.json" >/dev/null 2>&1; then
    NC_VERDICT=gitignore-only
  else
    NC_VERDICT=native
  fi
}

# dep_version <commit> <package>: the version <package> resolved to at
# <commit> (package-lock.json), else the range package.json asked for.
dep_version() {
  local v
  v="$(git show "$1:package-lock.json" 2>/dev/null | jq -r --arg p "node_modules/$2" '.packages[$p].version // empty' 2>/dev/null)"
  [[ -n "$v" ]] || v="$(git show "$1:package.json" 2>/dev/null |
    jq -r --arg p "$2" '.dependencies[$p] // .devDependencies[$p] // empty' 2>/dev/null)"
  echo "${v:-none}"
}

# native_changes <diff.json> <since-commit> <commit>: the fingerprint diff as a
# JSON array of {op, category, detail, path, reasons, commits[]}, where
# commits are those in since..commit that changed that source. Packages are
# matched in package.json and the lockfiles; the resolved app config by its
# config files (a change can also come from a file or env var the config reads).
native_changes() {
  local diff="$1" since="$2" commit="$3" entry type path id reasons op category detail name pathspec cmts grep
  local lockfiles=(package.json package-lock.json yarn.lock pnpm-lock.yaml)
  jq -c '.[]? | {op, s: (.afterSource // .beforeSource // .addedSource // .removedSource // .source // {})}' "$diff" |
  while IFS= read -r entry; do
    op="$(jq -r '.op // "changed"' <<<"$entry")"
    type="$(jq -r '.s.type // ""' <<<"$entry")"
    path="$(jq -r '.s.filePath // ""' <<<"$entry")"
    id="$(jq -r '.s.id // ""' <<<"$entry")"
    reasons="$(jq -c '.s.reasons // [] | unique' <<<"$entry")"
    grep="" pathspec=()
    case "$type:$path:$id" in
      package:*node_modules/react-native/package.json*)
        category="React Native version"; name=react-native ;;
      package:*)
        name="$(sed -E 's|^(.*/)?node_modules/(.+)/package\.json$|\2|' <<<"$path")"
        if jq -e 'any(test("Autolinking"))' <<<"$reasons" >/dev/null; then category="Native module"; else category="Config plugin package"; fi ;;
      contents:*:expoConfig)
        category="App config"; pathspec=(app.json app.config.ts app.config.js app.config.mjs app.config.cjs) ;;
      contents:*:packageJson:scripts)
        category="package.json scripts"; pathspec=(package.json) ;;
      contents:*)
        category="Native module list"; pathspec=("${lockfiles[@]}" react-native.config.js) ;;
      *)
        if jq -e 'index("bareGitIgnore")' <<<"$reasons" >/dev/null; then category=".gitignore (doesn't change the build)"
        elif jq -e 'index("patchPackage")' <<<"$reasons" >/dev/null; then category="patch-package patches"
        elif jq -e 'index("expoConfigExternalFile")' <<<"$reasons" >/dev/null; then category="File the app config uses"
        elif jq -e 'index("expoConfigPlugins")' <<<"$reasons" >/dev/null; then category="Config plugin"
        elif jq -e 'any(test("Autolinking"))' <<<"$reasons" >/dev/null; then category="Native module code"
        elif jq -e 'any(test("^bare"))' <<<"$reasons" >/dev/null; then category="Native project (ios/ android/)"
        else category="$(jq -r 'join(", ")' <<<"$reasons")"; fi
        pathspec=("$path") ;;
    esac
    detail="${path:-$id}"
    if [[ "$type" == package ]]; then
      detail="$name $(dep_version "$since" "$name") → $(dep_version "$commit" "$name")"
      grep="\"(node_modules/)?${name//./\\.}\""
      pathspec=("${lockfiles[@]}")
    fi
    if [[ -n "$grep" ]]; then
      cmts="$(git log --no-merges --format='%H%x1f%s' -E -G "$grep" "$since..$commit" -- "${pathspec[@]}" 2>/dev/null || true)"
    elif [[ ${#pathspec[@]} -gt 0 && -n "${pathspec[0]}" ]]; then
      cmts="$(git log --no-merges --format='%H%x1f%s' "$since..$commit" -- "${pathspec[@]}" 2>/dev/null || true)"
    else
      cmts=""
    fi
    jq -cn --arg op "$op" --arg category "$category" --arg detail "$detail" --arg path "$path" \
      --argjson reasons "$reasons" --arg commits "$cmts" \
      '{op: $op, category: $category, detail: $detail, path: (if $path == "" then null else $path end), reasons: $reasons,
        commits: ($commits | split("\n") | map(select(length > 0) | split("\u001f") | {sha: .[0], subject: .[1]}))}'
  done | jq -sc '.'
}
