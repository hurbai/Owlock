# Changelog

本文档记录 **Owlock** 的正式发布版本与主要变更。

---

## [v1.0.43] - 2027-01-03

### 体验细节
- **统一局域网配对标题文案**：将设置页「已配对的同桌 Mac（加密认证）」统一调整为「已配对的同局域网 Mac（加密认证）」（同步简中/繁中/英文三语）。

---

## [v1.0.42] - 2027-01-03

### 安全升级 · 局域网一次性 6 位配对码与双向 HMAC 认证
- **同桌多 Mac 局域网信号共享全面升级为加密认证协议（v3）**：
  - 新增 `LanPairingAuth.swift`（纯 Apple `CryptoKit` 零依赖实现）：两台 Mac 首次开启共享时通过一次性 6 位配对码（3 分钟有效、连续输错 5 次自动作废）+ X25519 ECDH + HKDF-SHA256 双向确认协商 256-bit 长期共享密钥，独立存放在 `0600` 权限的 `lan_paired_peers.json`（不增加更新后的钥匙串弹窗）；
  - 配对一次后永久全自动：每次建立信号共享连接均执行双向挑战-应答认证（`auth_challenge` → HMAC `sub` → `auth_ok`），每条 `rssi`/`lost`/`yield`/`probe`/`ping`/`pong` 帧携带方向标记（`s2c`/`c2s`）、严格递增序号与 HMAC-SHA256 防篡改、防重放；
  - 严格拒绝所有未配对设备接入信号中继，彻底根治公司/共享 Wi-Fi 下伪造 Bonjour/RSSI 绕过锁屏或碰键解锁、同事同名手机（如默认 `iPhone 15 Pro`）误串台，以及首次启动 Bonjour 发现竞态拒绝问题；
  - 在设置页新增简洁的「已配对的同桌 Mac」卡片（显示配对码 / 输入配对码 / 移除配对）及主面板未配对一键引导横幅。

### 修复与体验打磨
- **修复交互式/长时子进程被 60 秒默认超时误杀回归**：
  - `AppBundleInstaller.runAppleScriptAdminShell`（系统管理员密码授权弹窗）与 `MacSystemGuard.runShortcut`（后台异步快捷指令）显式传入 `timeout: 0`，避免用户输密码较慢或快捷指令耗时超过 60 秒时被提前终止。
- **消除 `SubprocessRunner` 管道排空超时后的数据竞争**：
  - `SubprocessRunner.DataBox` 使用 `NSLock` 保护并发读写，并在管道排空超限时直接返回空输出，杜绝与后台读线程的数据竞争。
- **通用设备名与本机重名设备可见提醒**：
  - 开启局域网协作时，若存在被过滤的通用设备名（如 `iPhone` / `Apple Watch` / `iPad`）或本机重名设备，设置页自动显示橙色引导提示，不再静默跳过。
- **单元测试扩展**：新增 X25519 6 位配对码协商、双向 HMAC 挑战-应答与错码/篡改/重放拒绝、`LanPairingStore` 0600 持久化，以及 `validatedAuthenticatedSubscription` 安全边界测试（共 57 项单元测试全部通过）。

---

## [v1.0.41] - 2027-01-03

### 架构精简与安全加固
- **移除终端 `sudo` PAM 免密功能**：
  - 移除 `SudoAuthServer`、`OwlockPAM/pam_owlock.c`、`install_sudo_pam.sh` / `uninstall_sudo_pam.sh` 及设置页对应开关，应用回归纯用户态运行，彻底消除本地 `/tmp` Socket 提权攻击面；
  - 保留 `scripts/uninstall_all.sh` 与 `scripts/cleanup_owlock.sh` 对旧版 PAM 残留文件的清理逻辑，保留历史日志 `.sudo` 类型解析兼容，统计栏改为展示自动解锁次数、首轮命中率与自动锁屏次数。
- **更新提权替换防 TOCTOU**：
  - `AppBundleInstaller` 走管理员提权替换 `/Applications/Owlock.app` 时不再在用户可写临时目录落盘 `.sh` 脚本，改为将静态命令体与单引号位置参数直接内联传入 `do shell script`，消除输密码窗口期篡改风险。
- **局域网协作一阶段入站与消息校验（兼容新旧版本）**：
  - `MacLanCoordinator` 入站订阅仅接受 Bonjour 已发现、启用了中继且 `boundKeys` 与本机存在交集的对端，单对端仅保留 1 条活跃订阅（重连自动回收旧槽位防止占满上限）；
  - 客户端收到中继消息（`rssi` / `lost` / `yield`）严格校验 `fp` 必须属于当前订阅集合，超出直接丢弃。

### 健壮性与观测增强
- **离开自动锁屏结果复核与单次补锁**：
  - `executeAutoLeaveLock` 在触发非屏保锁屏动作约 2 秒后复查系统锁屏状态，若私有锁屏 API 偶发未生效且键鼠仍空闲、全部钥匙仍不在安全范围，最多补锁 1 次并记录告警日志。
- **零副作用调试观测日志与设计注释**：
  - 在屏保窗口命中（`saver_window_hit`）、建连 `< 0.3s` 内非主动断链（`stale_disconnect_suspect`）及夜间免打扰被动唤醒（`quiet_hours_passive_wake`）处补充 `DebugTrace` 观测日志，不改动现有解锁时序与蓝牙状态机；
  - 补全 `evaluateSingleKeyApproachUnlock` 中 LAN 分支设计意图注释。
- **单元测试**：新增内联管理员替换命令语法/转义校验与 LAN 入站订阅校验测试（共 54 项单元测试全部通过）。

---

