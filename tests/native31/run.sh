#!/bin/bash
# Build one shared test binary, then run each check in its own disposable library.
set -euo pipefail
cd "$(dirname "$0")/../.."
python3 -IBS tests/native31/check_strings.py
work=$(mktemp -d "${TMPDIR:-/tmp}/jianxiang-check.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
swiftc -j 1 -DWR_ACCEPTANCE -DDEBUG -whole-module-optimization -Onone -swift-version 5 \
  -parse-as-library -target "$(uname -m)-apple-macosx14.0" \
  -I "$(xcrun --sdk macosx --show-sdk-path)/usr/include/libxml2" \
  apple/Shared/{BookOCR,LocalStore,NativeLibrary,NativeLegacyView,Sync}.swift \
  apple/Mac/{HotKey,LocalLibrary,QuickEntry,QuickFind,WeReadEngine,WeReadService,WeReadPanel,RecordDetail,WeChatPage,DouyinPage,LinkIndex}.swift \
  tests/native31/*.swift tests/mac31/Capture.swift -o "$work/probe"

run_check() {
  local name="$1"
  shift
  mkdir -p "$work/$name/home"
  if [[ "$name" == capture && $# -eq 0 ]]; then set -- "$work/$name/probe"; fi
  echo "== $name =="
  JX_RUN="$name" JX_ACCEPT_CONTAINER="$work/$name/container" CFFIXED_USER_HOME="$work/$name/home" "$work/probe" "$@"
}
case "${1:-all}" in
  all)
    for check in timeline capture appearance weread wechat douyin; do run_check "$check"; done ;;
  timeline|capture|appearance|weread|wechat|douyin) run_check "$@" ;;
  *) echo "Unknown Mac test" >&2; exit 2 ;;
esac
