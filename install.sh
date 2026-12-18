#!/bin/bash
# 构建 + 安装 + 启动
set -euo pipefail
cd "$(dirname "$0")"

./build.sh

pkill -x QuitGuard 2>/dev/null || true
rm -rf "$HOME/Applications/QuitGuard.app"
mkdir -p "$HOME/Applications"
cp -R dist/QuitGuard.app "$HOME/Applications/"
open "$HOME/Applications/QuitGuard.app"
echo "已安装并启动：$HOME/Applications/QuitGuard.app"
