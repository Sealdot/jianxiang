#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
area=$(mktemp -d "${TMPDIR:-/tmp}/jx-native-test.XXXXXX")
trap 'rm -rf "$area"' EXIT
mkdir -p "$area/home" .build
swiftc -D DEBUG -j 1 -swift-version 5 -parse-as-library \
  apple/Shared/{BookOCR,LocalStore,Sync,NativeLibrary,NativeLegacyView}.swift \
  apple/Mac/{HotKey,QuickEntry,QuickFind,LocalLibrary,RecordDetail}.swift \
  tests/mac31/Capture.swift -o .build/capture-probe
JX_ACCEPT_CONTAINER="$area/standalone" CFFIXED_USER_HOME="$area/home" \
  .build/capture-probe "${1:-$area/probe}"
