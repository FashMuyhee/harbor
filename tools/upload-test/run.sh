#!/bin/bash
# Builds and runs the upload test against Harbor's sources and a local fake server.
set -euo pipefail
cd "$(dirname "$0")/../.."
out="build/upload-test"
mkdir -p "$out"
port=$(( 20000 + RANDOM % 20000 ))
python3 -I tools/upload-test/server.py "$port" &
server=$!
trap 'kill $server 2>/dev/null || true' EXIT
sources=$(find Harbor -name '*.swift' ! -name 'HarborApp.swift')
# shellcheck disable=SC2086
swiftc -swift-version 6 -enable-upcoming-feature NonisolatedNonsendingByDefault -enable-upcoming-feature InferIsolatedConformances -target arm64-apple-macos26.0 \
  -o "$out/test" tools/upload-test/main.swift $sources
"$out/test" "$port"