## [v1.0.40] - 2027-01-03

### 安全加固
- **强化 `sudo` PAM 代码签名链校验（拒绝 ad-hoc 冒充）**：
  - `OwlockPAM/pam_owlock.c` 校验要求收紧为 `identifier "com.hurbai.owlock.mac" and anchor trusted`，拒绝临时 ad-hoc 签名假进程冒充；同步在 `README.md` / `README_EN.md` 中客观说明无付费 Apple 开发者账号模式下的安全边界。
- **收紧 `sudo` 授权前置条件与服务端健壮性**：
  - `handleSudoAuthRequest` 新增「屏幕必须处于已解锁状态」校验，并改用本机真实平滑滤波值 `bestFreshLocalFilteredSingleKey`（8 秒新鲜窗），防锁屏态 SSH 提权、防局域网中继与防单包毛刺；
  - 绑定新设备时同步初始化 `localEffectiveRSSI` 与 `localFilteredRSSI`；
  - 设置页在总开关「自动解锁 Mac」关闭时自动置灰 `sudo` 开关并展示清晰提示（同步简中/繁中/英文三语）；
  - `SudoAuthServer` 增加单调递增 `serverGeneration` 防快速重启时的 fd 竞态。
- **防止密码中途漏打进桌面应用 & 内存缓冲清零**：
  - `MacUnlocker` 逐字输入密码前（退格前、每字符前、回车前）增加双条件复查（`!isScreenStillLocked() && !IsSecureEventInputEnabled()`），若中途通过 Touch ID / Apple Watch 提前解锁桌面，立即中止输入且绝不误伤锁屏过渡帧；
  - 改按完整 Unicode 标量发送 UTF-16（兼容 Emoji / 非 BMP 代理对字符），放宽第 2 轮退格上限，并在作用域退出时通过 `memset_s` 及时清零原始密码字节缓冲。
- **应用内更新防降级重放 & 环境限制**：
  - `MacUpdateManager` 解压后校验包内 `CFBundleShortVersionString` 不低于目标版本；将 `OWLOCK_UPDATE_FEED_URL` 本地覆盖限制在 `#if DEBUG` 构建。

### 修复与稳定性增强
- **局域网协作端点换端口自动重连与 Bonjour 故障自愈**：
  - `MacLanCoordinator.PeerInfo.==` 补全 `endpoint` 比较，`OutgoingSubscription` 检测到对端端口变更时立即重连；
  - `listener` / `browser` 进入 `.failed` 后按递增退避（2s → 5s → 15s）自动重建恢复；
  - 泛化设备名黑名单补全 `"iphone"` / `"apple watch"` / `"ipad"`，并在本机绑定多台同名设备时自动跳过重复指纹共享，避免内部串线。
- **保守武装、断链防误锁与周边体验修复**：
  - 锁屏态重启 App 默认保持未武装（`isApproachArmed = false`），不破坏用户原本的手动锁屏意图；
  - 亮屏态 `linkLostAt` 宽限统一至少 10 秒，降低坐桌边 iOS 偶发断链误锁抖动；
  - 距离校准进入 `waitingForFar` 增加 90 秒超时自动取消，删钥匙/解绑时同步取消校准，防止自动锁屏无限期暂停；
  - `SubprocessRunner` 增加 60 秒默认超时与管道排空上限，避免子/孙进程异常挂起卡死更新流程；
  - `AppLanguage.render` 仅在 `@` 后存在真实本地化 key 时才展开，避免以 `@` 开头的蓝牙设备名被误裁切；
  - 日志页改用后台异步加载 `loadRecentLogsAsync`，避免主线程同步读盘。
- **单元测试扩展**：新增 `SubprocessRunner` 超时终止、`PeerInfo` 含 `endpoint` 相等性、通用名黑名单及 `@` 前缀设备名保留测试（共 53 项单元测试）。

---

## [v1.0.39] - 2027-01-03

### 安全加固
- **强化 `sudo` PAM 对端代码签名校验与 Socket 所有权防误删**：
  - `OwlockPAM/pam_owlock.c` 在原有 `getpeereid` 同 UID 校验基础上，新增 `LOCAL_PEERPID` + `SecCodeCopyGuestWithAttributes` + `SecCodeCheckValidity` 校验对端进程必须为有效签名的 `com.hurbai.owlock.mac`，彻底阻断同用户恶意进程劫持 `/tmp` Socket 伪造 `ALLOW` 提权；`scripts/install_sudo_pam.sh` 同步链接 `Security` 与 `CoreFoundation` 框架。
  - `SudoAuthServer` 绑定 Socket 后记录 `(st_dev, st_ino)` 身份并在停止前校验，避免误删新实例或其它进程的 Socket。
- **`sudo` 授权严格遵守总开关且仅信任本机真实蓝牙**：
  - `handleSudoAuthRequest` 现要求 `isEnabled` 总开关开启，且改用 `bestFreshLocalEffectiveSingleKey`（仅认本机真实 BLE 测距，绝不接受局域网中继 RSSI）。
- **应用内更新与在线安装脚本改为严格 Fail-Closed SHA-256 校验**：
  - `MacUpdateManager` 与 `scripts/install_owlock.sh` 在缺失远端 SHA-256 摘要且无 `.sha256` 附件时，不再降级跳过校验，直接中止并提示手动安装。
- **完善安全模型文档**：在 `README.md` 与 `README_EN.md` 中明确说明本机 `Owlock Local Signer` 自签代码签名信任根的设计权衡，以及局域网共享仅用于受信任私有局域网的边界。

