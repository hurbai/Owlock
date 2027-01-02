#!/bin/zsh
set -euo pipefail

if [[ "$EUID" -ne 0 ]]; then
  echo "请使用 sudo 运行此脚本："
  echo "  sudo zsh \"$0\""
  exit 1
fi

SCRIPT_DIR="$(cd -- "$(dirname -- "$0")" && pwd)"
ROOT_DIR="$(cd -- "$SCRIPT_DIR/.." && pwd)"
PAM_SRC_C="$ROOT_DIR/OwlockPAM/pam_owlock.c"
PAM_DST="/usr/local/lib/pam/pam_owlock.so"
SUDO_LOCAL="/etc/pam.d/sudo_local"
PAM_LINE="auth       sufficient     /usr/local/lib/pam/pam_owlock.so"

if ! command -v clang >/dev/null 2>&1; then
  echo "错误：未检测到 clang 编译器。"
  echo "请先安装 Xcode Command Line Tools："
  echo "  xcode-select --install"
  exit 1
fi

if [[ ! -f "$PAM_SRC_C" ]]; then
  echo "错误：未找到源码文件 $PAM_SRC_C"
  exit 1
fi

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

PAM_COMPILED="$TMP_DIR/pam_owlock.so"
echo "正在编译通用二进制 PAM 模块 (arm64 + x86_64)..."
clang -arch arm64 -arch x86_64 -shared -fPIC -undefined dynamic_lookup -framework Security -framework CoreFoundation "$PAM_SRC_C" -o "$PAM_COMPILED"

mkdir -p /usr/local/lib/pam
cp "$PAM_COMPILED" "$PAM_DST"
chown root:wheel "$PAM_DST"
chmod 755 "$PAM_DST"

if [[ ! -f "$SUDO_LOCAL" ]]; then
  if [[ -f /etc/pam.d/sudo_local.template ]]; then
    cp /etc/pam.d/sudo_local.template "$SUDO_LOCAL"
  else
    touch "$SUDO_LOCAL"
  fi
  chown root:wheel "$SUDO_LOCAL"
  chmod 644 "$SUDO_LOCAL"
fi

if ! grep -q "pam_owlock.so" "$SUDO_LOCAL"; then
  # 插在文件顶部，优先尝试 Owlock 鉴权
  TMP_FILE="$TMP_DIR/sudo_local"
  {
    echo "$PAM_LINE"
    cat "$SUDO_LOCAL"
  } > "$TMP_FILE"
  mv "$TMP_FILE" "$SUDO_LOCAL"
  chown root:wheel "$SUDO_LOCAL"
  chmod 644 "$SUDO_LOCAL"
fi

echo "✅ Owlock 终端 sudo PAM 模块安装完成！"
echo "现在可以执行 'sudo -k && sudo echo Owlock_OK' 测试 Owlock 终端 sudo 无感免密解锁。"
