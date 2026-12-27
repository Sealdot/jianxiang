#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
ulimit -c 0
mkdir -p "$work/container/records" "$work/home"
xcrun swiftc -D DEBUG -j 1 -module-cache-path "$work/module-cache" -I "$(xcrun --show-sdk-path)/usr/include/libxml2" -swift-version 5 -parse-as-library -target "$(uname -m)-apple-macosx14.0" \
  apple/Shared/{BookOCR,LocalStore,Sync,NativeLibrary,NativeLegacyView,ShareImport}.swift \
  apple/iOS/{PhoneDraft,QuickCapture,SemanticIndex,ModelService,ThoughtLibrary,PersonalGPT,ThinkingSession,WeChatPage,PublicPage,SourceReader,SourceLibrary,SourceProcessing}.swift \
  "tests/native43/RecallTests.swift" -o "$work/check"
JX_ACCEPT_CONTAINER="$work/container" JX_ACCEPT_RECORDS="$work/container/records" CFFIXED_USER_HOME="$work/home" "$work/check" "$PWD/tests/fixtures/朝花夕拾.png" "$@"
