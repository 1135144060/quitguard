#!/bin/bash
# 构建 QuitGuard.app（原生 Swift，无第三方依赖）
# UNIVERSAL=1 时输出 arm64 + x86_64 通用二进制（用于发版）
set -euo pipefail
cd "$(dirname "$0")"

APP="dist/QuitGuard.app"
BIN="$APP/Contents/MacOS/QuitGuard"
rm -rf dist build
mkdir -p build/mc "$APP/Contents/MacOS"

# 本机 CommandLineTools 里编译器与 SDK 版本对不上时，退回到 26.5 SDK
SDKFLAGS=()
if ! xcrun --find swiftc >/dev/null 2>&1; then
  echo "缺少 Xcode Command Line Tools：xcode-select --install"; exit 1
fi
if ! swiftc -O -swift-version 5 -module-cache-path build/mc \
      -framework AppKit -framework Carbon -framework ServiceManagement \
      -o build/probe hold.swift >build/probe.log 2>&1; then
  if [ -d /Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk ]; then
    SDKFLAGS=(-sdk /Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk)
    rm -f build/probe
    swiftc -O -swift-version 5 "${SDKFLAGS[@]}" -module-cache-path build/mc \
      -framework AppKit -framework Carbon -framework ServiceManagement \
      -o build/probe hold.swift >>build/probe.log 2>&1 || { echo "编译失败："; cat build/probe.log; exit 1; }
  else
    echo "编译失败："; cat build/probe.log; exit 1
  fi
fi
rm -f build/probe

COMMON=(-O -swift-version 5 "${SDKFLAGS[@]+"${SDKFLAGS[@]}"}" -module-cache-path build/mc
        -framework AppKit -framework Carbon -framework ServiceManagement)

if [ "${UNIVERSAL:-0}" = "1" ]; then
  swiftc "${COMMON[@]}" -target arm64-apple-macos13  -o build/arm64  hold.swift
  swiftc "${COMMON[@]}" -target x86_64-apple-macos13 -o build/x86_64 hold.swift
  lipo -create -output "$BIN" build/arm64 build/x86_64
else
  swiftc "${COMMON[@]}" -o "$BIN" hold.swift
fi

cp Info.plist "$APP/Contents/Info.plist"
codesign --force --deep --sign - "$APP" >/dev/null 2>&1 || true

echo "已生成：$PWD/$APP"
echo "$APP"
