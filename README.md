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
  <a href="https://github.com/hurbai/Owlock/actions/workflows/ci.yml"><img src="https://github.com/hurbai/Owlock/actions/workflows/ci.yml/badge.svg" alt="CI" /></a>
</p>

<p align="center">
  <strong>简体中文</strong> ·
  <a href="README_EN.md">English</a> ·
  <a href="CHANGELOG.md">更新日志 (Changelog)</a> ·
  <a href="CONTRIBUTING.md">贡献指南 (Contributing)</a> ·
  <a href="LICENSE">MIT 协议</a>
</p>

---

## 核心特性

- **免手机端 App · 多钥匙近场感应与硬件识别**：仅需 Mac 端即可直接绑定身边的 iPhone、Apple Watch 或备用手机（最多 3 把钥匙，任意一台在附近即免锁可解，全部离开才自动锁屏）。内置 GATT `0x180A / 0x2A24` 硬件型号探测与全平台 SF Symbols 图标映射，可精准识别自定义命名的苹果与蓝牙设备，并提供两段式设备筛选胶囊（`手机/手表` | `全部`）。
- **靠近自动亮屏 & 触碰秒解**：
  - **靠近自动解锁**：离开后走回桌边无需碰键鼠，自动点亮屏幕并在 ~1.0 秒内进桌面（支持外接显示器深度休眠真亮屏握手检测、走近趋势快测、Intel 机型解锁时序自适应，以及**无人操作临界防循环保护**）。
  - **触碰键/鼠解锁**：内核 `IOHIDSystem` 硬件级活动感知 + `AXSecureTextField` 焦点探测 + 60Hz 帧同步零丢字输入，兼容 Fliqlo 等第三方屏保并优化屏保唤醒时序。
  - **精细距离控制**：整数 dBm 滑块（出厂默认解锁 `-64 dBm` / 锁屏 `-74 dBm`）、窄间距（`< 6 dB`）防抖一键拉开提醒、引导式距离校准与 60 秒实时信号曲线。
- **智能防误锁与离开策略**：
  - 支持 **看剧/开会防误锁**（检测系统防息屏断言）、**播放声音防误锁**（CoreAudio 输出检测）、**夜间免亮屏时段**（默认 `23:00–08:00`，可按需开启与调整）、**严格手动锁屏**（手动锁屏后需亲手输密码恢复）以及 **暂停直到下次锁屏**。
  - 离开动作支持 **仅锁屏 / 锁屏并熄屏 / 启动屏保**，可选离开自动暂停媒体播放，并支持在离开锁屏与解锁回来时自动触发 macOS **快捷指令（Shortcuts）**。
- **同桌多 Mac 局域网协作（可选，默认关闭）**：按需开启后通过纯本地 Bonjour（`_owlock._tcp`）实现同局域网多机钥匙冲突提醒与同桌蓝牙信号共享，支持 RSSI 近距主控选举、本地 BLE 主动让渡、弱信号接力与 `ping`/`pong` 心跳保活，彻底消除多台 Mac 争抢同一把蓝牙钥匙。
- **可观测与多语言自诊断**：支持面板内查看结构化多语言运行日志（`mac_events.jsonl` / `mac_events.log`，切换简/繁/英实时翻译）、本地解锁次数统计，以及辅助功能/蓝牙权限失效主动系统通知。
- **终端 `sudo` 近场授权（可选）**：基于 macOS 原生 `/etc/pam.d/sudo_local` + 源码现场编译的通用双架构（`arm64` / `x86_64`）`pam_owlock.so`，设备在附近时终端 `sudo` 秒过，不在附近自动退回密码输入。
- **原生免重设一键更新**：内置 GitHub Releases 检查与下载更新（手动检查自动穿透 CDN/代理缓存，下载后严格执行 SHA-256 校验，自动检查可随时关闭），更新前使用本机 20 年自签名证书（`Owlock Local Signer`）重签并原子替换重启，无需付费 Apple 开发者账号即可保留辅助功能、蓝牙与钥匙串密码。
- **离线隐私安全**：除用户可控的 GitHub Releases 检查更新（可随时关闭）及默认关闭、仅限本地局域网直连的 Bonjour mDNS/TCP 多机协作（不经任何外部服务器）外，无任何外网请求与遥测；登录密码仅加密保存在本机 macOS 系统钥匙串（Keychain）中。