### 修复
- **钥匙串保存失败不再误删旧密码**：`KeychainHelper.saveData` 仅在明确的归属变更错误（`errSecInvalidOwnerEdit`）时执行删旧重建；遇到钥匙串锁定或临时错误时直接返回失败，避免永久丢失已保存密码。
- **极端采样下阈值校准严格保持最小间隔**：`ProximityPolicy.calibratedThresholds` 在极低采样（如 `-95 / -100 dBm`）下于钳位后再次保证 `unlock - lock >= recommendedThresholdGap`（8 dB），避免出现解锁与锁屏阈值相等导致失灵。
- **修正「已提前解锁」误计入统计与冗余唤醒脉冲**：
  - `performSingleModeUnlock` 在 `attempt == 0`（开始输入前屏幕已解锁）时不再虚增自动解锁统计、不触发回家快捷指令、不覆盖事件文案；
  - 锁屏态收到设备重连信号时不再用「在附近」覆盖锁屏状态文案；
  - `MacUnlocker.waitForPasswordFieldReady` 在 `programmaticWake == true` 时初始化 `sentAssistNudge = true`，消除 0.25s 后的冗余二次唤醒键。
- **安装脚本防 SIGPIPE**：`scripts/install_owlock.sh` 使用 `find ... -print -quit` 替代 `find ... | head -n 1`，避免在 `set -euo pipefail` 下触发 SIGPIPE 退出。

---

## [v1.0.38] - 2027-01-03

### 修复
- **热修 `v1.0.37` 中 iOS 例行 66 秒断链触发 `send_lost` 导致双机同时抢连撞车的回归问题**：
  - 在 `LanProbePolicy` 新增 `shouldPublishActiveLocalKey`（6 秒例行重连宽限）：首次宣称持主仍严格要求 GATT `.connected`（继续杜绝被动单包虚报），但已处于持主态的钥匙遇到 iOS 例行 `CBErrorDomain:7` 断链（通常 0.6~1.5s 自愈）时，在 6 秒内保持持主宣称不发 `send_lost`，避免瞬间喊醒另一台 Mac 迎头抢连引发长时失联与误锁；主动让渡或真正断流超过 6 秒则照常释放。
- **单元测试扩展**：新增 `testShouldPublishActiveLocalKeyPreventsGhostHostAndRoutineReconnectCollision`（共 51 项单元测试全部通过）。

---

## [v1.0.37] - 2027-01-03

### 修复
- **修复屏保态次轮兜底解锁偶发失焦失败（`fromSaver=true` 下 `axFocused=false`）**：
  - 在 `MacUnlocker` 次轮兜底前，不再仅限于走近唤醒，只要检测到密码框失焦（`!isAXSecurePasswordFieldFocused() && !IsSecureEventInputEnabled()`），一律补发 `postWakeNudge()` 并将等待重新获焦上限放宽至 `1.20s`（20ms 轮询，获焦即刻开输），彻底解决刚进屏保或息屏屏保醒来时次轮盲输失败的问题。
- **杜绝被动单包扫描虚报「持主连接」导致对端停扫让渡**：
  - `syncLanCoordinatorKeys` 与 `publishLocalRSSI` 现仅在真正处于活跃 GATT `.connected` 持主态时才宣称已连接并对外转发，避免未建连的偶发单包广播误让离手机更近的另一台 Mac 停扫 8.5 秒。
- **彻底清零客厅极远场（`<= -84 dBm`）30s 静默复位后的多余探距**：
  - `LanProbePolicy.shouldKeepLocalBLEOpenForLockedProbe` 新增 `hasConfirmedDeepDeparture` 判断：深离开后若对端仍在 `<= -84 dBm` 噪声底，即使 30s 静默清空过 `lastProbePeer` 也保持安静让渡，待对端回升 `> -84 dBm` 再立即探距；同时对 `probe_window_open` 日志去重。
- **UI 状态细节优化**：
  - 手动解锁回桌面后自动清理残留的「屏幕已唤醒，等待蓝牙信号...」/「设备距离偏远」提示文案；
  - 同局域网双机均在等待蓝牙信号时，横幅区分显示「同局域网共享待命」与「同局域网共享中」（同步更新简中/繁中/英文三语）。

---

## [v1.0.36] - 2027-01-02

### 修复
- **修复同局域网双机前后更新重启或对端掉线瞬间的静默误锁屏**：
  - 在 `MacAppController+LanRelay` 补齐两处交接宽限期触发点：当此前处于让渡态的钥匙发生被动过期（`refreshLanYieldedTargets`），或正在持主/活跃中继的对端刚释放蓝牙/断开重启（`onConflictsChanged` 捕获 `didActiveRelayPeerDrop`）时，自动刷新 `lastLanHandoverTransitionAt`；
  - 在 `LanProbePolicy` 新增 `didActiveRelayPeerDrop` 与 `shouldDeferSilenceAutoLockForLanHandover`（10 秒接管宽限期）：亮屏态下若刚经历同局域网主从交接且并非所有钥匙都已实测跌破锁屏弱信号线，暂缓静默判离锁屏并保持本机持续抢连蓝牙，彻底避免“对端更新重启刚松手 1 秒本机就误锁、3 秒后又秒解”的抖动；若用户确实走远或宽限期满 10 秒仍无信号，则照常自动锁屏。
- **单元测试扩展**：新增 `testLanHandoverPeerDropDetectionAndSilenceAutoLockDeferral` 覆盖对端松手/TCP 突断/让渡清空检测及 10 秒接管宽限期边界（共 50 项单元测试）。

---

## [v1.0.35] - 2027-01-02

