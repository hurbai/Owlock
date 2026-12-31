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
├── project.yml                  # XcodeGen 工程声明
├── Owlock.xcodeproj/            # Xcode 工程文件
├── OwlockMac/                   # macOS 原生菜单栏应用（Swift / SwiftUI / CoreBluetooth / IOKit）
│   ├── OwlockMacApp.swift       # 应用入口、居中毛玻璃浮窗与菜单栏双态图标
│   ├── MacAppController.swift   # 多钥匙近场状态机、自动锁屏/解锁与 sudo 核心调度
│   ├── MacAppController+Support.swift # 校准、日志、自启、快捷指令与统计扩展
│   ├── SingleModeBLEScanner.swift     # CoreBluetooth 扫描、协议过滤与多外设主动 readRSSI
│   ├── MacScreenMonitor.swift   # 锁屏/屏保监测与 IOHIDSystem 键鼠活动感知
│   ├── MacSystemGuard.swift     # 防息屏断言、音频检测、媒体暂停、权限通知与诊断导出
│   ├── MacUnlocker.swift        # 帧同步解锁执行、离开动作与外接屏唤醒握手
│   ├── SudoAuthServer.swift     # 本地 0600 权限 Unix Socket 鉴权服务
│   ├── KeychainHelper.swift     # macOS 系统钥匙串读写封装
│   ├── OwlockDistance.swift     # RSSI 距离换算与中值滤波算法
│   ├── MacL10n.swift            # 简/繁/英三语本地化与外观配置
│   ├── MenuBarView.swift        # 主面板视图
│   ├── MenuBarView+Settings.swift # 设置页视图
│   ├── MenuBarView+Logs.swift   # 日志查看器视图
│   └── MenuBarComponents.swift  # 通用 UI 组件
├── OwlockPAM/
│   └── pam_owlock.c             # macOS 终端 sudo 原生 PAM 模块源码
├── scripts/                     # PAM 安装/卸载与全量清理脚本
└── assets/                      # 矢量 Logo 资源
```

---

## Pull Request 规范

1. **保持离线与轻量**：Owlock 坚持 100% 本地离线运行，不引入网络请求、遥测或非必要的第三方依赖。
2. **验证零警告与脚本语法**：
   - 确保 `xcodebuild ... -configuration Release clean build` 通过且无新增编译器/资源警告；
   - 如修改了 `scripts/*.sh`，请执行对应解释器的语法检查（如 `zsh -n scripts/install_sudo_pam.sh`）并确保脚本保留可执行权限（`chmod +x`）。
3. **保护隐私与仓库清洁**：
   - 切勿提交个人 `DEVELOPMENT_TEAM` ID、本机用户目录绝对路径、日志文件、密钥或预编译二进制文件（如 `*.so`）。
4. **多语言同步**：新增或修改用户可见文案时，请同步补全 [`OwlockMac/MacL10n.swift`](OwlockMac/MacL10n.swift) 中的简体中文、繁體中文与 English 翻译。
5. **清晰的提交与 PR 说明**：
   - 推荐使用语义化提交前缀（如 `feat(mac):`、`fix(mac):`、`perf(mac):`、`docs:`）；
   - 在 PR 描述中简要说明改动动机、测试机型/macOS 版本及验证步骤；涉及界面改动建议附带截图。
