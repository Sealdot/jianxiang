#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
swiftc -swift-version 5 -parse-as-library -target "$(uname -m)-apple-macosx14.0" \
  apple/Shared/{BookOCR,LocalStore,NativeLibrary,NativeLegacyView,Sync}.swift \
  apple/Mac/{QuickFind,RecordDetail}.swift tests/native31/TimelineAcceptance.swift \
  -o "$work/timeline"
"$work/timeline"
