#!/bin/zsh
set -euo pipefail

# 构建用于上传 GitHub Releases (hurbai/Owlock) 的 Universal (arm64 + x86_64) 分发包：
#   - dist/Owlock-v<version>.dmg        （手动下载双击拖拽至 Applications 安装）
#   - dist/Owlock-v<version>.zip        （供 App 内自动更新与一键安装脚本快速解压）
#   - dist/Owlock-v<version>.zip.sha256 （含 .zip 与 .dmg 双文件 SHA-256 校验和）

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
DIST_DIR="$ROOT_DIR/dist"

TMP_DERIVED="$(mktemp -d)"
cleanup() {
    rm -rf "$TMP_DERIVED"
}
trap cleanup EXIT

echo ">>> 正在干净构建 Universal (arm64 + x86_64) Release 版 Owlock.app ..."
xcodebuild \
    -project "$ROOT_DIR/Owlock.xcodeproj" \
    -scheme OwlockMac \
    -configuration Release \
    -derivedDataPath "$TMP_DERIVED" \
    ARCHS="arm64 x86_64" \
    ONLY_ACTIVE_ARCH=NO \
    clean build

APP_PATH="$TMP_DERIVED/Build/Products/Release/Owlock.app"
if [[ ! -d "$APP_PATH" ]]; then
    echo "❌ 未找到构建产物：$APP_PATH"
    exit 1
fi

echo ">>> 校验二进制架构："
/usr/bin/lipo -info "$APP_PATH/Contents/MacOS/Owlock"

VERSION="$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$APP_PATH/Contents/Info.plist")"
ZIP_NAME="Owlock-v${VERSION}.zip"
DMG_NAME="Owlock-v${VERSION}.dmg"
ZIP_PATH="$DIST_DIR/$ZIP_NAME"
DMG_PATH="$DIST_DIR/$DMG_NAME"
SHA_PATH="${ZIP_PATH}.sha256"

mkdir -p "$DIST_DIR"
rm -f "$ZIP_PATH" "$DMG_PATH" "$SHA_PATH"

echo ">>> 正在打包 $ZIP_NAME ..."
/usr/bin/ditto -c -k --sequesterRsrc --keepParent "$APP_PATH" "$ZIP_PATH"

echo ">>> 正在制作纯白极简拖拽安装镜像 $DMG_NAME ..."
DMG_STAGE="$TMP_DERIVED/dmg_stage"
RW_DMG="$TMP_DERIVED/Owlock-rw.dmg"
VOL_NAME="Owlock v${VERSION}"
mkdir -p "$DMG_STAGE/.background"
/usr/bin/ditto "$APP_PATH" "$DMG_STAGE/Owlock.app"
ln -s /Applications "$DMG_STAGE/Applications"

# 生成支持 Retina @2x 与普通屏 @1x 的多分辨率背景图
BG_1X="$ROOT_DIR/assets/dmg-background.png"
BG_2X="$ROOT_DIR/assets/dmg-background@2x.png"
BG_TARGET=""
if [[ -f "$BG_1X" && -f "$BG_2X" ]] && command -v tiffutil >/dev/null 2>&1; then
    /usr/bin/tiffutil -cathidpicheck "$BG_1X" "$BG_2X" -out "$DMG_STAGE/.background/background.tiff" >/dev/null
    BG_TARGET="background.tiff"
elif [[ -f "$BG_2X" ]]; then
    cp "$BG_2X" "$DMG_STAGE/.background/background.png"
    BG_TARGET="background.png"
elif [[ -f "$BG_1X" ]]; then
    cp "$BG_1X" "$DMG_STAGE/.background/background.png"
    BG_TARGET="background.png"
fi

# 1. 先创建临时读写镜像（UDRW）以便写入 Finder 窗口布局 (.DS_Store) 与自定义卷标图标
/usr/bin/hdiutil create \
    -volname "$VOL_NAME" \
    -srcfolder "$DMG_STAGE" \
    -fs HFS+ \
    -ov \
    -format UDRW \
    "$RW_DMG" >/dev/null