### 修复
- **修复锁屏临门解锁瞬间（`hit1`）误让渡自断蓝牙导致延迟 ~7 秒**：
  - 在 `LanProbePolicy` 新增 `shouldProtectLocalBLEForApproachSprint` 冲刺保护策略：锁屏待解锁端只要已有新鲜本地蓝牙信号且已命中 `hit1` 待确认（或实测有效信号已进入 `targetRSSI - 4 dB` 临近解锁区且对端未贴脸），绝不因收到对端局域网转发而执行 `yield_enter` 断开自身蓝牙，优先稳稳跑完最后 ~0.5 秒解锁桌面；解锁回桌面后再按正常亮屏主从规则让渡，既保证双机走近都能及时解锁，又不引发稳态抢蓝牙。
- **单元测试扩展**：新增 `testApproachSprintProtectsLocalBLEFromPrematureLanYield` 覆盖临门 `hit1`、冲刺区保护与对端贴脸礼让边界（共 49 项单元测试）。

---

## [v1.0.34] - 2027-01-02

### 修复（消除双机远场每 10 秒 `probe ↔ yield` 断连循环与耗电）
- **修复 `linkLostAt` 消费后未清零导致的每 2 秒无限重置循环**：锁屏 Watchdog 在消费一次 `keyLinkLost` 完成平滑器/探距复位后立即清空 `linkLostAt`，且已武装状态下收到新本地信号同步清理过期 `linkLostAt`，彻底消除每 2 秒清空 `smoother` 与 `probe` 冷却所引发的跨机 10 秒循环断连。
- **停止锁屏远场（`-90 ~ -105 dBm`）反复让渡与噪声区重探**：
  - `active_weak_handover_yield` 现限定仅在**亮屏桌面态**生效，锁屏远场不再每 15 秒循环断连重连；
  - `LanProbePolicy` 新增远场噪声底保护线（`peerFarFieldQuietRSSI = -84 dBm`），对端处于跨房间极远底噪时首次探距后不再因 `±6 dB` 噪声抖动反复重探，待信号回升 `> -84 dBm` 时再立即唤醒探距；
  - `probe_rx` 现要求持主端确实处于 `.connected` 态才松手，未建连时不再无谓自断。
- **修复残留 `farWeakWhileLockedSince` 误触发与 `didDiscover` 覆盖退避定时**：锁屏远弱放手要求已 `.connected` 并在静默/复位时清空计时；`didDiscover` 收到弱信号（`< -78 dBm`）时遵守已有 `reconnectTimers` 不抢连覆盖。
- **单元测试扩展**：补充远场噪声底抑制、`isHoldingActiveBLE` 校验及锁屏弱让贤拦截单测（48 项单元测试全部通过）。

---

## [v1.0.33] - 2027-01-02

### 改进
- **收起详细调试日志显式开关，升级为版本胶囊 5 连点彩蛋与 Option 快捷打开**：
  - 移除「设置 → 通用设置」中面向普通用户的显式「详细调试日志」开关，保持日常设置界面简洁；
  - 在「关于与更新」卡片中连续 5 次点击版本号胶囊（2.5 秒间隔窗口）即可在开启/关闭之间切换底层调试日志，并显示 3 秒内联状态提示与微弱橙色激活圆点；
  - 日志页底部目录按钮支持按住 `Option` 点击直接打开 `mac_debug.log`（开启调试日志时亦保留底部 `ant` 快捷按钮）。
- **补全底层低开销诊断埋点（`LAN_NET` / `AUTOLOCK` / `SCREEN`）**：
  - 为 `MacLanCoordinator` 补齐 Bonjour 节点生命周期、服务端/客户端 TCP 连接状态与错误码、心跳超时巡检及 `lost`/`yield`/`probe` 发送日志；
  - 为 `MacAppController+Proximity` 自动锁屏判断补齐离座静默与弱信号倒计时/跳过/延迟/触发/恢复诊断日志，并保持关闭态零额外 IOKit/WindowServer 开销；
  - 为 `MacScreenMonitor` 补齐系统锁屏/解锁/屏保/唤醒通知、状态切换与触发/跳过原因日志。
- **单元测试扩展**：新增 `DebugTapTrigger` 5 连点窗口/超时重置与三语提示文案测试（共 48 项单元测试）。

---

## [v1.0.32] - 2027-01-02

### 修复（基于真机双机毫秒级调试日志定位）
- **修复走近催读误杀扫描导致解锁慢 ~1.5 秒**：`readRSSISoon` / `readRSSINow` 现仅对已建连外设触发 `readRSSI()`，外设仍在 `.connecting` 时绝不取消挂起建连或调用 `restartScan()` 丢掉走近第二包广播。
- **修复主动撤单被 `didDisconnect` 覆盖成 `0.6s` 空窗与让渡恢复自杀**：新增 `intentionalCancelIds` 识别本机主动撤单，保留 `0.20s~0.30s` 极短重挂；收到对端 `yield` / `lost` 刚由 `refreshLanYieldedTargets` 恢复建连的设备不再重复触发 `recoverTarget(force: true)` 自杀刚发起的连接。
- **修复锁屏态 LAN 转发污染本机平滑器与清零走近确认计数**：锁屏且本机已有新鲜本地蓝牙信号时，正处于本地探距窗口或已命中 `hit1` 等待确认期间，绝不将对端 LAN 信号灌入本机平滑器或重置 `consecutiveApproachHits`。
- **修复未建连时误触发「主动弱信号让贤」**：`active_weak_handover_yield` 现要求本机确实处于活跃 `.connected` 持主态才允许触发，杜绝锁屏被动扫描瞥见门外弱信号时误让渡蓝牙并消耗 `probe` 冷却。
- **消除 Watchdog 与建连超时器互掐并收紧长挂起窗口**：Watchdog 仅强制重连假在线 `.connected`，不再每 5.4s 砍断健康 `.connecting` 周期；同时将离座长挂起窗口收紧为 `12s + 0.20s` 极短重挂（保持 >98.3% 在线占比并防 `bluetoothd` 长期发呆）。
- **单元测试扩展**：新增 `testRecoverDoesNotSabotageHealthyPendingConnect` 与 `testActiveWeakHandoverRequiresActiveConnectedBLEAndLockedLocalIsNotPollutedByRelay`（共 46 项单元测试）。

