#!/bin/bash
# 卸载
set -euo pipefail
pkill -x QuitGuard 2>/dev/null || true
rm -rf "$HOME/Applications/QuitGuard.app"
echo "已删除 ~/Applications/QuitGuard.app"
echo "如曾开启开机自启，请到 系统设置 → 通用 → 登录项 中移除 QuitGuard 残留项。"
