<p align="center">
  <img src="assets/OwlockIcon.svg" width="96" height="96" alt="Owlock Logo" />
</p>

<h1 align="center">Owlock</h1>

<p align="center">
  <strong>macOS 原生蓝牙无感解锁与离开自动锁屏工具（免安装手机端 App）</strong><br/>
  100% 本地离线运行 · 支持多设备多钥匙（iPhone / Apple Watch） · 支持防误锁策略、快捷指令联动与终端 <code>sudo</code> 无感授权
</p>

<p align="center">
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-MIT-blue.svg" alt="License: MIT" /></a>
  <img src="https://img.shields.io/badge/Platform-macOS%2014%2B-black.svg" alt="Platform: macOS 14+" />
  <img src="https://img.shields.io/badge/Swift-Native-orange.svg" alt="Swift Native" />
</p>

<p align="center">
  <a href="CHANGELOG.md">更新日志 (Changelog)</a> ·
  <a href="CONTRIBUTING.md">贡献指南 (Contributing)</a> ·
  <a href="LICENSE">MIT 协议</a>
</p>

---

## 核心特性

- **免手机端 App · 多钥匙近场感应**：仅需 Mac 端即可直接绑定身边的 iPhone、Apple Watch 或备用手机（最多 3 把钥匙，任意一台在附近即免锁可解，全部离开才自动锁屏），结合协议感知过滤精准识别随身设备。
- **靠近自动亮屏 & 触碰秒解**：
  - **靠近自动解锁**：离开后走回桌边无需碰键鼠，自动点亮屏幕并在 ~1.0 秒内进桌面（支持外接显示器深度休眠真亮屏握手检测与走近趋势快测）。
  - **触碰键/鼠解锁**：内核 `IOHIDSystem` 硬件级活动感知 + `AXSecureTextField` 焦点探测 + 60Hz 帧同步零丢字输入，兼容 Fliqlo 等第三方屏保并优化屏保唤醒时序。
- **智能防误锁与离开策略**：
  - 支持 **看剧/开会防误锁**（检测系统防息屏断言）、**播放声音防误锁**（CoreAudio 输出检测）、**夜间免亮屏时段**、**严格手动锁屏**（手动锁屏后需亲手输密码恢复）以及 **暂停直到下次锁屏**。
  - 离开动作支持 **仅锁屏 / 锁屏并熄屏 / 启动屏保**，可选离开自动暂停媒体播放，并支持在离开锁屏与解锁回来时自动触发 macOS **快捷指令（Shortcuts）**。
- **可观测与自诊断**：支持面板内查看运行日志、本地解锁次数统计，以及辅助功能/蓝牙权限失效主动系统通知。
- **终端 `sudo` 近场授权（可选）**：基于 macOS 原生 `/etc/pam.d/sudo_local` + 源码现场编译的通用双架构（`arm64` / `x86_64`）`pam_owlock.so`，设备在附近时终端 `sudo` 秒过，不在附近自动退回密码输入。
- **原生免重设一键更新**：内置 GitHub Releases 检查与下载更新（每天最多静默检查一次，也可随时关闭保持纯离线），更新前自动使用本机 20 年自签名证书（`Owlock Local Signer`）重签并原子替换重启，无需付费 Apple 开发者账号即可保留辅助功能、蓝牙与钥匙串密码。
- **离线隐私安全**：除检查更新外无任何联网请求，登录密码仅加密保存在本机 macOS 系统钥匙串（Keychain）中。

---

## 项目结构

```text
Owlock/
├── LICENSE                            # MIT 开源协议
├── CHANGELOG.md                       # 版本演进与更新日志
├── CONTRIBUTING.md                    # 构建、签名、PAM 调试与贡献指南
├── README.md                          # 项目说明文档
├── project.yml                        # XcodeGen 工程配置
├── .github/
│   └── ISSUE_TEMPLATE/
│       ├── bug_report.md              # Bug 反馈模板
│       └── feature_request.md         # 功能建议模板
├── assets/
│   └── OwlockIcon.svg                 # 应用矢量 Logo 原图
├── OwlockMac/                         # macOS 菜单栏应用 (com.hurbai.owlock.mac)
│   ├── Assets.xcassets/               # 应用图标与双态菜单栏图标资源
│   ├── OwlockMac.entitlements         # 应用权限配置
│   ├── OwlockMacApp.swift             # 居中毛玻璃浮窗与双态猫头鹰菜单栏图标
│   ├── MacAppController.swift         # 多钥匙状态机、自动解锁/锁屏与 sudo 核心调度
│   ├── MacAppController+Support.swift # 距离校准、日志管理、开机自启、快捷指令与统计扩展
│   ├── SingleModeBLEScanner.swift     # CoreBluetooth 多外设主动 readRSSI 测距与协议过滤
│   ├── MacScreenMonitor.swift         # 锁屏/屏保监测与 IOHIDSystem 硬件级键鼠感知
│   ├── MacSystemGuard.swift           # 防息屏断言、CoreAudio 音频检测、媒体暂停、通知与诊断导出
│   ├── MacUnlocker.swift              # 帧同步解锁执行器、离开动作与外接屏唤醒检测
│   ├── MacUpdateManager.swift         # GitHub Releases 原生一键更新与本机固定自签名证书管理
│   ├── SudoAuthServer.swift           # 本地 0600 Unix Socket 服务端
│   ├── KeychainHelper.swift           # macOS 本地钥匙串封装
│   ├── OwlockDistance.swift           # 蓝牙 RSSI 距离换算与快攻慢放中值滤波器
│   ├── MacL10n.swift                  # 简/繁/英三语本地化与外观配置
│   ├── MenuBarView.swift              # 316pt 卡片式主面板与多钥匙状态视图
│   ├── MenuBarView+Settings.swift     # 内联设置页（离开策略、防误锁、快捷指令、PAM 与维护）
│   ├── MenuBarView+Logs.swift         # 内联运行日志查看器
│   └── MenuBarComponents.swift        # 菜单栏通用 UI 组件与卡片样式
├── OwlockPAM/
│   └── pam_owlock.c                   # macOS 终端 sudo 原生 PAM 模块源码（安装时现场编译）
└── scripts/
    ├── install_owlock.sh              # 一键下载最新 Release 并用本机固定证书签名安装
    ├── package_release.sh             # 一键构建 GitHub Release 压缩包与 SHA-256 校验文件
    ├── install_sudo_pam.sh            # 自动编译 pam_owlock.c 并安装终端 sudo PAM 模块
    ├── uninstall_sudo_pam.sh          # 一键卸载终端 sudo PAM 模块
    ├── cleanup_owlock.sh              # 清理后台配置、缓存与 PAM（保留 App 本体）
    └── uninstall_all.sh               # 彻底无残留卸载全部文件与系统配置
```

