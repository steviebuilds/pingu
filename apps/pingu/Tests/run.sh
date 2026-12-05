#!/bin/bash
# Compiles Shared/App/MessageStore.swift and macOS/ComposerTextSync.swift with their tests and runs them. Needs only
# swiftc; not part of an app target. Arguments pick MessageStore cases.
# MESSAGE_STORE=<file> tests another copy (e.g. the old struct, which must abort); SWIFTC_FLAGS=-O builds optimised.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
out="$(mktemp -d)"
trap 'rm -rf "$out"' EXIT
swiftc -parse-as-library ${SWIFTC_FLAGS:-} "${MESSAGE_STORE:-$here/../Shared/App/MessageStore.swift}" "$here/MessageStoreTests.swift" \
    -o "$out/message-store-tests"
"$out/message-store-tests" "$@"
swiftc -parse-as-library ${SWIFTC_FLAGS:-} "$here/../macOS/ComposerTextSync.swift" "$here/ComposerTextSyncTests.swift" \
    -o "$out/composer-text-sync-tests"
"$out/composer-text-sync-tests"