---

## [v1.0.31] - 2027-01-02

### 新增
- **临时可选「详细调试日志」开关（默认关闭，独立写入 `mac_debug.log`）**：
  - 在「设置 → 通用设置」底部新增默认关闭的「详细调试日志」开关，关闭时零字符串拼接与零磁盘 I/O，不挤占主日志 `mac_events.log` / `mac_events.jsonl`；
  - 开启后以毫秒级时间戳将 BLE 连接/超时/重连/被动扫描、LAN 礼让/探距 `probe`/被动近场耳接管、限频信号快照、走近拦截原因与解锁阶段耗时写入独立 `~/Library/Application Support/Owlock/mac_debug.log`（约 1 MB 自动滚动，严禁记录任何密码或敏感路径），并同步镜像主事件，在日志页底部提供一键打开按钮（清空日志时一并清空）。
- **单元测试扩展**：补充 `DebugTrace` 零开销关闭、毫秒格式、限频节流、滚动截断与清空测试（共 44 项单元测试）。

---

## [v1.0.30] - 2027-01-02

### 优化与修复
- **锁屏让渡态纯被动近场监听（零蓝牙争抢，解决手机贴近本机无法解锁）**：
  - 锁屏且开启走近解锁、非免打扰、非严格手动锁且至少一把钥匙已武装时，处于局域网让渡态的 Mac 保持纯被动 BLE 扫描（绝不调用 `cm.connect`），亮屏桌面态则自动关闭扫描以节省射频与 CPU；
  - 弱被动广播完全忽略不抢连；仅当本机实测近场达到强信号（`>= targetRSSI + 4 dB`）或 `2.5 秒` 内连续两包达标时，立即解除让渡并转入本机标准解锁与主控接管管线。
- **修复同局域网 `LanProbePolicy` 探距死锁（覆盖锁屏揣兜手机无被动广播场景）**：
  - 将贴脸让渡线由 `-56 dBm` 收紧至 `-48 dBm`（仅紧贴对端键盘 `< ~0.35m` 时抑制探距），`probe` 冷却由 `12s` 缩短至 `8s`；
  - 将单向跌落重探升级为**双向位移触发**（`abs(peerRSSI - lastPeer) >= 4 dB`），并在对端贴脸态同步记录基准 RSSI，稳态零打扰、走近/离开跨机切换彻底消除死锁。
- **封堵无人操作防循环抑制漏洞**：
  - 移除易被短时掉线或 5 秒瞬时弱包击穿的 `30s` 静默清零与 `5s` 极弱阈值解除逻辑；
  - 无人操作回锁后的防循环抑制现要求所有钥匙**连续静默 >= 5 分钟（300s）且抑制持续 >= 5 分钟**后才允许解除，彻底杜绝夜间/临界距离反复亮屏锁屏。
- **修复 `RSSISmoother.reset()` 首包边缘毛刺误触发**：
  - 为 `RSSISmoother` 增加 `sampleCount` 计数，`shouldInstantHitApproach` 在强近场（`>= targetRSSI + 4 dB`）直接瞬时命中，边缘信号则要求至少累计 `2` 个样本且原始值与平滑值双双达标。
- **单元测试扩展**：补充 `RSSISmoother.sampleCount`、`shouldInstantHitApproach`、`shouldResetUnattendedSuppression` 与 `LanProbePolicy` 双向位移/新阈值测试（共 42 项单元测试）。

---

## [v1.0.29] - 2027-01-01

### 优化与修复
- **同局域网多机共享防串台亮屏 + 礼貌交棒测距（`probe`）**：
  - **锁屏靠近自动亮屏仅认本机真实蓝牙距离**：局域网转发信号继续负责亮屏防抢蓝牙误锁、离桌同步与主动触碰键鼠秒解，但不再直接触发锁屏端的「靠近自动亮屏」，彻底杜绝一台达标另一台跟着串台瞎亮；
  - **锁屏礼貌交棒测距（`probe`）**：当对端信号不贴脸（`< -56 dBm`）且本机锁屏待解锁时，不再死锁本机蓝牙（手机亮屏 0 秒并发直连测距秒解）；若 2 秒仍无本地信号（如手机息屏单链路被对端占着），自动向持主端发送轻量 `probe` 请求礼貌松手 3.5 秒（12 秒冷却 + 键鼠活跃与贴脸保护，绝不引发持主端误锁或稳态抢蓝牙）；
  - **提早主动弱信号让贤 & 切回零滞后**：持主端无人操作键鼠且信号持续 2 秒弱于 `max(解锁线 - 2, 锁屏线 - 2)` 时提早礼貌交棒；从中继切回本机真实蓝牙首包时自动重置平滑滤波，消除旧远距缓存拖慢首包解锁。
- **单元测试覆盖**：在 `CoordinationAndUpdateTests` 新增 `LanProbePolicy` 全场景测试（共 40 项单元测试）。

---

## [v1.0.28] - 2027-01-01

