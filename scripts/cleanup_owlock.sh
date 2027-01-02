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

# 2. 仅清理运行日志与临时 sudo Socket（保留 signer.keychain-db、.signer_kc_pass 与 /Applications/Owlock.app）
SUPPORT_DIR="$HOME/Library/Application Support/Owlock"
LOG_REMOVED=0
for LOG_FILE in "$SUPPORT_DIR/mac_events.log" "$SUPPORT_DIR/mac_events.jsonl"; do
  if [[ -e "$LOG_FILE" ]]; then
    rm -f "$LOG_FILE"
    LOG_REMOVED=1
  fi
done
if (( LOG_REMOVED )); then
  echo "✅ 已清理运行日志 ($SUPPORT_DIR/mac_events.{log,jsonl}，已保留本机签名钥匙串)"
else
  echo "ℹ️  未检测到可清理的运行日志（本机签名钥匙串已保留）"
fi

SUDO_SOCK="/tmp/owlock_sudo_${UID_NUM}.sock"
if [[ -e "$SUDO_SOCK" || -S "$SUDO_SOCK" ]]; then
  rm -f "$SUDO_SOCK"
  echo "✅ 已移除临时 sudo Socket ($SUDO_SOCK)"
fi

# 3. 清理历史遗留的终端 sudo PAM 模块（若旧版曾安装）
if [[ -f /usr/local/lib/pam/pam_owlock.so ]] || grep -q "pam_owlock.so" /etc/pam.d/sudo_local 2>/dev/null; then
  echo "检测到旧版终端 sudo PAM 模块，需要管理员权限移除："
  sudo sed -i '' '/pam_owlock\.so/d' /etc/pam.d/sudo_local 2>/dev/null || true
  sudo rm -f /usr/local/lib/pam/pam_owlock.so
  echo "✅ 已移除旧版终端 sudo PAM 模块"
else
  echo "ℹ️  未检测到旧版终端 sudo PAM 模块"
fi

echo "🎉 Owlock 后台配置与缓存已清理完毕。"
