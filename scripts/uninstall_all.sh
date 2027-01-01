#!/bin/zsh
set -euo pipefail

echo "⚠️  即将彻底卸载 Owlock 及其所有配置、钥匙串密码、遗留定时任务、PAM 模块与编译缓存。"
read "CONFIRM?确认继续彻底卸载吗？输入 y 回车继续: "
if [[ "${CONFIRM:-}" != "y" && "${CONFIRM:-}" != "Y" ]]; then
  echo "已取消卸载。"
  exit 0
fi

UID_NUM=$(id -u)

# 1. 退出正在运行的 Owlock
pkill -x Owlock 2>/dev/null || true

# 2. 清理旧版遗留 LaunchAgent（如存在）
PLIST="$HOME/Library/LaunchAgents/com.hurbai.owlock.resign.plist"
if [[ -f "$PLIST" ]]; then
  launchctl bootout "gui/$UID_NUM" "$PLIST" 2>/dev/null || true
  rm -f "$PLIST"
  echo "✅ 已移除旧版后台定时任务"
fi

# 3. 卸载终端 sudo PAM 模块与临时 Socket
rm -f "/tmp/owlock_sudo_${UID_NUM}.sock"
if [[ -f /usr/local/lib/pam/pam_owlock.so ]] || grep -q "pam_owlock.so" /etc/pam.d/sudo_local 2>/dev/null; then
  echo "🔐 需要管理员权限移除 /usr/local/lib/pam/pam_owlock.so 及 /etc/pam.d/sudo_local 配置："
  sudo sed -i '' '/pam_owlock\.so/d' /etc/pam.d/sudo_local 2>/dev/null || true
  sudo rm -f /usr/local/lib/pam/pam_owlock.so
  echo "✅ 已移除终端 sudo PAM 模块"
fi

# 4. 清除钥匙串中的解锁密码、历史残留凭据与本机签名证书（含早期 NearWake 旧名）
for SVC in "com.hurbai.owlock" "com.hurbai.NearWake"; do
  while security delete-generic-password -s "$SVC" >/dev/null 2>&1; do :; done
done
LOGIN_KC="$HOME/Library/Keychains/login.keychain-db"
SIGNER_KC="$HOME/Library/Application Support/Owlock/signer.keychain-db"
if [[ -f "$SIGNER_KC" ]]; then
  TMP_CRT="$(mktemp)"
  if security find-certificate -c "Owlock Local Signer" -p "$SIGNER_KC" > "$TMP_CRT" 2>/dev/null && [[ -s "$TMP_CRT" ]]; then
    echo "🔐 需要管理员权限移除系统信任列表中的 Owlock Local Signer 信任记录："
    sudo security remove-trusted-cert -d "$TMP_CRT" >/dev/null 2>&1 || true
  fi
  rm -f "$TMP_CRT"
fi
for HASH in $(security find-certificate -a -Z -c "Owlock Local Signer" "$LOGIN_KC" 2>/dev/null | awk '/SHA-1 hash:/ {print $3}'); do
  security delete-certificate -Z "$HASH" "$LOGIN_KC" >/dev/null 2>&1 || true
done
SYS_HASHES=($(security find-certificate -a -Z -c "Owlock Local Signer" /Library/Keychains/System.keychain 2>/dev/null | awk '/SHA-1 hash:/ {print $3}'))
if (( ${#SYS_HASHES[@]} > 0 )); then
  echo "🔐 需要管理员权限移除系统钥匙串中的 ${#SYS_HASHES[@]} 个 Owlock Local Signer 证书与信任记录："
  for HASH in "${SYS_HASHES[@]}"; do
    sudo security delete-certificate -Z "$HASH" -t /Library/Keychains/System.keychain >/dev/null 2>&1 || true
  done
fi
echo "✅ 已清空钥匙串中的加密密码、历史残留凭据与本机签名证书"

# 5. 清除 UserDefaults 偏好设置与系统应用缓存（含早期 NearWake 旧名残留）
for BUNDLE in "com.hurbai.owlock.mac" "com.hurbai.nearwake.mac"; do
  defaults delete "$BUNDLE" >/dev/null 2>&1 || true
  rm -f "$HOME/Library/Preferences/${BUNDLE}.plist"
  rm -rf "$HOME/Library/Caches/${BUNDLE}"
  rm -rf "$HOME/Library/HTTPStorages/${BUNDLE}"
  rm -rf "$HOME/Library/Saved Application State/${BUNDLE}.savedState"
  tccutil reset All "$BUNDLE" >/dev/null 2>&1 || true
done
echo "✅ 已清除偏好设置、应用缓存与隐私权限记录"

# 6. 删除应用日志缓存与 Xcode DerivedData
rm -rf "$HOME/Library/Application Support/Owlock"
rm -rf "$HOME/Library/Developer/Xcode/DerivedData"/Owlock-*(N)
rm -rf "$HOME/Library/Developer/Xcode/DerivedData"/NearWake-*(N)
echo "✅ 已清除日志目录与 Xcode 编译缓存"

# 7. 删除 /Applications/Owlock.app（删除应用本体后登录项也会自动失效）
TARGET_APP="/Applications/Owlock.app"
if [[ -e "$TARGET_APP" ]]; then
  if [[ -w "/Applications" && -w "$TARGET_APP" ]] && rm -rf "$TARGET_APP" 2>/dev/null; then
    echo "✅ 已删除 $TARGET_APP"
  else
    echo "🔐 移除 $TARGET_APP 需要管理员权限："
    sudo rm -rf "$TARGET_APP"
    echo "✅ 已删除 $TARGET_APP"
  fi
else
  echo "ℹ️  未检测到 $TARGET_APP"
fi

echo ""
echo "🎉 Owlock 已 100% 无残留卸载完毕！"