### 新增与改进
- **应用包内置 `sudo` PAM 安装脚本与源码 & 消除构建机路径残留**：通过工程配置将 `scripts/install_sudo_pam.sh`、`scripts/uninstall_sudo_pam.sh` 与 `OwlockPAM/pam_owlock.c` 随 `.app` 一同打包至 `Owlock.app/Contents/Resources/`，纯 `.dmg` 安装用户无需克隆源码仓库即可直接运行设置页复制的 `sudo` PAM 安装命令；同步移除 `#filePath` 开发者源码路径回退逻辑，确保 Release 二进制零本机路径泄露。
- **新增 macOS GitHub Actions CI 工作流**：新增 `.github/workflows/ci.yml`，在 `push` 至 `main` 与 Pull Request 时自动执行 `.strings` / `Info.plist` 校验、三语键位与占位符一致性及零未使用键检查、`zsh -n` 脚本语法校验、`xcodegen` 工程生成、`OwlockMacTests` 单元测试，以及通用双架构（`arm64` + `x86_64`）Release 构建与包内 PAM 资源 / 二进制路径泄露校验。
- **补全英文文档与安全模型 FAQ**：新增英文版说明文档 [`README_EN.md`](README_EN.md)，在 [`README.md`](README.md) 顶部接入 CI 状态徽章与双语切换入口，新增「安全模型与常见问题 (FAQ)」章节与内置 PAM 安装说明，并修正设备筛选胶囊文案（`手机/手表 | 全部`）。

---

## [v1.0.27] - 2027-01-01

### 优化与修复
- **消除阈值窄间距提醒出现/消失时的面板闪烁**：将锁屏滑块下方的窄间距提醒整合进固定高度（18pt）的单行原地槽位（在常规刻度提示与琥珀色提醒+「一键拉开」胶囊之间平滑切换），零高度跳动、不再触发浮窗 resize 重绘；同步将 `OwlockFloatingPanel` 高度自适应更新调整为 `display: false` 原子合成，避免内容变化时的中间帧闪烁。

---

## [v1.0.26] - 2027-01-01

### 优化与修复
- **消除离座回归时的蓝牙 10 秒重连空窗**：将 `SingleModeBLEScanner` 离座超时后的「挂起 5 秒 → 休眠 10 秒」退避循环升级为**持续硬件级挂起监听**（`5s → 8s → 25s` 挂起窗口 + `0.25~0.35s` 极短防卡死重挂，监听占比 > 99%），同时将 `didFailToConnect` 边缘重连上限收紧至 `3s`，显著降低从门外进房回桌时的首次握手延迟。
- **补充单元测试**：在 `OwlockMacTests` 新增 `BLEConnectCycleTimingTests` 锁定持续监听占比与边缘重试退避上限（共 36 项单元测试）。

---

## [v1.0.25] - 2027-01-01

全量架构模块化重构、安全性与稳定性加固，以及单元测试覆盖里程碑版本。

### 架构重构与默认值统一
- **配置单一真相来源（`OwlockDefaults`）**：将全应用 35 项偏好存储键与出厂默认值集中收口至 `OwlockDefaults`（默认解锁/锁屏阈值 `-64 / -74 dBm`，默认夜间免亮屏时段调整为 `23:00–08:00`）。
- **模块化五层目录结构与单元测试覆盖**：将原平铺的 `OwlockMac/` 重构拆分为 `App`、`Core`、`Engine`、`System`、`UI` 五个职责清晰的模块目录；解耦 `LocalCodeSigner`、`AppBundleInstaller`、`SubprocessRunner`、`ProximityPolicy`、`DeviceClassifier`、`EventLogStore` 等独立组件，并新增 `OwlockMacTests/` 单元测试目标（34 项核心逻辑单元测试）。
- **系统隐私权限弹窗多语言化**：在 `OwlockMac/Resources/{en,zh-Hans,zh-Hant}.lproj/` 中补全 `InfoPlist.strings`，为蓝牙与本地网络权限弹窗提供简体中文、繁體中文与英文原生说明，并补全多钥匙状态文案与繁體中文设备筛选/图标识别。

### 安全与稳定性修复
- **更新校验严格 Fail-Closed 与 BSD 格式支持**：应用内更新校验下载失败或无法解析 SHA-256 时严格中止更新，并同时支持标准 `shasum` 与 BSD `SHA256 (<file>) = <hash>` 格式；自动定时检查更新同步读取应用内实时语言。
- **并发双管道子进程与解锁线程安全**：`SubprocessRunner` 并发排空 `stdout`/`stderr` 彻底杜绝大输出死锁；`MacUnlocker` 将钥匙串读取移出 `@MainActor` 并使用 `CFGetTypeID` 校验 `AXUIElement` 类型；`SudoAuthServer` 加固 `EINTR`/部分写入与发送超时；`EventLogStore` 统一 `en_US_POSIX` 24 小时时间戳并消除结构化日志读取时的双重磁盘 I/O。
- **脚本健壮性与安全加固**：
  - `scripts/install_owlock.sh`：同步 Intel / macOS 14–15 签名钥匙串搜索列表修复与按证书名重试兜底；当 Release 资产无 `digest` 字段时自动下载并解析 `.sha256` 文件进行校验（下载或解析失败即 fail-closed 中止）。
  - `scripts/cleanup_owlock.sh`：仅清理 `mac_events.log`、`mac_events.jsonl` 与 `/tmp/owlock_sudo_<uid>.sock`，不再误删包含本机 20 年签名证书的 `Application Support/Owlock` 目录。
  - `scripts/uninstall_all.sh`：卸载 `/Applications/Owlock.app` 前检查写权限并在需要时回退至 `sudo rm -rf`，避免删除 root 属主应用包时异常中止。

