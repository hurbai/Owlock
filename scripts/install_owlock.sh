#!/bin/zsh
set -euo pipefail

# Owlock 一键安装脚本（从 GitHub Releases 下载最新版，并用本机 20 年自签名证书签名）
# 特性：
#   1. 自动去除 macOS 隔离属性（避免未公证应用弹出“已损坏”）；
#   2. 自动在本机创建并信任 20 年有效期代码签名证书（Owlock Local Signer）；
#   3. 后续在 Owlock 设置页点击「立即更新」时将自动复用同一张证书重签，
#      无需付费 Apple 开发者账号即可保留辅助功能、蓝牙权限与钥匙串密码。

REPO="hurbai/Owlock"
SIGNER_NAME="Owlock Local Signer"
TARGET_APP="/Applications/Owlock.app"
SIGNER_DIR="$HOME/Library/Application Support/Owlock"
SIGNER_KEYCHAIN="$SIGNER_DIR/signer.keychain-db"
SIGNER_KC_PASS_FILE="$SIGNER_DIR/.signer_kc_pass"

TMP_DIR="$(mktemp -d)"
ORIG_USER_KEYCHAINS=()
KEYCHAIN_SEARCH_MODIFIED=0

restore_keychain_search_list() {
    if (( KEYCHAIN_SEARCH_MODIFIED )) && (( ${#ORIG_USER_KEYCHAINS[@]} > 0 )); then
        /usr/bin/security list-keychains -d user -s "${ORIG_USER_KEYCHAINS[@]}" >/dev/null 2>&1 || true
        KEYCHAIN_SEARCH_MODIFIED=0
    fi
}

# 临时将独立签名钥匙串加入用户钥匙串搜索列表，规避 macOS 14/15（尤其是 Intel 机型）上
# `codesign --keychain <customPath>` 报错 `The specified item could not be found in the keychain`
add_signer_keychain_to_search_list() {
    local kc="$1"
    [[ -n "$kc" ]] || return 0
    ORIG_USER_KEYCHAINS=()
    local line cleaned already_listed=0
    while IFS= read -r line; do
        cleaned="${line#"${line%%[![:space:]]*}"}"
        cleaned="${cleaned%"${cleaned##*[![:space:]]}"}"
        cleaned="${cleaned#\"}"
        cleaned="${cleaned%\"}"
        [[ -n "$cleaned" ]] || continue
        ORIG_USER_KEYCHAINS+=("$cleaned")
        if [[ "$cleaned" == "$kc" ]]; then
            already_listed=1
        fi
    done < <(/usr/bin/security list-keychains -d user 2>/dev/null || true)

    if (( ! already_listed )) && (( ${#ORIG_USER_KEYCHAINS[@]} > 0 )); then
        if /usr/bin/security list-keychains -d user -s "${ORIG_USER_KEYCHAINS[@]}" "$kc" >/dev/null 2>&1; then
            KEYCHAIN_SEARCH_MODIFIED=1
        fi
    fi
}

cleanup() {
    restore_keychain_search_list
    rm -rf "$TMP_DIR"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

echo ">>> 正在查询 $REPO 最新 Release..."
RELEASE_JSON="$TMP_DIR/release.json"
curl -fsSL \
    -H "Accept: application/vnd.github+json" \
    -H "User-Agent: Owlock-Installer" \
    "https://api.github.com/repos/$REPO/releases/latest" \
    -o "$RELEASE_JSON"

PARSED=$(/usr/bin/osascript -l JavaScript - "$RELEASE_JSON" <<'JXA'
ObjC.import("Foundation");
function run(argv) {
    var content = $.NSString.stringWithContentsOfFileEncodingError(argv[0], $.NSUTF8StringEncoding, null);
    if (!content || content.isNil()) {
        throw new Error("Failed to read release JSON");
    }
    var data = JSON.parse(ObjC.unwrap(content));
    var tag = data.tag_name || "";
    var assets = data.assets || [];
    var pkg = null;
    for (var i = 0; i < assets.length; i++) {
        var name = (assets[i].name || "").toLowerCase();
        if (name.endsWith(".zip") && name.indexOf("owlock") !== -1) {
            pkg = assets[i];
            break;
        }
    }
    if (!pkg) {
        for (var j = 0; j < assets.length; j++) {
            if ((assets[j].name || "").toLowerCase().endsWith(".zip")) {
                pkg = assets[j];
                break;
            }
        }
    }
    if (!pkg) {
        throw new Error("No .zip release asset found");
    }
    var checksumAsset = null;
    var exactShaName = ((pkg.name || "") + ".sha256").toLowerCase();
    for (var k = 0; k < assets.length; k++) {
        if ((assets[k].name || "").toLowerCase() === exactShaName) {
            checksumAsset = assets[k];
            break;
        }
    }
    if (!checksumAsset) {
        for (var m = 0; m < assets.length; m++) {
            var cname = (assets[m].name || "").toLowerCase();
            if (cname.endsWith(".sha256") || cname.endsWith(".sha256sum") || cname.indexOf("checksum") !== -1) {
                checksumAsset = assets[m];
                break;
            }
        }
    }
    var digest = (pkg.digest || "").trim();
    if (digest.toLowerCase().indexOf("sha256:") === 0) {
        digest = digest.slice(7).trim();
    }
    var checksumName = checksumAsset ? (checksumAsset.name || "") : "";
    var checksumUrl = checksumAsset ? (checksumAsset.browser_download_url || "") : "";
    return [tag, pkg.name || "", pkg.browser_download_url || "", digest, checksumName, checksumUrl].join("\n");
}
JXA
)

TAG="$(printf '%s\n' "$PARSED" | sed -n '1p')"
ASSET_NAME="$(printf '%s\n' "$PARSED" | sed -n '2p')"
DOWNLOAD_URL="$(printf '%s\n' "$PARSED" | sed -n '3p')"
EXPECTED_SHA="$(printf '%s\n' "$PARSED" | sed -n '4p')"
CHECKSUM_NAME="$(printf '%s\n' "$PARSED" | sed -n '5p')"
CHECKSUM_URL="$(printf '%s\n' "$PARSED" | sed -n '6p')"

parse_sha256_file() {
    local sha_file="$1"
    local target_name="$2"
    local line hash rest file_base
    local single_hash=""
    local valid_lines=0
    local re_std='^([0-9a-fA-F]{64})([[:space:]]+(.*))?$'
    local re_bsd='^SHA256[[:space:]]*\((.+)\)[[:space:]]*=[[:space:]]*([0-9a-fA-F]{64})$'

    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line%$'\r'}"
        line="${line#"${line%%[![:space:]]*}"}"
        line="${line%"${line##*[![:space:]]}"}"
        [[ -n "$line" ]] || continue

        if [[ "$line" =~ $re_std ]]; then
            hash="${match[1]}"
            rest="${match[3]:-}"
            rest="${rest#"${rest%%[![:space:]]*}"}"
            rest="${rest#\*}"
            (( valid_lines += 1 ))
            if [[ -n "$rest" ]]; then
                file_base="${rest:t}"
                if [[ "$rest" == "$target_name" || "$file_base" == "$target_name" ]]; then
                    printf '%s\n' "$hash"
                    return 0
                fi
            else
                single_hash="$hash"
            fi
        elif [[ "$line" =~ $re_bsd ]]; then
            rest="${match[1]}"
            hash="${match[2]}"
            (( valid_lines += 1 ))
            file_base="${rest:t}"
            if [[ "$rest" == "$target_name" || "$file_base" == "$target_name" ]]; then
                printf '%s\n' "$hash"
                return 0
            fi
        fi
    done < "$sha_file"

    if (( valid_lines == 1 )) && [[ -n "$single_hash" ]]; then
        printf '%s\n' "$single_hash"
        return 0
    fi
    return 1
}

echo ">>> 发现版本：$TAG（$ASSET_NAME），开始下载..."
PKG_PATH="$TMP_DIR/$ASSET_NAME"
curl -fL --progress-bar "$DOWNLOAD_URL" -o "$PKG_PATH"

if [[ -n "$EXPECTED_SHA" ]]; then
    if [[ ! "$EXPECTED_SHA" =~ ^[0-9a-fA-F]{64}$ ]]; then
        echo "❌ Release 提供的 SHA-256 摘要格式无效，已中止安装。"
        exit 1
    fi
elif [[ -n "$CHECKSUM_NAME" || -n "$CHECKSUM_URL" ]]; then
    if [[ -z "$CHECKSUM_URL" ]]; then
        echo "❌ Release 校验文件（$CHECKSUM_NAME）缺少下载地址，已中止安装。"
        exit 1
    fi
    echo ">>> 正在下载 SHA-256 校验文件（$CHECKSUM_NAME）..."
    CHECKSUM_FILE="$TMP_DIR/release.sha256"
    if ! curl -fsSL -H "User-Agent: Owlock-Installer" "$CHECKSUM_URL" -o "$CHECKSUM_FILE"; then
        echo "❌ 下载 SHA-256 校验文件失败（$CHECKSUM_NAME），已中止安装。"
        exit 1
    fi
    if ! EXPECTED_SHA="$(parse_sha256_file "$CHECKSUM_FILE" "$ASSET_NAME")" || [[ -z "$EXPECTED_SHA" ]]; then
        echo "❌ 无法从校验文件（$CHECKSUM_NAME）解析 $ASSET_NAME 的 SHA-256，已中止安装。"
        exit 1
    fi
fi

if [[ -n "$EXPECTED_SHA" ]]; then
    ACTUAL_SHA="$(/usr/bin/shasum -a 256 "$PKG_PATH" | awk '{print $1}')"
    if [[ "${ACTUAL_SHA:l}" != "${EXPECTED_SHA:l}" ]]; then
        echo "❌ SHA-256 校验失败，已中止安装。"
        exit 1
    fi
    echo ">>> SHA-256 校验通过。"
else
    echo "❌ 该 Release 未提供 SHA-256 校验摘要或 .sha256 资产，为保证安全已中止安装。"
    exit 1
fi

EXTRACT_DIR="$TMP_DIR/extracted"
mkdir -p "$EXTRACT_DIR"
/usr/bin/ditto -xk "$PKG_PATH" "$EXTRACT_DIR"

STAGED_APP="$(find "$EXTRACT_DIR" -maxdepth 3 -name 'Owlock.app' -type d -print -quit)"
if [[ -z "$STAGED_APP" || ! -d "$STAGED_APP" ]]; then
    echo "❌ 解压后未找到 Owlock.app。"
    exit 1
fi

find_trusted_signer_sha1() {
    local kc="$1"
    /usr/bin/security find-identity -v -p codesigning "$kc" 2>/dev/null \
        | grep "\"$SIGNER_NAME\"" \
        | awk '{print $2}' \
        | head -n 1 || true
}

SIGNER_SHA1=""
SIGNER_KC_ARG=()

# 1. 优先复用独立签名钥匙串（零 codesign 密码弹窗）
if [[ -f "$SIGNER_KEYCHAIN" && -f "$SIGNER_KC_PASS_FILE" ]]; then
    EXISTING_PASS="$(cat "$SIGNER_KC_PASS_FILE" | tr -d '\r\n')"
    if [[ -n "$EXISTING_PASS" ]] && /usr/bin/security unlock-keychain -p "$EXISTING_PASS" "$SIGNER_KEYCHAIN" >/dev/null 2>&1; then
        SIGNER_SHA1="$(find_trusted_signer_sha1 "$SIGNER_KEYCHAIN" || true)"
        if [[ -n "$SIGNER_SHA1" ]]; then
            SIGNER_KC_ARG=(--keychain "$SIGNER_KEYCHAIN")
        fi
    fi
fi

# 2. 若未存在独立签名钥匙串，创建专属签名钥匙串并自动配置 set-key-partition-list，彻底免除 codesign 密码弹窗
if [[ -z "$SIGNER_SHA1" ]]; then
    echo ">>> 首次安装：正在独立签名钥匙串中创建并信任本机 20 年固定证书（$SIGNER_NAME）..."
    mkdir -p "$SIGNER_DIR"
    chmod 700 "$SIGNER_DIR"
    rm -f "$SIGNER_KEYCHAIN" "$SIGNER_KC_PASS_FILE"

    KC_PASS="$(/usr/bin/uuidgen | tr -d '-')"
    printf '%s' "$KC_PASS" > "$SIGNER_KC_PASS_FILE"
    chmod 600 "$SIGNER_KC_PASS_FILE"

    /usr/bin/security create-keychain -p "$KC_PASS" "$SIGNER_KEYCHAIN"
    /usr/bin/security set-keychain-settings "$SIGNER_KEYCHAIN"
    /usr/bin/security unlock-keychain -p "$KC_PASS" "$SIGNER_KEYCHAIN"

    cat > "$TMP_DIR/openssl.cnf" <<EOF
[ req ]
default_bits       = 2048
distinguished_name = req_dn
x509_extensions    = v3_codesign
prompt             = no

[ req_dn ]
CN = $SIGNER_NAME
O  = Owlock Local Signing

[ v3_codesign ]
basicConstraints       = critical, CA:FALSE
keyUsage               = critical, digitalSignature
extendedKeyUsage       = critical, codeSigning
subjectKeyIdentifier   = hash
authorityKeyIdentifier = keyid:always
EOF

    /usr/bin/openssl req -x509 -newkey rsa:2048 -nodes \
        -keyout "$TMP_DIR/OwlockLocalSigner.key" \
        -out "$TMP_DIR/OwlockLocalSigner.crt" \
        -days 7300 \
        -config "$TMP_DIR/openssl.cnf" >/dev/null 2>&1

    P12_PASS="$(/usr/bin/uuidgen | tr -d '-')"
    /usr/bin/openssl pkcs12 -export \
        -inkey "$TMP_DIR/OwlockLocalSigner.key" \
        -in "$TMP_DIR/OwlockLocalSigner.crt" \
        -out "$TMP_DIR/OwlockLocalSigner.p12" \
        -name "$SIGNER_NAME" \
        -passout "pass:$P12_PASS" >/dev/null 2>&1

    /usr/bin/security import "$TMP_DIR/OwlockLocalSigner.p12" \
        -k "$SIGNER_KEYCHAIN" \
        -P "$P12_PASS" \
        -T /usr/bin/codesign \
        -T /usr/bin/security >/dev/null

    /usr/bin/security set-key-partition-list \
        -S apple-tool:,apple:,codesign: \
        -s \
        -k "$KC_PASS" \
        "$SIGNER_KEYCHAIN" >/dev/null

    echo ">>> 仅首次需要一次管理员授权以将本机证书设为系统信任（后续历次更新全程 0 弹窗、免重设权限）："
    if [[ -r /dev/tty ]]; then
        sudo /usr/bin/security add-trusted-cert -d -r trustRoot -p codeSign \
            -k /Library/Keychains/System.keychain "$TMP_DIR/OwlockLocalSigner.crt" </dev/tty
    else
        sudo /usr/bin/security add-trusted-cert -d -r trustRoot -p codeSign \
            -k /Library/Keychains/System.keychain "$TMP_DIR/OwlockLocalSigner.crt"
    fi

    SIGNER_SHA1="$(find_trusted_signer_sha1 "$SIGNER_KEYCHAIN" || true)"
    if [[ -z "$SIGNER_SHA1" ]]; then
        rm -f "$SIGNER_KEYCHAIN" "$SIGNER_KC_PASS_FILE"
        echo "❌ 本机签名证书未能生效，请重试。"
        exit 1
    fi
    SIGNER_KC_ARG=(--keychain "$SIGNER_KEYCHAIN")
fi

echo ">>> 正在去隔离属性并使用本机固定证书签名..."
/usr/bin/xattr -cr "$STAGED_APP" || true

ENT_FILE="$TMP_DIR/entitlements.plist"
if ! /usr/bin/codesign -d --entitlements - --xml "$STAGED_APP" > "$ENT_FILE" 2>/dev/null || ! grep -q "<plist" "$ENT_FILE"; then
    cat > "$ENT_FILE" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>com.apple.security.app-sandbox</key>
    <false/>
</dict>
</plist>
EOF
fi

# 签名瞬间再次确保独立签名钥匙串处于解锁状态，避免授权等待或系统自动锁定导致 codesign 找不到私钥
if [[ -f "$SIGNER_KEYCHAIN" && -f "$SIGNER_KC_PASS_FILE" ]]; then
    UNLOCK_PASS="$(tr -d '\r\n' < "$SIGNER_KC_PASS_FILE")"
    if [[ -n "$UNLOCK_PASS" ]]; then
        /usr/bin/security unlock-keychain -p "$UNLOCK_PASS" "$SIGNER_KEYCHAIN" >/dev/null 2>&1 || true
    fi
fi

add_signer_keychain_to_search_list "$SIGNER_KEYCHAIN"
if ! /usr/bin/codesign --force --deep --options runtime --timestamp=none \
    --entitlements "$ENT_FILE" \
    "${SIGNER_KC_ARG[@]}" \
    --sign "$SIGNER_SHA1" \
    "$STAGED_APP"; then
    echo ">>> 按 SHA-1 签名失败，尝试按证书名称（$SIGNER_NAME）重试..."
    /usr/bin/codesign --force --deep --options runtime --timestamp=none \
        --entitlements "$ENT_FILE" \
        "${SIGNER_KC_ARG[@]}" \
        --sign "$SIGNER_NAME" \
        "$STAGED_APP"
fi
restore_keychain_search_list
/usr/bin/codesign --verify --deep --strict "$STAGED_APP"

echo ">>> 正在安装到 $TARGET_APP ..."
pkill -x Owlock >/dev/null 2>&1 || true
sleep 0.5

BACKUP_APP="${TARGET_APP}.owlock-backup"
CUR_UID="$(id -u)"
CUR_GID="$(id -g)"

install_app_bundle() {
    local use_sudo="$1"
    local run_prefix=()
    [[ "$use_sudo" == "1" ]] && run_prefix=(sudo)

    "${run_prefix[@]}" rm -rf "$BACKUP_APP"
    if [[ -e "$TARGET_APP" ]]; then
        "${run_prefix[@]}" mv "$TARGET_APP" "$BACKUP_APP"
    fi

    if "${run_prefix[@]}" mv "$STAGED_APP" "$TARGET_APP" || "${run_prefix[@]}" /usr/bin/ditto "$STAGED_APP" "$TARGET_APP"; then
        [[ "$use_sudo" == "1" ]] && sudo chown -R "${CUR_UID}:${CUR_GID}" "$TARGET_APP"
        "${run_prefix[@]}" rm -rf "$BACKUP_APP"
    else
        [[ -e "$BACKUP_APP" ]] && "${run_prefix[@]}" mv "$BACKUP_APP" "$TARGET_APP"
        echo "❌ 安装失败，已恢复原版本。"
        exit 1
    fi
}

if [[ -w "/Applications" ]] && { [[ ! -e "$TARGET_APP" ]] || [[ -w "$TARGET_APP" ]]; }; then
    install_app_bundle 0
else
    echo ">>> 替换 $TARGET_APP 需要管理员权限："
    if [[ -r /dev/tty ]]; then
        install_app_bundle 1 </dev/tty
    else
        install_app_bundle 1
    fi
fi

echo ">>> 安装完成！正在启动 Owlock $TAG ..."
/usr/bin/open -n "$TARGET_APP"
echo "✅ Owlock $TAG 已安装并启动。以后在设置页点击「检查更新 → 立即更新」即可一键升级且保留全部权限与设置。"