---

## 项目结构

```text
Owlock/
├── LICENSE                            # MIT 开源协议
├── CHANGELOG.md                       # 版本演进与更新日志
├── CONTRIBUTING.md                    # 构建、签名、PAM 调试与贡献指南
├── README.md                          # 项目说明文档（简体中文）
├── README_EN.md                       # Project documentation (English)
├── project.yml                        # XcodeGen 工程配置
├── .github/
│   ├── ISSUE_TEMPLATE/
│   │   ├── bug_report.md              # Bug 反馈模板
│   │   └── feature_request.md         # 功能建议模板
│   └── workflows/
│       └── ci.yml                     # macOS 自动化构建、单元测试与静态校验 CI
├── assets/
│   ├── OwlockIcon.svg                 # 应用矢量 Logo 原图
│   ├── VolumeIcon.icns                # DMG 预裁切圆角卷标图标
│   ├── dmg-background.png             # DMG 拖拽安装窗口背景图（@1x）
│   └── dmg-background@2x.png          # DMG 拖拽安装窗口背景图（Retina @2x）
├── OwlockMac/                         # macOS 菜单栏应用 (com.hurbai.owlock.mac)
│   ├── Assets.xcassets/               # HIG 圆角应用图标与双态菜单栏猫头鹰图标
│   ├── Resources/                     # 标准 .lproj 多语言资源包（Localizable + InfoPlist）
│   │   ├── en.lproj/                  # English 本地化字符串
│   │   ├── zh-Hans.lproj/             # 简体中文本地化字符串
│   │   └── zh-Hant.lproj/             # 繁體中文本地化字符串
│   ├── Info.plist                     # 应用配置、Bonjour 服务声明与隐私权限文案
│   ├── OwlockMac.entitlements         # 应用权限配置
│   ├── App/                           # 应用入口与控制器编排层
│   │   ├── OwlockMacApp.swift         # 居中毛玻璃浮窗与双态猫头鹰菜单栏图标
│   │   ├── MacAppController.swift     # 多钥匙核心状态机与系统协作调度
│   │   ├── MacAppController+Proximity.swift   # 走近解锁、离开锁屏与临界防循环判定
│   │   ├── MacAppController+LanRelay.swift    # 同桌多机冲突提醒、信号共享与 BLE 让渡仲裁
│   │   ├── MacAppController+Calibration.swift # 引导式距离校准、sudo PAM 与统计扩展
│   │   └── MacL10n.swift              # 三语 .lproj 加载器与外观主题配置
│   ├── Core/                          # 纯业务逻辑、默认值与持久化模型层
│   │   ├── OwlockDefaults.swift       # 全应用偏好键与出厂默认值单一真相来源
│   │   ├── OwlockDistance.swift       # 蓝牙 RSSI 距离换算与快攻慢放中值滤波器
│   │   ├── Models.swift               # 设备、离开动作、解锁统计与免亮屏时段模型
│   │   ├── ProximityPolicy.swift      # 深度离开滞回、窄间距拉开与校准策略纯逻辑
│   │   ├── DeviceClassifier.swift     # 手机/手表筛选规则与全平台硬件 SF Symbols 图标映射
│   │   └── EventLogStore.swift        # 结构化多语言日志（.jsonl / .log）存储与轮转
│   ├── Engine/                        # 硬件感知、局域网协作与解锁执行引擎
│   │   ├── SingleModeBLEScanner.swift # CoreBluetooth 多外设 readRSSI 测距与 GATT 型号探测
│   │   ├── MacLanCoordinator.swift    # 本地 Bonjour (_owlock._tcp) 冲突检测与信号中继
│   │   ├── MacScreenMonitor.swift     # 锁屏/屏保监测与 IOHIDSystem 硬件级键鼠感知
│   │   └── MacUnlocker.swift          # 帧同步解锁执行器、离开动作与外接屏唤醒检测
│   ├── System/                        # 系统集成、钥匙串、签名与更新基础设施
│   │   ├── MacUpdateManager.swift     # GitHub Releases 更新检查与 SHA-256 校验状态机
│   │   ├── LocalCodeSigner.swift      # 本机 20 年固定证书与独立签名钥匙串管理
│   │   ├── AppBundleInstaller.swift   # .zip/.dmg 解压、首次转正引导与原子替换重启
│   │   ├── SubprocessRunner.swift     # 并发双管道无死锁子进程执行封装
│   │   ├── KeychainHelper.swift       # macOS 严格 ACL 钥匙串读写与更新交接封装
│   │   ├── SudoAuthServer.swift       # 本地 0600 权限 Unix Socket 服务端
│   │   ├── MacSystemGuard.swift       # 防息屏断言、CoreAudio 音频检测、媒体暂停与快捷指令
│   │   └── MacPermissionNotifier.swift # 辅助功能与蓝牙权限失效主动系统通知
│   └── UI/                            # 316pt SwiftUI 面板视图层
│       ├── MenuBarView.swift          # 主面板壳层与页面路由
│       ├── DeviceCardView.swift       # 多钥匙列表、两段式设备筛选与 60 秒信号曲线
│       ├── ProximityCardView.swift    # 整数 dBm 滑块、窄间距提醒与距离校准卡片
│       ├── PasswordCardView.swift     # 开机密码管理与辅助功能引导卡片
│       ├── LanConflictBannerView.swift # 同桌多 Mac 冲突提醒与一键开启共享横幅
│       ├── SettingsPageView.swift     # 内联设置页（离开策略、防误锁、多机协作、PAM 与更新）
│       ├── LogsPageView.swift         # 内联结构化多语言运行日志查看器
│       └── MenuBarComponents.swift    # 通用 UI 组件与暗色主题色板
├── OwlockMacTests/                    # 核心策略、设备分类、滤波、日志与版本比较单元测试
│   ├── CoreLogicTests.swift           # 距离换算、RSSI 滤波、接近策略与夜间免亮屏测试
│   ├── DeviceClassifierTests.swift    # Apple Silicon 型号、三语设备筛选与图标映射测试
│   ├── CoordinationAndUpdateTests.swift # LAN 蓝牙仲裁、设备指纹、SemVer 与 SHA-256 解析测试
│   └── LocalizationLogAndSubprocessTests.swift # 模板渲染、JSONL 日志与双管道子进程测试
├── OwlockPAM/
│   └── pam_owlock.c                   # macOS 终端 sudo 原生 PAM 模块源码（安装时现场编译）
└── scripts/
    ├── install_owlock.sh              # 一键下载最新 Release、SHA-256 校验并用本机固定证书签名安装
    ├── package_release.sh             # 一键构建通用双架构 .dmg 安装镜像、.zip 压缩包与 SHA-256 校验文件
    ├── install_sudo_pam.sh            # 自动编译 pam_owlock.c 并安装终端 sudo PAM 模块
    ├── uninstall_sudo_pam.sh          # 一键卸载终端 sudo PAM 模块
    ├── cleanup_owlock.sh              # 清理运行日志、临时 Socket 与 PAM（保留签名钥匙串与 App 本体）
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

也可以直接打开 `Owlock.xcodeproj`，选择 Scheme `OwlockMac` 编译，并将生成的 `Owlock.app` 放入 `/Applications/Owlock.app` 启动。如需打包用于发布到 GitHub Releases 的通用双架构 `.dmg` 拖拽安装镜像、`.zip` 压缩包与 `.sha256` 校验文件，直接运行 `./scripts/package_release.sh`（产物输出至 `dist/` 目录）。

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

仓库不提交预编译二进制文件。`.dmg` 安装包内的 `Owlock.app/Contents/Resources/` 已随应用内置 `scripts/install_sudo_pam.sh`、`scripts/uninstall_sudo_pam.sh` 与 [`OwlockPAM/pam_owlock.c`](OwlockPAM/pam_owlock.c)，无需克隆仓库即可在 Owlock 设置页直接复制安装命令运行（或手动执行下方对应命令）。安装脚本会自动调用本机 `clang`（如未安装会提示运行 `xcode-select --install`），现场编译通用双架构（`arm64` + `x86_64`）`pam_owlock.so` 并安装至 `/usr/local/lib/pam/pam_owlock.so` 与 `/etc/pam.d/sudo_local`：

```bash
# 直接安装的 .dmg 用户（无需克隆仓库）
sudo zsh /Applications/Owlock.app/Contents/Resources/scripts/install_sudo_pam.sh