# 清理可能残留的同名挂载点
if [[ -d "/Volumes/$VOL_NAME" ]]; then
    /usr/bin/hdiutil detach "/Volumes/$VOL_NAME" -force >/dev/null 2>&1 || true
fi

ATTACH_OUT="$(/usr/bin/hdiutil attach -readwrite -noverify -noautoopen "$RW_DMG" 2>/dev/null)"
MOUNT_DEV="$(printf '%s\n' "$ATTACH_OUT" | awk -F'\t' '/\/Volumes\// {gsub(/^[ \t]+|[ \t]+$/, "", $1); print $1; exit}')"
MOUNT_DIR="$(printf '%s\n' "$ATTACH_OUT" | awk -F'\t' '/\/Volumes\// {print $NF; exit}')"

if [[ -n "$MOUNT_DIR" && -d "$MOUNT_DIR" ]]; then
    # 2. 通过 Finder 写入精确窗口尺寸（600×380 内容区）、隐藏工具栏/状态栏与左右图标位置
    if [[ -n "$BG_TARGET" ]]; then
        /usr/bin/osascript <<APPLESCRIPT >/dev/null 2>&1 || true
tell application "Finder"
    tell disk "$VOL_NAME"
        open
        delay 0.8
        set current view of container window to icon view
        set toolbar visible of container window to false
        set statusbar visible of container window to false
        set the bounds of container window to {240, 140, 840, 548}
        set theViewOptions to the icon view options of container window
        set arrangement of theViewOptions to not arranged
        set icon size of theViewOptions to 112
        set text size of theViewOptions to 13
        set background picture of theViewOptions to file ".background:$BG_TARGET"
        set position of item "Owlock.app" of container window to {168, 174}
        set position of item "Applications" of container window to {432, 174}
        update without registering applications
        delay 1.0
        close
        open
        delay 0.5
        close
    end tell
end tell
APPLESCRIPT
    fi

    # 3. 在 Finder 写完 .DS_Store 后写入自定义卷标图标（优先使用预裁切好的圆角 squircle assets/VolumeIcon.icns）
    #    并设置 HFS+ kHasCustomIcon 标志，避免被 Finder 改写根目录 FinderInfo 覆盖掉自定义图标标志
    VOL_ICNS="$ROOT_DIR/assets/VolumeIcon.icns"
    if [[ ! -f "$VOL_ICNS" ]]; then
        VOL_ICNS="$MOUNT_DIR/Owlock.app/Contents/Resources/AppIcon.icns"
    fi
    if [[ -f "$VOL_ICNS" ]]; then
        cp "$VOL_ICNS" "$MOUNT_DIR/.VolumeIcon.icns"
        if command -v SetFile >/dev/null 2>&1; then
            SetFile -c icnC "$MOUNT_DIR/.VolumeIcon.icns"
            SetFile -a C "$MOUNT_DIR"
        fi
        echo ">>> 已写入自定义圆角卷标图标：.VolumeIcon.icns"
    fi

    # 移除 Spotlight 索引缓存目录以保持镜像干净
    rm -rf "$MOUNT_DIR/.fseventsd" "$MOUNT_DIR/.Trashes" 2>/dev/null || true
    sync
    sleep 0.5
    /usr/bin/hdiutil detach "$MOUNT_DEV" -quiet 2>/dev/null || /usr/bin/hdiutil detach "$MOUNT_DIR" -force -quiet
fi

# 3. 转换为高压缩只读镜像（UDZO）
/usr/bin/hdiutil convert "$RW_DMG" \
    -format UDZO \
    -imagekey zlib-level=9 \
    -o "$DMG_PATH" >/dev/null

(cd "$DIST_DIR" && /usr/bin/shasum -a 256 "$ZIP_NAME" "$DMG_NAME" > "${ZIP_NAME}.sha256")

echo ""
echo "✅ 打包完成！可直接将以下三个文件上传至 GitHub Release (tag: v${VERSION})："
echo "   - $DMG_PATH"
echo "   - $ZIP_PATH"
echo "   - $SHA_PATH"
cat "$SHA_PATH"