---

## [v1.0.24] - 2027-01-01

可靠性、防循环与多机稳定性综合增强版本。

### 新增与改进
- **无人操作临界防循环保护**：追踪「走近自动亮屏」解锁后的真实键鼠活动；若全程无人操作即再次锁屏/息屏，下一轮锁屏自动启用临界防循环抑制，避免设备停在阈值边缘反复亮屏与锁屏。
- **窄间距提醒与一键拉开**：解锁与锁屏阈值间距小于 `6 dB`（含交叉/相等）时按需展示防抖提醒，支持点击一键拉开至推荐间隔（`8 dB`）；出厂默认阈值调整为解锁 `-64 dBm` / 锁屏 `-74 dBm`。
- **局域网协议 v2 `ping`/`pong` 心跳保活**：同桌信号共享连接巡检先发轻量心跳包再判定超时重建，消除蓝牙短暂静默期间误杀健康 TCP 通道的问题，并补充交接宽限期。
- **Intel Mac 解锁时序优化**：首轮提交窗口增加系统校验菊花按需顺延，走近唤醒次轮兜底前主动等待密码框获焦或安全输入就绪，提升 Intel 机型解锁命中率。

---

## [v1.0.23] - 2027-01-01

### 变更
- **两段式蓝牙设备筛选胶囊**：将扫描列表筛选切换为直观的两段式胶囊控件（`仅手机/手表` | `全部`）。

---

## [v1.0.20] ~ [v1.0.22] - 2027-01-01

### 新增与改进
- **GATT `0x180A / 0x2A24` 硬件型号探测**：对附近蓝牙设备主动探测标准 Device Information Service 硬件型号字符串，精准识别自定义命名的 Mac、Apple Watch、iPad 与 iPhone（`v1.0.21`）。
- **精细化硬件 SF Symbols 图标映射**：为 Apple Silicon / Intel 各型号 Mac、iPhone、iPad、Apple Watch、Android 手机及键盘/鼠标/耳机等蓝牙外设匹配对应硬件图标（`v1.0.20`、`v1.0.22`）。

---

## [v1.0.18] ~ [v1.0.19] - 2027-01-01

### 改进与重构
- **设置页信息架构优化**：将系统设置拆分为「安全与多机协作」与「通用」两张带标题卡片，层级更清晰（`v1.0.19`）。
- **全量代码审计精简**：清理历史无用回调、冗余状态镜像与废弃包装方法（`v1.0.18`）。

---

## [v1.0.15] ~ [v1.0.17] - 2027-01-01

### 多机局域网信号共享稳定性增强
- **近距主控选举与弱信号交接**：引入基于 RSSI 的多 Mac 主控选举、弱信号接力切换，以及锁屏后远距离极弱信号的蓝牙连接主动释放，方便跨房间另一台 Mac 秒连（`v1.0.17`）。
- **连接状态自愈与防误锁**：修复 `NWConnection .waiting` 悬挂及未就绪连接卡死导致的永久断流（`v1.0.16`）；防对端掉线引发误锁，并加入 TCP keepalive 与唤醒即时刷新实现秒级故障切换（`v1.0.15`）。

---

## [v1.0.14] - 2027-01-01

### 修复
- **整数 dBm 滑块**：解锁与锁屏距离滑块严格对齐整数 dBm 步进，并隐藏杂乱刻度线。

---

## [v1.0.13] - 2027-01-01

### 修复
- **穿透 GitHub API CDN/代理缓存**：手动点击「检查更新」时附加防缓存参数、独立 ephemeral 会话与 `no-cache` 请求头，确保首次点击即可发现最新发布版本。

---

## [v1.0.11] ~ [v1.0.12] - 2026-12-31 ~ 2027-01-01

### 多机协作体验优化
- **本地 BLE 主动让渡**：在持续收到同桌局域网对端中继信号期间主动让渡本地蓝牙连接，彻底消除两台 Mac 争抢同一把蓝牙钥匙的冲突（`v1.0.12`）。
- **中继通道常暖保活**：保持已启用的局域网共享通道预热，避免 BLE 交接瞬间的假锁屏再解锁抖动（`v1.0.11`）。

---

## [v1.0.6] ~ [v1.0.10] - 2026-12-31

### 改进与修复
- **局域网协作严格按需开启**：全新安装时默认关闭局域网多机冲突检测与信号共享，仅在用户主动开启后生效（`v1.0.10`）。
- **过滤 Mac 设备与日志去重**：自动将局域网/蓝牙发现的 Mac 主机从钥匙候选列表过滤，并对同桌信号中继日志去重（`v1.0.9`）。
- **文案与英文排版修复**：统一三语局域网协作措辞，并修复英文设置页中 `Password` / `Saved` 换行及按钮间距问题（`v1.0.6`–`v1.0.8`）。

---

## [v1.0.5] - 2026-12-31

### 新增与修复
- **标准 `.lproj` 多语言资源包**：将应用内三语文案全面迁移至标准 `Resources/{en,zh-Hans,zh-Hant}.lproj/Localizable.strings` 资源包。
- **结构化多语言运行日志**：同步写入结构化 `mac_events.jsonl` 与人类可读 `mac_events.log`，切换应用语言时历史日志实时翻译且分类着色不受语言影响。
- **修复 Intel Mac / macOS 14–15 签名钥匙串查找**：签名期间临时将独立签名钥匙串加入用户搜索列表并自动还原，辅以按证书名称重试，解决 `codesign` 报 `The specified item could not be found in the keychain` 的系统缺陷。

---

## [v1.0.4] - 2026-12-31