# 从源码仓库运行
sudo ./scripts/install_sudo_pam.sh
```

---

## 安全模型与常见问题 (FAQ)

### 1. 为什么首次打开 `.dmg` 会提示创建并信任本机 `Owlock Local Signer` 证书？
个人开源项目未购买每年 $99 的 Apple Developer 开发者账号。若直接采用临时 ad-hoc 签名，每次升级版本后应用签名都会变更，macOS 会因此清空「辅助功能」与「蓝牙」授权。首次打开时在独立的本机签名钥匙串（`~/Library/Application Support/Owlock/signer.keychain-db`）中创建仅属于你本机的 20 年自签证书 `Owlock Local Signer`，并在当前用户的系统信任设置中将其设为代码签名信任根（`trustRoot` / `codeSign`），可让后续应用内一键更新始终保持同一代码签名身份，持久保留辅助功能与蓝牙权限。请注意：该设计属于无付费开发者账号时的工程权衡，本机将新增一个自签代码签名信任根；如需彻底移除该证书与信任记录，随时运行 `./scripts/uninstall_all.sh` 即可一键清理。

### 2. 开机密码存在哪？安全吗？
开机密码仅通过系统 API 加密存放在本机 **macOS 系统登录钥匙串（Keychain）** 中，并绑定严格访问控制列表（ACL，仅允许 Owlock 自身访问）。密码**绝不写入磁盘文件、绝不输出到任何运行日志**；即便启用了可选的「同桌多 Mac 局域网信号共享」（默认关闭，建议仅在受信任的私有局域网开启），局域网内也只交换蓝牙信号强度与设备标识，**永不传输密码**，且靠近自动亮屏解锁与终端 `sudo` 授权均仅信任本机真实蓝牙测距（`sudo` 还要求桌面处于已解锁状态，且 PAM 模块会校验对端同 UID 及受信任的代码签名链 `identifier "com.hurbai.owlock.mac" and anchor trusted`；请注意在无付费 Apple 开发者账号的自签模式下，本机签名口令仍属当前用户可读，若需防御同用户恶意软件提权，建议关闭终端免密 `sudo`）。

### 3. 为什么无开发者账号时更新版本后首次解锁前需在桌面点一次「始终允许」？
在没有付费 Apple 开发者账号的环境下，macOS 的 `securityd` 安全机制会在应用二进制更新后要求用户在桌面显式确认一次严格钥匙串项的访问权限。你在桌面点击一次 **「始终允许」** 后，Owlock 会自动完成新版本的严格归属交接，之后在锁屏状态下自动解锁全程零弹窗、无需再次确认。

### 4. 如何 100% 无残留彻底卸载？
在终端运行完整卸载脚本即可一键清除应用本体、钥匙串密码、本机 `Owlock Local Signer` 证书与信任记录、偏好设置、TCC 隐私权限、`sudo` PAM 模块及所有缓存日志：

```bash
# 本地仓库运行
./scripts/uninstall_all.sh

# 或无需克隆仓库直接在线执行
zsh -c "$(curl -fsSL https://raw.githubusercontent.com/hurbai/Owlock/main/scripts/uninstall_all.sh)"
```

> **提示**：如果你只想清理运行日志、临时 Socket 和 `sudo` PAM 模块，但希望**保留**本机 `Owlock Local Signer` 签名证书与 `/Applications/Owlock.app` 本体，请使用 `./scripts/cleanup_owlock.sh`。

---

## 无残留卸载

如需彻底移除 Owlock 及其钥匙串密码、本机签名证书、偏好设置、日志缓存与 `sudo` PAM 模块，执行：
```bash
./scripts/uninstall_all.sh
```

---

## 更新日志与参与贡献

- 查看完整版本演进：[CHANGELOG.md](CHANGELOG.md)
- 提交 Bug、功能建议或参与代码贡献：[CONTRIBUTING.md](CONTRIBUTING.md)

## 开源协议

本项目基于 [MIT License](LICENSE) 开源。
