#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
temp=$(mktemp -d)
trap 'rm -rf "$temp"' EXIT
mkdir -p "$temp/home" "$temp/container"
ulimit -c 0
swiftc -D DEBUG -j 1 -swift-version 5 -parse-as-library -target "$(uname -m)-apple-macosx14.0" \
  apple/Shared/{BookOCR,LocalStore,Sync,NativeLibrary,NativeLegacyView,ShareImport}.swift \
  apple/iOS/{PhoneDraft,QuickCapture,SaveContentIntent}.swift tests/native33/QuickTests.swift -o "$temp/check"
JX_ACCEPT_CONTAINER="$temp/container" CFFIXED_USER_HOME="$temp/home" "$temp/check" "$PWD/tests/fixtures/朝花夕拾.png"