### 新增
- **轻量 Bonjour 局域网多机协作**：新增基于本地 Bonjour（`_owlock._tcp`）的多 Mac 冲突提醒与同桌蓝牙信号共享能力。

---

## [v1.0.3] - 2026-12-31

### 界面
- **macOS HIG 圆角应用图标**：全尺寸切换为符合 macOS 人机界面规范的圆角 squircle AppIcon。

---

## [v1.0.2] - 2026-12-31

### 修复
- **更新后严格钥匙串归属接力**：修复应用内升级确认后自动重新接管严格 ACL 钥匙串密码项归属权，保障跨版本更新持续免弹窗。

---

## [v1.0.1] - 2026-12-31

维护版本（通用双架构 `arm64 + x86_64`，验证严格 ACL 钥匙串接力交接下的全链路零弹窗无缝升级）。

### 变更
- 验证 `v1.0.0 → v1.0.1` 全程 0 弹窗、0 重授（辅助功能 / 蓝牙 / `codesign` / 开机密码钥匙串四项全保留）并支持更新后直接锁屏秒解。

---

## [v1.0.0] - 2026-12-31

首个正式开源版本（支持 Apple Silicon 与 Intel Mac 通用双架构 `arm64 + x86_64`，macOS 14.0+）。

### 核心解锁与近场感应
- **免安装手机端 App · 多钥匙蓝牙测距**：仅需 Mac 端即可直接绑定身边的 iPhone、Apple Watch 等随身设备（最多 3 把钥匙，任意一台在附近即保持免锁可解，全部离开才自动锁屏），结合协议感知过滤精准筛选随身设备。
- **极速靠近亮屏 & 触碰解锁**：
  - 走近自动亮屏解锁实测约 **0.8～0.9 秒** 进桌面，支持外接显示器深度休眠真亮屏握手检测、走近趋势快测与双达标瞬时命中。
  - 触碰键盘/鼠标解锁支持内核级 `IOHIDSystem` 活动感知、`AXSecureTextField` 焦点探测、自适应显示器刷新率（含 30Hz/50Hz 低刷屏）零丢字帧同步输入、任意长度密码动态清框，以及屏保 Enter 键唤醒专项适配。
- **自由对称距离阈值 & 动态真离开滞回**：解锁与锁屏滑块范围统一为 `-87 ～ -48 dBm`，支持自由设成相等或交叉阈值，并通过“深度离开确认”杜绝边界反复锁解；提供引导式距离校准与 60 秒实时蓝牙信号曲线。
- **蓝牙建连超时自愈与低功耗退避**：为 CoreBluetooth 建连增加 5 秒超时自愈、亮屏/锁屏静默主动抢救与扫描刷新；边缘弱信号握手超时静默不落盘并按 `2s → 5s → 10s` 渐进退避，走近即清零退避秒连；开启夜间免亮屏时段时锁屏轮询自动降频至 `3.0s`，跨出时段自动切回 `1.0s`。

### 智能防误锁与离开策略
- **多维度防误锁**：支持 **看剧/开会防误锁**（IOKit 系统防息屏断言检测）、**播放声音防误锁**（CoreAudio 音频输出检测）、**夜间免亮屏时段**、**严格手动锁屏**，以及支持定时 / 直到下次锁屏 / 手动恢复的临时暂停控制。
- **丰富离开动作与联动**：支持 **仅锁屏 / 锁屏并熄屏 / 启动屏保** 三种离开动作，可选离开自动暂停媒体播放，并支持离座与解锁自动触发 macOS **快捷指令（Shortcuts）**。
- **终端 `sudo` 近场免密（可选，默认关闭）**：基于 macOS 原生 `/etc/pam.d/sudo_local` + 源码现场编译的双架构（`arm64` + `x86_64`）`pam_owlock.so`，按需在设置页开启并安装后，设备在附近时终端 `sudo` 秒过，不在附近自动退回密码输入。

### 界面、严格安全自动更新与分发
- **原生轻量体验**：316pt 居中无边框毛玻璃浮窗、简/繁/英三语本地化、浅色/深色/跟随系统外观、内联设置页与运行日志查看器、本地离线解锁统计、权限失效主动系统通知，待机零周期写盘。
- **零弹窗免重设一键更新 + 严格 ACL 钥匙串接力**：
  - 内置 GitHub Releases（`hurbai/Owlock`）检查、下载与 SHA-256 校验，在独立签名钥匙串（`signer.keychain-db`）中创建 20 年本机固定证书（`Owlock Local Signer`），自动配置 `codesign` 免弹窗分区许可并通过原生 `SecTrustSettingsSetTrustSettings` 写入系统信任。
  - `.dmg` 手动拖入 `/Applications` 首次打开时，在请求蓝牙/辅助功能权限前自动引导完成一次本机证书转正并秒级重启展开主界面；后续应用内升级时，旧版退出前将登录钥匙串开机密码的**严格 ACL 仅接力给刚验签通过的新版 App**（绝不放宽给任何第三方程序），实现无付费苹果开发者账号下 **辅助功能、蓝牙、`codesign` 与开机密码四项全程 0 弹窗、0 重授**。
- **完整分发与开源规范**：提供淡蓝微渐变 Retina 拖拽安装镜像 `Owlock-v1.0.0.dmg`（含圆角蓝色猫头鹰卷标图标）、`Owlock-v1.0.0.zip` 与双文件 SHA-256 校验和，配套一键安装脚本（`scripts/install_owlock.sh`）、无残留彻底卸载脚本（`scripts/uninstall_all.sh`）、通用双架构发版脚本（`scripts/package_release.sh`）、MIT 协议、贡献指南与 Issue 模板。
