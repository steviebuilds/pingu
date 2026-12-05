#!/bin/bash
# Compiles the watch app's pure logic with its tests and runs them: InboxLoad, the pages (WatchPages.swift on
# WatchAPI.swift's shapes), then voice notes (the pieces and the phone's inbox in WatchShared/VoiceChunks.swift, the
# watch's outbox in VoiceDelivery.swift, MicCheck, VoiceSetup, and the New chat page's NewChatFlow.swift and NewChatLink.swift). Needs only swiftc; not part of the watch app target.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
out="$(mktemp -d)"
trap 'rm -rf "$out"' EXIT
swiftc -parse-as-library "$here/../InboxLoad.swift" "$here/InboxLoadTests.swift" -o "$out/inbox-load-tests"
"$out/inbox-load-tests"
swiftc -parse-as-library "$here/../../WatchShared/WatchAPI.swift" "$here/../WatchPages.swift" "$here/WatchPagesTests.swift" \
    -o "$out/watch-pages-tests"
"$out/watch-pages-tests"
swiftc -parse-as-library "$here/../../WatchShared/WatchAPI.swift" "$here/../../WatchShared/WatchLink.swift" \
    "$here/../../WatchShared/VoiceChunks.swift" "$here/../VoiceDelivery.swift" "$here/../MicCheck.swift" "$here/../VoiceSetup.swift" \
    "$here/../NewChatFlow.swift" "$here/../NewChatLink.swift" "$here/VoiceDeliveryTests.swift" "$here/NewChatTests.swift" \
    "$here/NewChatLinkTests.swift" -o "$out/voice-delivery-tests"
"$out/voice-delivery-tests"
