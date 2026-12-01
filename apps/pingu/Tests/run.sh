#!/bin/bash
# Compiles Shared/App/MessageStore.swift with its test and runs it. Needs only swiftc; not part of an app target.
# MESSAGE_STORE=<file> tests another copy (e.g. the old struct, which must abort); SWIFTC_FLAGS=-O builds optimised.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
out="$(mktemp -d)"
trap 'rm -rf "$out"' EXIT
swiftc -parse-as-library ${SWIFTC_FLAGS:-} "${MESSAGE_STORE:-$here/../Shared/App/MessageStore.swift}" "$here/MessageStoreTests.swift" \
    -o "$out/message-store-tests"
"$out/message-store-tests" "$@"