---

## 快速构建与使用

### 环境要求
- macOS 14.0+，Xcode 15+（推荐 Xcode 16+）

### 1. 直接安装（推荐）

**方式一：一行命令自动安装（推荐，免拦截且后续更新永久保留权限）**

从 [`hurbai/Owlock` Releases](https://github.com/hurbai/Owlock/releases) 自动下载最新版，并一次性在本机创建且信任 20 年固定代码签名证书（自动消除 Gatekeeper 拦截，后续在 App 设置页「立即更新」后无需重授辅助功能、蓝牙或重输钥匙串密码）：

```bash
zsh -c "$(curl -fsSL https://raw.githubusercontent.com/hurbai/Owlock/main/scripts/install_owlock.sh)"
```

**方式二：手动从 Releases 页面下载 `.dmg` 拖拽安装**

1. 打开 [`hurbai/Owlock` Releases](https://github.com/hurbai/Owlock/releases)，下载最新版的 **`Owlock-v*.dmg`**（**不是** `Source code`）。
2. 双击打开 `.dmg`，将 `Owlock.app` 拖入右侧 `Applications` 文件夹；首次打开前在终端执行一次解除隔离属性即可：
   ```bash
   xattr -cr /Applications/Owlock.app
   ```
3. 首次打开会引导一次性配置本机 20 年签名证书（验证一次系统密码）并秒级重启展开界面；随后授予的蓝牙、辅助功能与开机密码将在后续所有一键更新中持久保留、全程免弹窗。

### 2. 从源码构建（可选）

仓库默认采用本地 **ad-hoc 签名** 配置，无需 Apple Developer 账号即可开箱构建：

```bash
xcodebuild -project Owlock.xcodeproj -scheme OwlockMac -configuration Release clean build
```

也可以直接打开 `Owlock.xcodeproj`，选择 Scheme `OwlockMac` 编译，并将生成的 `Owlock.app` 放入 `/Applications/Owlock.app` 启动。如需打包用于发布到 GitHub Releases 的 `.zip` 与 `.sha256` 文件，直接运行 `./scripts/package_release.sh`。

> **可选签名配置**：如需在后续重编译时保持 macOS 钥匙串与辅助功能/蓝牙权限连续性，可在 Xcode 的 `Signing & Capabilities` 中选择你自己的 Apple Development Team，或通过命令行参数临时覆盖（不修改仓库文件）：
> ```bash
> xcodebuild -project Owlock.xcodeproj -scheme OwlockMac -configuration Release \
>   DEVELOPMENT_TEAM=<YOUR_TEAM_ID> CODE_SIGN_STYLE=Automatic CODE_SIGN_IDENTITY="Apple Development" build
> ```
> 更多开发与构建细节请参见 [CONTRIBUTING.md](CONTRIBUTING.md)。

### 3. 首次配置
1. 点击顶部菜单栏的猫头鹰图标：
   - 授予 **「辅助功能」** 与 **「蓝牙」** 权限；
   - 输入当前 Mac 登录密码（离线加密存于本机钥匙串，不会修改系统密码）；
   - 在附近蓝牙列表中点选你的 **iPhone** 或 **Apple Watch**（可点击「+ 添加备用钥匙」绑定最多 3 台随身设备）。

### 4. 可选：启用终端 `sudo` 近场免密

仓库不提交预编译二进制文件。执行下方脚本将自动调用本机 `clang`（如未安装会提示运行 `xcode-select --install`），从 [`OwlockPAM/pam_owlock.c`](OwlockPAM/pam_owlock.c) 现场编译通用双架构（`arm64` + `x86_64`）`pam_owlock.so` 并安装至 `/usr/local/lib/pam/pam_owlock.so` 与 `/etc/pam.d/sudo_local`：

```bash
sudo ./scripts/install_sudo_pam.sh
```

---

## 无残留卸载

如需彻底移除 Owlock 及其钥匙串密码、偏好设置、日志缓存与 `sudo` PAM 模块，执行：
```bash
./scripts/uninstall_all.sh
```

---

## 更新日志与参与贡献

- 查看完整版本演进：[CHANGELOG.md](CHANGELOG.md)
- 提交 Bug、功能建议或参与代码贡献：[CONTRIBUTING.md](CONTRIBUTING.md)

## 开源协议

本项目基于 [MIT License](LICENSE) 开源。
