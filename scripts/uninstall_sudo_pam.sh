#!/bin/zsh
set -euo pipefail

if [[ "$EUID" -ne 0 ]]; then
  echo "请使用 sudo 运行此脚本："
  echo "  sudo $0"
  exit 1
fi

SUDO_LOCAL="/etc/pam.d/sudo_local"
if [[ -f "$SUDO_LOCAL" ]]; then
  sed -i '' '/pam_owlock\.so/d' "$SUDO_LOCAL"
fi
rm -f /usr/local/lib/pam/pam_owlock.so
echo "✅ 已卸载 Owlock 终端 sudo PAM 模块。"
