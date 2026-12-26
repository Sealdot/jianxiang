#!/bin/bash
set -eu
cd "$(dirname "$0")/../.."
temp=$(mktemp -d)
trap 'rm -rf "$temp"' EXIT
mkdir -p "$temp/home" "$temp/container"
swiftc -D DEBUG -j 1 -swift-version 5 -parse-as-library -target "$(uname -m)-apple-macosx14.0" \
  apple/Shared/{BookOCR,LocalStore,Sync,NativeLibrary,NativeLegacyView,ShareImport}.swift \
  apple/iOS/PhoneDraft.swift tests/native32/PhoneDraftTests.swift -o "$temp/phone-draft"
JX_ACCEPT_CONTAINER="$temp/container" CFFIXED_USER_HOME="$temp/home" "$temp/phone-draft" "$PWD/tests/fixtures/朝花夕拾.png"
