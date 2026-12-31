#!/bin/zsh
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
echo "正在清理 Owlock 后台配置与缓存..."

# 1. 若存在旧版遗留 LaunchAgent，一并清理
PLIST="$HOME/Library/LaunchAgents/com.hurbai.owlock.resign.plist"
UID_NUM=$(id -u)
if [[ -f "$PLIST" ]]; then
  launchctl bootout "gui/$UID_NUM" "$PLIST" 2>/dev/null || true
  rm -f "$PLIST"
  echo "✅ 已移除旧版后台定时任务 ($PLIST)"
fi

# 2. 清理缓存与日志目录
SUPPORT_DIR="$HOME/Library/Application Support/Owlock"
if [[ -d "$SUPPORT_DIR" ]]; then
  rm -rf "$SUPPORT_DIR"
  echo "✅ 已清理缓存与日志目录 ($SUPPORT_DIR)"
fi

# 3. 卸载终端 sudo PAM 模块（若已安装）
if [[ -f /usr/local/lib/pam/pam_owlock.so ]] || grep -q "pam_owlock.so" /etc/pam.d/sudo_local 2>/dev/null; then
  echo "检测到终端 sudo PAM 模块，需要管理员权限卸载："
  sudo "$SCRIPT_DIR/uninstall_sudo_pam.sh"
else
  echo "ℹ️  未检测到终端 sudo PAM 模块"
fi

echo "🎉 Owlock 后台配置与缓存已清理完毕。"
