#!/bin/bash
# Builds and runs the JobQueue test against Harbor's sources.
set -euo pipefail
cd "$(dirname "$0")/../.."
out="build/job-queue-test"
mkdir -p "$out"
sources=$(find Harbor -name '*.swift' ! -name 'HarborApp.swift')
# shellcheck disable=SC2086
swiftc -swift-version 6 -enable-upcoming-feature NonisolatedNonsendingByDefault -enable-upcoming-feature InferIsolatedConformances -target arm64-apple-macos26.0 \
  -o "$out/test" tools/job-queue-test/main.swift $sources
"$out/test"
