# 贡献指南 / Contributing to Owlock

感谢你对 **Owlock** 的关注与贡献！本文档介绍本地编译、签名配置、PAM 模块构建、代码结构与 Pull Request 规范。

---

## 环境要求（Prerequisites）

- **操作系统**：macOS 14.0（Sonoma）或更高版本
- **开发工具**：Xcode 15+（推荐 Xcode 16+）及 Xcode Command Line Tools（用于 Swift 构建与 `clang` 编译 PAM 模块）
- **可选工具**：[XcodeGen](https://github.com/yonaskolb/XcodeGen)（仅在你修改了 `project.yml` 需要重新生成 `Owlock.xcodeproj` 时使用）

```bash
# 如尚未安装命令行工具（编译 PAM 模块需要 clang）
xcode-select --install

# 可选：安装 XcodeGen
brew install xcodegen
```

---

## 本地构建与签名（Build & Signing）

### 方式一：开箱即用的本地 Ad-hoc 构建（默认）

仓库默认未绑定任何个人 Apple Developer Team ID，拉取代码后可直接通过命令行完成 Release 构建：

```bash
xcodebuild -project Owlock.xcodeproj \
  -scheme OwlockMac \
  -configuration Release \
  clean build
```

也可以直接双击打开 `Owlock.xcodeproj`，选择 Scheme **`OwlockMac`** 运行（`⌘R`）或构建（`⌘B`）。

### 方式二：使用自己的 Apple Development Team 签名（推荐日常部署）

如果你希望在重新编译覆盖 `/Applications/Owlock.app` 后继续沿用系统已授予的 **辅助功能（Accessibility）**、**蓝牙** 及 **钥匙串（Keychain）** 权限，建议使用稳定的个人签名证书：

- **在 Xcode 中配置**：打开 `Owlock.xcodeproj` → 选中 `OwlockMac` Target → `Signing & Capabilities` → 勾选 `Automatically manage signing` 并选择你的 Team（**请勿将个人 Team ID 提交到 Git**）。
- **通过命令行参数临时覆盖（不改动任何仓库追踪文件）**：

```bash
xcodebuild -project Owlock.xcodeproj \
  -scheme OwlockMac \
  -configuration Release \
  DEVELOPMENT_TEAM=<YOUR_TEAM_ID> \
  CODE_SIGN_STYLE=Automatic \
  CODE_SIGN_IDENTITY="Apple Development" \
  build
```

> [!TIP]
> 如果你通过 `project.yml` 增删了源文件或修改了构建配置，请运行 `xcodegen generate` 同步更新 `Owlock.xcodeproj/project.pbxproj`。
>
> 将新构建的 `Owlock.app` 拷贝至 `/Applications/Owlock.app` 运行前，建议清理 `~/Library/Developer/Xcode/DerivedData/Owlock-*/Build/Products` 中的构建产物，避免系统同时唤起多个副本。

---

## 终端 `sudo` PAM 模块编译与调试

出于安全与跨平台透明性考虑，仓库**不提交**预编译的 `pam_owlock.so` 二进制文件，仅保留 C 源码 [`OwlockPAM/pam_owlock.c`](OwlockPAM/pam_owlock.c)。

执行安装脚本时会自动检查 `clang`，并在临时目录中将 `pam_owlock.c` 现场编译为通用双架构（`arm64` + `x86_64`）共享库，随后安装至 `/usr/local/lib/pam/pam_owlock.so` 并配置 `/etc/pam.d/sudo_local`：

```bash
sudo ./scripts/install_sudo_pam.sh
```

验证与卸载：

```bash
# 清除 sudo 缓存并测试近场免密授权
sudo -k && sudo echo Owlock_OK

# 卸载 PAM 模块与 sudo_local 配置
sudo ./scripts/uninstall_sudo_pam.sh
```

---

## 项目结构

```text
Owlock/
├── project.yml                        # XcodeGen 工程声明
├── Owlock.xcodeproj/                  # Xcode 工程文件
├── OwlockMac/                         # macOS 原生菜单栏应用（Swift / SwiftUI / CoreBluetooth / IOKit）
│   ├── Assets.xcassets/               # HIG 圆角应用图标与双态菜单栏猫头鹰图标
│   ├── Resources/                     # 标准 .lproj 多语言资源包
│   │   ├── en.lproj/                  # Localizable.strings + InfoPlist.strings (English)
│   │   ├── zh-Hans.lproj/             # Localizable.strings + InfoPlist.strings (简体中文)
│   │   └── zh-Hant.lproj/             # Localizable.strings + InfoPlist.strings (繁體中文)
│   ├── Info.plist                     # 应用配置、Bonjour 服务声明与隐私权限说明
│   ├── OwlockMac.entitlements         # 应用权限配置
│   ├── App/                           # 应用入口与控制器编排层
│   │   ├── OwlockMacApp.swift         # 应用入口、居中毛玻璃浮窗与菜单栏双态图标
│   │   ├── MacAppController.swift     # 多钥匙核心状态机与系统协作调度
│   │   ├── MacAppController+Proximity.swift   # 走近解锁、离开锁屏与防循环判定
│   │   ├── MacAppController+LanRelay.swift    # 局域网冲突检测、信号共享与 BLE 让渡仲裁
│   │   ├── MacAppController+Calibration.swift # 距离校准、sudo PAM 辅助与解锁统计
│   │   └── MacL10n.swift              # 三语 .lproj 加载器与外观主题配置
│   ├── Core/                          # 纯业务逻辑、默认值与持久化模型层
│   │   ├── OwlockDefaults.swift       # 全应用偏好存储键与出厂默认值单一真相来源
│   │   ├── OwlockDistance.swift       # RSSI 距离换算与中值滤波算法
│   │   ├── Models.swift               # 设备、离开动作、统计与夜间免亮屏模型
│   │   ├── ProximityPolicy.swift      # 深度离开滞回、窄间距推荐与校准策略
│   │   ├── DeviceClassifier.swift     # 随身设备筛选与硬件 SF Symbols 图标映射
│   │   └── EventLogStore.swift        # 结构化多语言日志（.jsonl / .log）存储与轮转
│   ├── Engine/                        # 硬件感知、局域网协作与解锁执行引擎
│   │   ├── SingleModeBLEScanner.swift # CoreBluetooth 扫描、GATT 型号探测与多外设 readRSSI
│   │   ├── MacLanCoordinator.swift    # 本地 Bonjour (_owlock._tcp) 多机发现与信号中继
│   │   ├── MacScreenMonitor.swift     # 锁屏/屏保监测与 IOHIDSystem 键鼠活动感知
│   │   └── MacUnlocker.swift          # 帧同步解锁执行、离开动作与外接屏唤醒握手
│   ├── System/                        # 系统集成、钥匙串、签名与更新基础设施
│   │   ├── MacUpdateManager.swift     # GitHub Releases 更新检查与 SHA-256 校验状态机
│   │   ├── LocalCodeSigner.swift      # 本机 20 年固定证书与独立签名钥匙串管理
│   │   ├── AppBundleInstaller.swift   # .zip/.dmg 解压、首次转正引导与原子替换重启
│   │   ├── SubprocessRunner.swift     # 并发双管道无死锁子进程执行封装
│   │   ├── KeychainHelper.swift       # macOS 严格 ACL 钥匙串读写封装
│   │   ├── SudoAuthServer.swift       # 本地 0600 权限 Unix Socket 鉴权服务
│   │   ├── MacSystemGuard.swift       # 防息屏断言、音频检测、媒体暂停与快捷指令执行
│   │   └── MacPermissionNotifier.swift # 辅助功能与蓝牙权限失效主动系统通知
│   └── UI/                            # 316pt SwiftUI 面板视图层
│       ├── MenuBarView.swift          # 主面板壳层与页面路由
│       ├── DeviceCardView.swift       # 多钥匙列表、两段式筛选与信号曲线卡片
│       ├── ProximityCardView.swift    # 整数 dBm 滑块、窄间距提醒与校准卡片
│       ├── PasswordCardView.swift     # 开机密码与辅助功能引导卡片
│       ├── LanConflictBannerView.swift # 同桌多机冲突提醒横幅
│       ├── SettingsPageView.swift     # 设置页与更新卡片视图
│       ├── LogsPageView.swift         # 结构化多语言日志查看器视图
│       └── MenuBarComponents.swift    # 通用 UI 组件与暗色主题色板
├── OwlockMacTests/                    # 核心策略、设备分类、滤波、日志与版本比较单元测试
│   ├── CoreLogicTests.swift           # 距离换算、RSSI 滤波、接近策略与夜间免亮屏测试
│   ├── DeviceClassifierTests.swift    # Apple Silicon 型号、三语设备筛选与图标映射测试
│   ├── CoordinationAndUpdateTests.swift # LAN 蓝牙仲裁、设备指纹、SemVer 与 SHA-256 解析测试
│   └── LocalizationLogAndSubprocessTests.swift # 模板渲染、JSONL 日志与双管道子进程测试
├── OwlockPAM/
│   └── pam_owlock.c                   # macOS 终端 sudo 原生 PAM 模块源码
├── scripts/                           # 一键安装、发布打包、PAM 编译安装/卸载与清理脚本
└── assets/                            # 应用矢量 Logo、DMG 背景与圆角卷标图标资源
```

---

## Pull Request 规范

1. **保持离线与轻量**：Owlock 坚持零遥测、零云端依赖与极简架构——除用户可控的 GitHub Releases 检查更新（可在设置中随时关闭）及默认关闭、仅限本地局域网直连的 Bonjour mDNS/TCP 多机协作外，不引入任何外网请求、统计上报或非必要的第三方依赖。
2. **验证零警告与脚本语法**：
   - 确保 `xcodebuild ... -configuration Release clean build` 通过且无新增编译器/资源警告；
   - 如修改了 `scripts/*.sh`，请执行对应解释器的语法检查（如 `zsh -n scripts/*.sh`）并确保脚本保留可执行权限（`chmod +x`）。
3. **保护隐私与仓库清洁**：
   - 切勿提交个人 `DEVELOPMENT_TEAM` ID、本机用户目录绝对路径、日志文件、密钥或预编译二进制文件（如 `*.so`）。
4. **多语言同步**：新增或修改用户可见文案时，请同步补全 `OwlockMac/Resources/{en,zh-Hans,zh-Hant}.lproj/Localizable.strings`（涉及系统隐私权限弹窗时同步补全对应的 `InfoPlist.strings`）中的简体中文、繁體中文与 English 翻译，并使用 `plutil -lint OwlockMac/Resources/*.lproj/*.strings` 校验格式及三语键位一致。
5. **清晰的提交与 PR 说明**：
   - 推荐使用语义化提交前缀（如 `feat(mac):`、`fix(mac):`、`perf(mac):`、`docs:`）；
   - 在 PR 描述中简要说明改动动机、测试机型/macOS 版本及验证步骤；涉及界面改动建议附带截图。
