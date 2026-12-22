#!/bin/bash
# Checks which patch-package patches the bundled scripts let through as an OTA,
# and that a changed patch forces a reinstall. Runs in a throwaway git repo.
set -euo pipefail
here="$(cd "$(dirname "$0")/../.." && pwd)"
ROOT="$(mktemp -d)"
trap 'rm -rf "$ROOT"' EXIT
cd "$ROOT"
# shellcheck source=/dev/null
source "$here/Harbor/Resources/RepoScripts/lib/harbor-common.sh"
failed=0
expect() { if [[ "$2" == "$3" ]]; then echo "ok   $1: $2"; else echo "FAIL $1: $2, expected $3"; failed=1; fi; }
touches() { local f; for f in "$@"; do echo "diff --git a/node_modules/$f b/node_modules/$f"; done; }
kind() { if patch_is_js_only; then echo js; else echo native; fi; }

expect "app JS" "$(touches expo-router/build/ExpoRoot.js pkg/src/a.tsx | kind)" js
for f in pkg/ios/A.m pkg/android/src/A.kt pkg/plugin/build/index.js pkg/app.plugin.js pkg/src/NativeFoo.ts \
  pkg/src/FooNativeComponent.ts pkg/package.json pkg/react-native.config.js @expo/cli/build/a.js "pkg/a b.js"; do
  expect "$f" "$(touches "$f" | kind)" native
done
expect "JS and native together" "$(touches pkg/a.js pkg/ios/A.m | kind)" native
expect "binary" "$({ touches pkg/a.js; echo 'GIT binary patch'; } | kind)" native
expect "unreadable" "$(echo hello | kind)" native

git init -q .; git config user.email test@example.com; git config user.name test; git config commit.gpgsign false
save() { git add -A && git commit -q --allow-empty -m "$1" && git tag "$1"; }
between() { if js_only_patches "$1" "$2" >/dev/null; then echo js; else echo native; fi; }
echo '{}' >package-lock.json; echo node_modules >.gitignore; mkdir patches; touches a/ios/A.m >patches/a.patch; save base
touches b/b.js >patches/b.patch; save js
touches a/a.js >patches/a.patch; save dropped-native
git rm -q patches/a.patch; save removed
expect "JS patch added" "$(between base js)" js
expect "nothing changed" "$(between js js)" native
expect "native part of a patch dropped" "$(between js dropped-native)" native
expect "native patch removed" "$(between js removed)" native

npm() { echo run >>"$ROOT/installs"; mkdir -p node_modules; }
installs() { harbor_install_deps "$ROOT" >/dev/null 2>&1; wc -l <"$ROOT/installs" | tr -d ' '; }
expect "first install" "$(installs)" 1
expect "nothing changed: skipped" "$(installs)" 1
echo "# edit" >>patches/b.patch
expect "patch changed: reinstalled" "$(installs)" 2
exit "$failed"
