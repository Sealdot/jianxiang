#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
ulimit -c 0
mkdir -p "$work/container" "$work/home"
xcrun swiftc -D DEBUG -j 1 -swift-version 5 -parse-as-library -target "$(uname -m)-apple-macosx14.0" \
  apple/Shared/{BookOCR,LocalStore,Sync,NativeLibrary,NativeLegacyView,ShareImport}.swift \
  apple/iOS/{PhoneDraft,QuickCapture,SemanticIndex,ModelService,ThoughtLibrary,PersonalGPT,ThinkingSession}.swift \
  tests/native41/ThinkingTests.swift -o "$work/check"
JX_ACCEPT_CONTAINER="$work/container" CFFIXED_USER_HOME="$work/home" "$work/check"
