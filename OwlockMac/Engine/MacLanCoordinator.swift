import Foundation
import Network
import CryptoKit

/// 轻量级局域网 Bonjour 多机冲突检测与同桌信号协作器：
/// - 发现层：通过 `_owlock._tcp` mDNS TXT 广播脱敏设备指纹（8 位 SHA-256，不广播原始设备名）与活跃连接状态，零服务器、稳态零流量；
/// - 协作层：仅当双方均显式开启「同桌多机信号共享」时，才按需建立局域网直连 TCP 转发 `{fp, rssi}`，绝不传输任何密码或解锁指令。
@MainActor
final class MacLanCoordinator {
    static let serviceType = "_owlock._tcp"
    private static let instanceIdDefaultsKey = OwlockDefaults.Key.lanInstanceId

    struct LocalKeyDescriptor: Equatable {
        let id: UUID
        let name: String
        let fingerprint: String
    }

    struct PeerInfo: Identifiable, Equatable {
        let id: String
        var hostName: String
        var boundKeys: Set<String>
        var connectedKeys: Set<String>
        var relayEnabled: Bool
        var protocolVersion: Int
        var endpoint: NWEndpoint

        static func == (lhs: PeerInfo, rhs: PeerInfo) -> Bool {
            lhs.id == rhs.id
                && lhs.hostName == rhs.hostName
                && lhs.boundKeys == rhs.boundKeys
                && lhs.connectedKeys == rhs.connectedKeys
                && lhs.relayEnabled == rhs.relayEnabled
                && lhs.protocolVersion == rhs.protocolVersion
                && lhs.endpoint == rhs.endpoint
        }
    }

    struct ConflictNotice: Identifiable, Equatable {
        let peerId: String
        let peerHostName: String
        let deviceNames: [String]
        let peerHoldingActiveBLE: Bool
        let peerRelayEnabled: Bool
        let isActivelyRelaying: Bool

        var id: String { peerId }
        var signature: String {
            "\(peerId)|\(deviceNames.sorted().joined(separator: ","))"
        }
    }

    // MARK: - Callbacks

    var onConflictsChanged: (([ConflictNotice]) -> Void)?
    var onPeerHostNamesChanged: ((Set<String>) -> Void)?
    var onRelayedRSSI: ((String, Int, String, String) -> Void)?
    var onRelayedLost: ((String, String) -> Void)?
    var onPeerYieldedBLE: ((String, String) -> Void)?
    var onPeerRequestedBLEProbe: ((String, String) -> Void)?
    var onDiagnosticEvent: ((String, [String], Bool) -> Void)?

    /// 同局域网双机「防串台亮屏 + 礼貌交棒测距（probe）」策略（纯函数，便于单元测试锁定边界）：
    /// - 亮屏稳态下维持「一主一从」零抢蓝牙；
    /// - 锁屏端绝不直接用对端转发信号触发靠近亮屏；当对端信号不贴脸（< -48 dBm）且本机需要确认真实距离时，
    ///   先保持本地 BLE 开放 2 秒（手机亮屏可 0 秒直接并发测距秒解），若仍无本地信号则发轻量 `probe` 请持主端礼貌松手 3.5 秒。
    enum LanProbePolicy {
        /// 对端信号 >= -48 dBm 视为“贴脸”（人正紧贴对端键盘 < ~0.35m），锁屏本机安静让渡不打扰
        static let peerCloseEnoughRSSI: Int = -48
        /// 对端信号 <= -84 dBm 视为极远噪声底（人明显在客厅/跨房间远处，底噪随手抖 ±6 dB），首次探距后不再因底噪抖动反复重探
        static let peerFarFieldQuietRSSI: Int = -84
        /// 锁屏探距窗口内先尝试本地 BLE 的时长（秒），超时无本地信号才发 `probe` 请对端松手
        static let probeLocalWaitSeconds: TimeInterval = 2.0
        /// 单轮锁屏探距窗口上限（秒），超时仍未连上则恢复安静让渡，绝不持续抢蓝牙
        static let probeWindowMaxSeconds: TimeInterval = 5.5
        /// 两次 `probe` 请求 / 响应的最小冷却间隔（秒）
        static let probeCooldownSeconds: TimeInterval = 8.0
        /// 对端信号相对上次探距时发生双向明显位移（|Δ| >= 4 dB），说明人正在走动，允许发起新一轮探距
        static let peerShiftDeltaForReprobe: Int = 4
        /// 持主端主动/被动礼貌松手时长（秒），远低于 15~20s 静默锁屏线，绝不导致持主端误锁
        static let politeYieldDurationSeconds: TimeInterval = 3.5
        /// 持主端主动弱信号让贤的连续持续时长（秒）与冷却（秒）
        static let weakHandoverDurationSeconds: TimeInterval = 2.0
        static let weakHandoverCooldownSeconds: TimeInterval = 15.0
        /// 同局域网持主对端掉线/重启更新或本机被动让渡过期后的接管宽限期（秒）：
        /// 给本机留足一轮独立扫连时间接管蓝牙，避免对端更新重启瞬间导致本机静默误锁
        static let handoverSilenceLockGraceSeconds: TimeInterval = 10.0
        /// 已持主钥匙遇到 iOS 例行 ~66s 断链（通常 0.6~1.5s 自愈重连）时，保持 `connected` 宣称不发 `send_lost` 的宽限（秒）
        static let activeHostReconnectHoldSeconds: TimeInterval = 6.0

        /// 判定某把钥匙是否应列入 Bonjour TXT 的 `activeLocalFingerprints`（`connected=[fp]`）：
        /// - 本机处于主动让渡态时绝不宣称持主；
        /// - 首次宣称持主必须真正处于 GATT `.connected` 且近期有本地读数（`<= 12s`），杜绝单包被动广播虚报；
        /// - 已处于持主态时，在 6 秒重连宽限内保留宣称，避免 0.6s 例行断链瞬间发 `send_lost` 喊醒对端迎头抢连撞车。
        static func shouldPublishActiveLocalKey(
            isTargetConnected: Bool,
            isLanYielded: Bool,
            wasPreviouslyActive: Bool,
            secondsSinceLocalSeen: TimeInterval?
        ) -> Bool {
            guard !isLanYielded, let age = secondsSinceLocalSeen, age >= 0 else { return false }
            if isTargetConnected && age <= 12.0 {
                return true
            }
            return wasPreviouslyActive && age <= activeHostReconnectHoldSeconds
        }

        /// 锁屏待解锁端收到对端转发信号时，是否应保持本机 BLE 开放以便自测真实距离
        static func shouldKeepLocalBLEOpenForLockedProbe(
            isScreenLocked: Bool,
            isApproachArmed: Bool,
            hasConfirmedDeepDeparture: Bool = false,
            peerRSSI: Int,
            lastProbePeerRSSI: Int?,
            probeWindowStart: Date?,
            lastProbeRequestedAt: Date,
            now: Date
        ) -> Bool {
            guard isScreenLocked, isApproachArmed else { return false }
            // 对端已经贴脸，说明人正紧贴对端面前，本机安静让渡
            if peerRSSI >= peerCloseEnoughRSSI {
                return false
            }
            // 若已在当前探距窗口内，允许完整跑完最多 5.5 秒（2s 本地试连 + 3.5s 对端礼貌松手）
            if let start = probeWindowStart {
                return now.timeIntervalSince(start) < probeWindowMaxSeconds
            }
            // 已确认深离开（人在客厅/跨房间远处）且对端仍在极远噪声底（<= -84 dBm）时，
            // 即使此前因静默 30 秒清空过 lastProbePeer，也直接安静让渡，等对端回升 > -84 dBm 再立刻探距
            if hasConfirmedDeepDeparture && peerRSSI <= peerFarFieldQuietRSSI {
                return false
            }
            // 本轮锁屏尚未探过：立即开放探距
            guard let lastPeer = lastProbePeerRSSI else {
                return true
            }
            // 此前已探过且本机较远：
            // 1) 若对端信号仍在极远噪声底（<= -84 dBm），不因远场底噪 ±6 dB 抖动反复重探浪费射频；
            // 2) 当对端信号高于远场底噪（> -84 dBm）且相对上次发生双向明显位移（|Δ| >= 4 dB）且冷却已过时再探一次
            if peerRSSI > peerFarFieldQuietRSSI,
               abs(peerRSSI - lastPeer) >= peerShiftDeltaForReprobe,
               now.timeIntervalSince(lastProbeRequestedAt) >= probeCooldownSeconds {
                return true
            }
            return false
        }

        /// 探距窗口已持续满 2 秒且仍未收到本机真实 BLE 信号时，发 `probe` 请持主端礼貌松手
        static func shouldSendProbeRequest(
            probeWindowStart: Date?,
            lastProbeRequestedAt: Date,
            hasFreshLocalBLE: Bool,
            now: Date
        ) -> Bool {
            guard !hasFreshLocalBLE, let start = probeWindowStart else { return false }
            let elapsed = now.timeIntervalSince(start)
            return elapsed >= probeLocalWaitSeconds
                && elapsed < probeWindowMaxSeconds
                && now.timeIntervalSince(lastProbeRequestedAt) >= probeCooldownSeconds
        }

        /// 持主端收到对端 `probe` 请求时，是否应礼貌松手 3.5 秒
        static func shouldAcceptPeerProbeRequest(
            localRSSI: Int?,
            isHoldingActiveBLE: Bool = true,
            isUserActivelyTypingOrMoving: Bool,
            lastHandoverAt: Date,
            now: Date
        ) -> Bool {
            // 未真正持有活跃 BLE 连接（如仅在被动扫描或 .connecting）时不存在占线问题，无需空让渡断连
            guard isHoldingActiveBLE else { return false }
            guard now.timeIntervalSince(lastHandoverAt) >= probeCooldownSeconds else { return false }
            // 本机用户正敲键盘/动鼠标，或手机已经贴脸（>= -48 dBm），拒绝让渡避免无谓断连
            if isUserActivelyTypingOrMoving {
                return false
            }
            if let localRSSI, localRSSI >= peerCloseEnoughRSSI {
                return false
            }
            return true
        }

        /// 持主端提早主动弱信号让贤线：取 `max(锁屏线 - 2, 解锁线 - 2)`，让人刚从持主端起身走向另一台时就能在 2 秒内交棒
        static func activeWeakHandoverThreshold(unlockThreshold: Double, lockThreshold: Double) -> Double {
            max(lockThreshold - 2.0, unlockThreshold - 2.0)
        }

        /// 持主端是否允许触发「弱信号主动让贤」：
        /// 仅在**亮屏桌面态**、本机**确实持有活跃 BLE 连接**（`.connected`）、用户未操作键鼠且信号低于让贤线时触发；
        /// 锁屏远场交由单次离开只放手 1 次的策略处理，避免在客厅 `-95 dBm` 时每 15 秒循环断连重连。
        static func shouldTriggerActiveWeakHandover(
            isScreenLocked: Bool,
            hasSharedPeer: Bool,
            isHoldingActiveBLE: Bool,
            isUserActivelyTypingOrMoving: Bool,
            filteredRSSI: Int,
            unlockThreshold: Double,
            lockThreshold: Double
        ) -> Bool {
            guard !isScreenLocked, hasSharedPeer, isHoldingActiveBLE, !isUserActivelyTypingOrMoving else {
                return false
            }
            return Double(filteredRSSI) < activeWeakHandoverThreshold(
                unlockThreshold: unlockThreshold,
                lockThreshold: lockThreshold
            )
        }

        /// 锁屏待解锁冲刺保护边距（dB）：本机实测有效信号已进入 `targetRSSI - 4 dB` 且对端未贴脸，或已命中 `hit1` 等待确认时，
        /// 绝不向对端让渡断开本机蓝牙，优先稳稳跑完最后 ~0.5 秒解锁桌面，解锁后再走亮屏主从让渡。
        static let approachSprintProtectMargin: Double = 4.0

        static func shouldProtectLocalBLEForApproachSprint(
            isScreenLocked: Bool,
            isApproachArmed: Bool,
            hasFreshLocalBLE: Bool,
            localEffectiveRSSI: Int?,
            peerRSSI: Int,
            targetRSSI: Double,
            consecutiveApproachHits: Int
        ) -> Bool {
            guard isScreenLocked, isApproachArmed, hasFreshLocalBLE else { return false }
            if consecutiveApproachHits > 0 {
                return true
            }
            if peerRSSI < peerCloseEnoughRSSI,
               let localEffectiveRSSI,
               Double(localEffectiveRSSI) >= targetRSSI - approachSprintProtectMargin {
                return true
            }
            return false
        }

        /// 收到局域网转发信号时，是否应灌入本机信号平滑器与走近状态机：
        /// 锁屏态下若本机已有新鲜本地蓝牙信号且正保持本地开放测距或已有待确认走近命中（`hit1`），
        /// 绝不用对端转发信号覆盖平滑器或清零 `consecutiveApproachHits`。
        static func shouldFeedRelayedSignalIntoLocalState(
            isScreenLocked: Bool,
            hasFreshLocalBLE: Bool,
            keepLocalOpenForProbe: Bool,
            hasPendingApproachHit: Bool
        ) -> Bool {
            if isScreenLocked && hasFreshLocalBLE && (keepLocalOpenForProbe || hasPendingApproachHit) {
                return false
            }
            return true
        }

        /// 判断同局域网中正在持主或中继的对端是否刚刚掉线/松手/重启退出：
        /// - 任一开启共享且正持主（`peerHoldingActiveBLE`）或活跃中继（`isActivelyRelaying`）的对端不再处于该状态；
        /// - 或所有对端均已消失且本机此前正处于局域网让渡态。
        static func didActiveRelayPeerDrop(
            previous: [ConflictNotice],
            current: [ConflictNotice],
            hadYieldedTargets: Bool
        ) -> Bool {
            let prevActiveHolders = Set(previous.filter { $0.peerRelayEnabled && $0.peerHoldingActiveBLE }.map(\.peerId))
            let currActiveHolders = Set(current.filter { $0.peerRelayEnabled && $0.peerHoldingActiveBLE }.map(\.peerId))
            if !prevActiveHolders.subtracting(currActiveHolders).isEmpty {
                return true
            }
            let prevRelaying = Set(previous.filter(\.isActivelyRelaying).map(\.peerId))
            let currRelaying = Set(current.filter(\.isActivelyRelaying).map(\.peerId))
            if !prevRelaying.subtracting(currRelaying).isEmpty {
                return true
            }
            return current.isEmpty && hadYieldedTargets
        }

        /// 亮屏静默自动锁屏是否应因「刚发生局域网主从交接/对端重启」而暂缓：
        /// 仅在开启同局域网信号共享、距最近一次交接/掉线/让渡过期未满 10 秒、且并非所有钥匙都已实测跌破锁屏弱信号线时暂缓；
        /// 若用户确实走远导致所有钥匙都实测跌破锁屏线，仍按正常确认时长锁屏不拖延。
        static func shouldDeferSilenceAutoLockForLanHandover(
            lanRelayActive: Bool,
            sinceHandoverTransition: TimeInterval,
            allKeysExplicitlyWeak: Bool
        ) -> Bool {
            guard lanRelayActive, !allKeysExplicitlyWeak else { return false }
            return sinceHandoverTransition >= 0 && sinceHandoverTransition < handoverSilenceLockGraceSeconds
        }
    }

    /// 就近择优 + 确定性主从仲裁：
    /// 若双方同时连上同一设备，优先由真实信号更强（高 >= 4 dB）的一方持有主蓝牙；信号相近（±3 dB 内）时按稳定 instanceId 仲裁，杜绝乒乓来回切换。
    func shouldYieldBLE(localRSSI: Int?, peerRSSI: Int, toPeerId peerId: String) -> Bool {
        if let localRSSI {
            if peerRSSI >= localRSSI + 4 {
                return true
            }
            if localRSSI >= peerRSSI + 4 {
                return false
            }
        }
        return instanceId > peerId
    }

    // MARK: - Configuration & State

    private let instanceId: String
    private let localHostName: String

    private(set) var discoveryEnabled: Bool = false
    private(set) var relayEnabled: Bool = false

    private var localKeys: [LocalKeyDescriptor] = []
    private var activeLocalFingerprints: Set<String> = []
    private var lastPublishedTXTSignature: String = ""

    private var listener: NWListener?
    private var browser: NWBrowser?

    private var peers: [String: PeerInfo] = [:]
    private var lastPeerHostNames: Set<String> = []
    private var lastConflicts: [ConflictNotice] = []
    private var loggedConflictSignatures: Set<String> = []
    private var loggedRelayConnectedPeers: Set<String> = []

    // 作为信号提供方（Server）：记录订阅本机信号的同桌对端
    private final class IncomingSubscriber {
        let id: ObjectIdentifier
        let connection: NWConnection
        var peerId: String = ""
        var subscribedKeys: Set<String> = []
        var buffer = Data()

        init(connection: NWConnection) {
            self.id = ObjectIdentifier(connection)
            self.connection = connection
        }
    }
    private var incomingSubscribers: [ObjectIdentifier: IncomingSubscriber] = [:]
    private var lastRelaySendAt: [String: Date] = [:]
    private var latestLocalRSSI: [String: (rssi: Int, timestamp: Date)] = [:]

    // 作为信号接收方（Client）：按需连向正在持有活跃 BLE 的同桌对端
    private final class OutgoingSubscription {
        let peerId: String
        let peerHostName: String
        let endpoint: NWEndpoint
        let connection: NWConnection
        var subscribedKeys: Set<String>
        var buffer = Data()
        var isReady = false
        let createdAt = Date()
        var lastDataReceivedAt = Date()
        var pendingPingSentAt: Date? = nil

        init(peerId: String, peerHostName: String, endpoint: NWEndpoint, connection: NWConnection, keys: Set<String>) {
            self.peerId = peerId
            self.peerHostName = peerHostName
            self.endpoint = endpoint
            self.connection = connection
            self.subscribedKeys = keys
        }
    }
    private var outgoingSubscriptions: [String: OutgoingSubscription] = [:]
    private var retryTimers: [String: Timer] = [:]
    private var listenerRetryTimer: Timer?
    private var browserRetryTimer: Timer?
    private var listenerRetryAttempt: Int = 0
    private var browserRetryAttempt: Int = 0
    private static let bonjourRetryDelays: [TimeInterval] = [2.0, 5.0, 15.0]

    init(instanceId overrideInstanceId: String? = nil) {
        if let overrideInstanceId, !overrideInstanceId.isEmpty {
            self.instanceId = overrideInstanceId
        } else if let saved = UserDefaults.standard.string(forKey: Self.instanceIdDefaultsKey), saved.count == 8 {
            self.instanceId = saved
        } else {
            let generated = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(8))
            UserDefaults.standard.set(generated, forKey: Self.instanceIdDefaultsKey)
            self.instanceId = generated
        }
        let rawHost = Host.current().localizedName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallback = ProcessInfo.processInfo.hostName.replacingOccurrences(of: ".local", with: "")
        let chosen = (rawHost?.isEmpty == false ? rawHost! : fallback)
        self.localHostName = Self.truncateUTF8(chosen.isEmpty ? "Mac" : chosen, maxBytes: 36)
    }

    deinit {
        listenerRetryTimer?.invalidate()
        browserRetryTimer?.invalidate()
        for timer in retryTimers.values {
            timer.invalidate()
        }
        for sub in outgoingSubscriptions.values {
            sub.connection.cancel()
        }
        for sub in incomingSubscribers.values {
            sub.connection.cancel()
        }
        browser?.cancel()
        listener?.cancel()
    }

    // MARK: - Public API

    /// 为设备名生成脱敏 8 位十六进制指纹（忽略泛化占位名，防止误报冲突）
    static func fingerprint(for deviceName: String) -> String? {
        let normalized = deviceName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty else { return nil }
        let genericNames: Set<String> = [
            "未知设备", "未知裝置", "unknown", "unknown device",
            "apple device", "bluetooth device",
            "iphone", "apple watch", "ipad"
        ]
        if genericNames.contains(normalized) {
            return nil
        }
        let digest = SHA256.hash(data: Data("owlock-key-v1:\(normalized)".utf8))
        return digest.prefix(4).map { String(format: "%02x", $0) }.joined()
    }

    func configure(discoveryEnabled: Bool, relayEnabled: Bool) {
        let effectiveRelay = discoveryEnabled && relayEnabled
        let changed = (self.discoveryEnabled != discoveryEnabled) || (self.relayEnabled != effectiveRelay)
        self.discoveryEnabled = discoveryEnabled
        self.relayEnabled = effectiveRelay

        if !discoveryEnabled {
            stop(resetLogDedup: true)
            return
        }
        if !effectiveRelay {
            tearDownAllRelayConnections(resetLogDedup: true)
        }
        syncServiceLifecycle()
        if changed {
            refreshPublishedTXTIfNeeded()
            recomputeConflictsAndRelay()
        }
    }

    func updateLocalKeys(_ keys: [LocalKeyDescriptor], activeLocalFingerprints: Set<String>) {
        let keysChanged = (keys != self.localKeys)
        let activeChanged = (activeLocalFingerprints != self.activeLocalFingerprints)
        guard keysChanged || activeChanged else { return }

        self.localKeys = keys
        self.activeLocalFingerprints = activeLocalFingerprints

        let validFPs = Set(keys.map { $0.fingerprint })
        latestLocalRSSI = latestLocalRSSI.filter { validFPs.contains($0.key) }

        syncServiceLifecycle()
        refreshPublishedTXTIfNeeded()
        recomputeConflictsAndRelay()
    }

    /// 本地真实 BLE 收到新信号时调用：若有同桌对端订阅了此设备且本机已开启共享，立即低延迟转发（每秒最多 1 次）
    func publishLocalRSSI(fingerprint: String, rssi: Int) {
        let now = Date()
        latestLocalRSSI[fingerprint] = (rssi, now)

        guard discoveryEnabled, relayEnabled, !incomingSubscribers.isEmpty else { return }
        if let lastSent = lastRelaySendAt[fingerprint], now.timeIntervalSince(lastSent) < 0.9 {
            return
        }
        let matching = incomingSubscribers.values.filter { $0.subscribedKeys.contains(fingerprint) }
        guard !matching.isEmpty else { return }
        lastRelaySendAt[fingerprint] = now

        let payload = "{\"type\":\"rssi\",\"fp\":\"\(fingerprint)\",\"rssi\":\(rssi)}\n"
        guard let data = payload.data(using: .utf8) else { return }
        for sub in matching {
            sub.connection.send(content: data, completion: .idempotent)
        }
    }

    /// 本机真实 BLE 长时间静默或链路断开时通知订阅者，确保同桌另一台 Mac 同样按时锁屏
    func publishLocalKeyLost(fingerprint: String) {
        latestLocalRSSI.removeValue(forKey: fingerprint)
        guard discoveryEnabled, relayEnabled, !incomingSubscribers.isEmpty else { return }
        let matching = incomingSubscribers.values.filter { $0.subscribedKeys.contains(fingerprint) }
        guard !matching.isEmpty else { return }

        let payload = "{\"type\":\"lost\",\"fp\":\"\(fingerprint)\"}\n"
        guard let data = payload.data(using: .utf8) else { return }
        DebugTrace.shared.log("LAN_NET", "send_lost fp=\(fingerprint) subs=\(matching.count)")
        for sub in matching {
            sub.connection.send(content: data, completion: .idempotent)
        }
    }

    /// 主机信号持续变弱时主动让贤：通知已订阅的同局域网对端立刻尝试就近接管蓝牙
    func publishLocalKeyYield(fingerprint: String) {
        guard discoveryEnabled, relayEnabled, !incomingSubscribers.isEmpty else { return }
        let matching = incomingSubscribers.values.filter { $0.subscribedKeys.contains(fingerprint) }
        guard !matching.isEmpty else { return }

        let payload = "{\"type\":\"yield\",\"fp\":\"\(fingerprint)\"}\n"
        guard let data = payload.data(using: .utf8) else { return }
        DebugTrace.shared.log("LAN_NET", "send_yield fp=\(fingerprint) subs=\(matching.count)")
        for sub in matching {
            sub.connection.send(content: data, completion: .idempotent)
        }
    }

    /// 锁屏待解锁端请求持主对端礼貌松手 3.5 秒以便自测真实距离（向下兼容旧版，旧版收到未知 type 会安全忽略）
    func requestPeerBLEProbe(fingerprint: String, toPeerId peerId: String) {
        guard discoveryEnabled, relayEnabled,
              let sub = outgoingSubscriptions[peerId],
              sub.isReady else { return }
        let payload = "{\"type\":\"probe\",\"fp\":\"\(fingerprint)\"}\n"
        guard let data = payload.data(using: .utf8) else { return }
        DebugTrace.shared.log("LAN_NET", "send_probe fp=\(fingerprint) peer=\(sub.peerHostName) peerId=\(peerId)")
        sub.connection.send(content: data, completion: .idempotent)
    }

    /// 收到锁屏键鼠唤醒但本机暂无新鲜信号时调用：主动向同局域网共享对端请求立即回传最新缓存信号，若 TCP 未就绪/心跳已超时则立刻重建连接
    func requestImmediateRefresh() {
        guard discoveryEnabled, relayEnabled else { return }
        let now = Date()
        let pingData = Data("{\"type\":\"ping\"}\n".utf8)
        var needRecompute = false

        for (peerId, sub) in Array(outgoingSubscriptions) {
            let pingTimedOut = sub.pendingPingSentAt.map { now.timeIntervalSince($0) >= 4.0 } ?? false
            if !sub.isReady || pingTimedOut {
                if !sub.isReady {
                    DebugTrace.shared.log(
                        "LAN_NET",
                        "prepare_timeout src=refresh peer=\(sub.peerHostName) peerId=\(peerId) age=\(String(format: "%.1f", now.timeIntervalSince(sub.createdAt)))s"
                    )
                } else {
                    DebugTrace.shared.log(
                        "LAN_NET",
                        "ping_timeout src=refresh peer=\(sub.peerHostName) peerId=\(peerId) wait=\(String(format: "%.1f", sub.pendingPingSentAt.map { now.timeIntervalSince($0) } ?? 0))s"
                    )
                }
                sub.connection.cancel()
                outgoingSubscriptions.removeValue(forKey: peerId)
                retryTimers[peerId]?.invalidate()
                retryTimers.removeValue(forKey: peerId)
                needRecompute = true
            } else {
                if peers[peerId]?.protocolVersion ?? 1 >= 2, sub.pendingPingSentAt == nil {
                    sub.pendingPingSentAt = now
                }
                DebugTrace.shared.logThrottled(
                    key: "lan_net.ping_sent.refresh.\(peerId)",
                    minInterval: 2.0,
                    category: "LAN_NET",
                    "ping_sent src=refresh peer=\(sub.peerHostName) peerId=\(peerId) proto=v\(peers[peerId]?.protocolVersion ?? 1)"
                )
                sub.connection.send(content: pingData, completion: .idempotent)
            }
        }
        // 若存在应共享但尚未建连的对端（例如刚退避等待中），立刻取消退避并拉起连接
        let localFPs = Set(localKeys.map { $0.fingerprint })
        for peer in peers.values where peer.relayEnabled && !localFPs.isDisjoint(with: peer.boundKeys) {
            if outgoingSubscriptions[peer.id] == nil {
                retryTimers[peer.id]?.invalidate()
                retryTimers.removeValue(forKey: peer.id)
                needRecompute = true
            }
        }
        if needRecompute {
            recomputeConflictsAndRelay()
        }
    }

    /// 定期巡检：清理卡在 `.preparing/.waiting` 超过 6 秒的连接；对已就绪连接先发轻量 `ping`/`pong` 心跳确认，仅在心跳真正超时后再重建，避免蓝牙短暂静默误杀正常 TCP
    func checkConnectionHealth(now: Date = Date()) {
        guard discoveryEnabled, relayEnabled else { return }
        let pingData = Data("{\"type\":\"ping\"}\n".utf8)
        var needRecompute = false

        for (peerId, sub) in Array(outgoingSubscriptions) {
            let peer = peers[peerId]
            let peerHolding = peer?.connectedKeys.isEmpty == false
            let supportsPong = (peer?.protocolVersion ?? 1) >= 2

            if !sub.isReady {
                if now.timeIntervalSince(sub.createdAt) > 6.0 {
                    DebugTrace.shared.log(
                        "LAN_NET",
                        "prepare_timeout src=health peer=\(sub.peerHostName) peerId=\(peerId) age=\(String(format: "%.1f", now.timeIntervalSince(sub.createdAt)))s"
                    )
                    sub.connection.cancel()
                    outgoingSubscriptions.removeValue(forKey: peerId)
                    retryTimers[peerId]?.invalidate()
                    retryTimers.removeValue(forKey: peerId)
                    needRecompute = true
                }
                continue
            }

            if supportsPong {
                if let pingSentAt = sub.pendingPingSentAt {
                    if now.timeIntervalSince(pingSentAt) >= 5.0 {
                        DebugTrace.shared.log(
                            "LAN_NET",
                            "ping_timeout src=health peer=\(sub.peerHostName) peerId=\(peerId) wait=\(String(format: "%.1f", now.timeIntervalSince(pingSentAt)))s"
                        )
                        sub.connection.cancel()
                        outgoingSubscriptions.removeValue(forKey: peerId)
                        retryTimers[peerId]?.invalidate()
                        retryTimers.removeValue(forKey: peerId)
                        needRecompute = true
                    }
                } else {
                    let probeAfter: TimeInterval = peerHolding ? 12.0 : 45.0
                    if now.timeIntervalSince(sub.lastDataReceivedAt) >= probeAfter {
                        sub.pendingPingSentAt = now
                        DebugTrace.shared.log(
                            "LAN_NET",
                            "ping_sent src=health peer=\(sub.peerHostName) peerId=\(peerId) idle=\(String(format: "%.1f", now.timeIntervalSince(sub.lastDataReceivedAt)))s holding=\(peerHolding)"
                        )
                        sub.connection.send(content: pingData, completion: .idempotent)
                    }
                }
            } else {
                // 兼容旧版（v1，不回 pong）对端：留足高于 12 秒 activeFPs 窗口 + Bonjour 传播延迟的宽限，不误杀静默连接
                if peerHolding && now.timeIntervalSince(sub.lastDataReceivedAt) > 20.0 {
                    DebugTrace.shared.log(
                        "LAN_NET",
                        "v1_stale_timeout peer=\(sub.peerHostName) peerId=\(peerId) idle=\(String(format: "%.1f", now.timeIntervalSince(sub.lastDataReceivedAt)))s"
                    )
                    sub.connection.cancel()
                    outgoingSubscriptions.removeValue(forKey: peerId)
                    retryTimers[peerId]?.invalidate()
                    retryTimers.removeValue(forKey: peerId)
                    needRecompute = true
                }
            }
        }

        let localFPs = Set(localKeys.map { $0.fingerprint })
        for peer in peers.values where peer.relayEnabled && !localFPs.isDisjoint(with: peer.boundKeys) {
            if outgoingSubscriptions[peer.id] == nil && retryTimers[peer.id] == nil {
                needRecompute = true
            }
        }
        if needRecompute {
            recomputeConflictsAndRelay()
        }
    }

    func stop(resetLogDedup: Bool = true) {
        tearDownAllRelayConnections(resetLogDedup: resetLogDedup)
        listenerRetryTimer?.invalidate()
        listenerRetryTimer = nil
        browserRetryTimer?.invalidate()
        browserRetryTimer = nil
        listenerRetryAttempt = 0
        browserRetryAttempt = 0
        browser?.cancel()
        browser = nil
        listener?.cancel()
        listener = nil
        peers.removeAll()
        if resetLogDedup {
            loggedConflictSignatures.removeAll()
            loggedRelayConnectedPeers.removeAll()
        }
        if !lastPeerHostNames.isEmpty {
            lastPeerHostNames = []
            onPeerHostNamesChanged?([])
        }
        lastPublishedTXTSignature = ""
        if !lastConflicts.isEmpty {
            lastConflicts = []
            onConflictsChanged?([])
        }
    }

    // MARK: - Bonjour Lifecycle

    private func syncServiceLifecycle() {
        guard discoveryEnabled, !localKeys.isEmpty else {
            if listener != nil || browser != nil {
                // 仅因切换/重绑设备临时清空 localKeys 时，保留同会话日志去重记录，避免重选同一设备重复刷出冲突与建连日志
                stop(resetLogDedup: !discoveryEnabled)
            }
            return
        }
        if listener == nil {
            startListener()
        }
        if browser == nil {
            startBrowser()
        }
    }

    private func buildTXTRecord() -> (record: NWTXTRecord, signature: String) {
        let boundStr = localKeys.map { $0.fingerprint }.sorted().joined(separator: ",")
        let activeStr = activeLocalFingerprints.sorted().joined(separator: ",")
        let relayFlag = relayEnabled ? "1" : "0"
        let sig = "\(boundStr)|\(activeStr)|\(relayFlag)"

        var txt = NWTXTRecord()
        txt["v"] = "2"
        txt["id"] = instanceId
        txt["h"] = localHostName
        txt["k"] = boundStr
        txt["c"] = activeStr
        txt["r"] = relayFlag
        return (txt, sig)
    }

    private func refreshPublishedTXTIfNeeded() {
        guard let listener else { return }
        let (txt, sig) = buildTXTRecord()
        guard sig != lastPublishedTXTSignature else { return }
        lastPublishedTXTSignature = sig
        listener.service = NWListener.Service(
            name: "owlock-\(instanceId)",
            type: Self.serviceType,
            domain: nil,
            txtRecord: txt
        )
    }

    private static func makeKeepaliveTCPParameters() -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 15
        tcp.keepaliveInterval = 5
        tcp.keepaliveCount = 3
        let params = NWParameters(tls: nil, tcp: tcp)
        params.includePeerToPeer = false
        return params
    }

    private func startListener() {
        let params = Self.makeKeepaliveTCPParameters()
        guard let newListener = try? NWListener(using: params) else { return }

        let (txt, sig) = buildTXTRecord()
        lastPublishedTXTSignature = sig
        newListener.service = NWListener.Service(
            name: "owlock-\(instanceId)",
            type: Self.serviceType,
            domain: nil,
            txtRecord: txt
        )
        newListener.stateUpdateHandler = { [weak self] state in
            MainActor.assumeIsolated {
                guard let self else { return }
                switch state {
                case .ready:
                    self.listenerRetryAttempt = 0
                    self.listenerRetryTimer?.invalidate()
                    self.listenerRetryTimer = nil
                case .failed(let error):
                    DebugTrace.shared.log("LAN_NET", "listener_failed err=\(Self.briefError(error))")
                    self.listener?.cancel()
                    self.listener = nil
                    self.scheduleBonjourRecovery(isListener: true)
                default:
                    break
                }
            }
        }
        newListener.newConnectionHandler = { [weak self] conn in
            MainActor.assumeIsolated {
                self?.handleIncomingConnection(conn)
            }
        }
        newListener.start(queue: .main)
        listener = newListener
    }

    private func startBrowser() {
        let params = NWParameters()
        params.includePeerToPeer = false
        let descriptor = NWBrowser.Descriptor.bonjourWithTXTRecord(type: Self.serviceType, domain: nil)
        let newBrowser = NWBrowser(for: descriptor, using: params)
        newBrowser.stateUpdateHandler = { [weak self] state in
            MainActor.assumeIsolated {
                guard let self else { return }
                switch state {
                case .ready:
                    self.browserRetryAttempt = 0
                    self.browserRetryTimer?.invalidate()
                    self.browserRetryTimer = nil
                case .failed(let error):
                    DebugTrace.shared.log("LAN_NET", "browser_failed err=\(Self.briefError(error))")
                    self.browser?.cancel()
                    self.browser = nil
                    self.scheduleBonjourRecovery(isListener: false)
                default:
                    break
                }
            }
        }
        newBrowser.browseResultsChangedHandler = { [weak self] results, _ in
            MainActor.assumeIsolated {
                self?.handleBrowseResults(results)
            }
        }
        newBrowser.start(queue: .main)
        browser = newBrowser
    }

    private func scheduleBonjourRecovery(isListener: Bool) {
        guard discoveryEnabled, !localKeys.isEmpty else { return }
        if isListener {
            listenerRetryTimer?.invalidate()
            let idx = min(listenerRetryAttempt, Self.bonjourRetryDelays.count - 1)
            let delay = Self.bonjourRetryDelays[idx]
            listenerRetryAttempt += 1
            DebugTrace.shared.log("LAN_NET", "listener_retry_scheduled delay=\(String(format: "%.0f", delay))s attempt=\(listenerRetryAttempt)")
            listenerRetryTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.listenerRetryTimer = nil
                    if self.discoveryEnabled && !self.localKeys.isEmpty && self.listener == nil {
                        self.startListener()
                    }
                }
            }
        } else {
            browserRetryTimer?.invalidate()
            let idx = min(browserRetryAttempt, Self.bonjourRetryDelays.count - 1)
            let delay = Self.bonjourRetryDelays[idx]
            browserRetryAttempt += 1
            DebugTrace.shared.log("LAN_NET", "browser_retry_scheduled delay=\(String(format: "%.0f", delay))s attempt=\(browserRetryAttempt)")
            browserRetryTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.browserRetryTimer = nil
                    if self.discoveryEnabled && !self.localKeys.isEmpty && self.browser == nil {
                        self.startBrowser()
                    }
                }
            }
        }
    }

    private func handleBrowseResults(_ results: Set<NWBrowser.Result>) {
        var nextPeers: [String: PeerInfo] = [:]

        for result in results {
            guard case .bonjour(let txt) = result.metadata else { continue }
            guard let peerId = txt["id"], !peerId.isEmpty, peerId != instanceId else { continue }

            let hostName = txt["h"].flatMap { $0.isEmpty ? nil : $0 } ?? "Mac"
            let bound = Self.parseCSVSet(txt["k"])
            let connected = Self.parseCSVSet(txt["c"])
            let peerRelay = (txt["r"] == "1")
            let protoVer = txt["v"].flatMap { Int($0) } ?? 1

            nextPeers[peerId] = PeerInfo(
                id: peerId,
                hostName: hostName,
                boundKeys: bound,
                connectedKeys: connected,
                relayEnabled: peerRelay,
                protocolVersion: protoVer,
                endpoint: result.endpoint
            )
        }

        if nextPeers != peers {
            if DebugTrace.shared.isEnabled {
                let previousPeers = peers
                for (peerId, peer) in nextPeers.sorted(by: { $0.key < $1.key }) {
                    if let prev = previousPeers[peerId] {
                        if prev.connectedKeys != peer.connectedKeys || prev.relayEnabled != peer.relayEnabled {
                            DebugTrace.shared.log(
                                "LAN_NET",
                                "peer_updated host=\(peer.hostName) peerId=\(peer.id) proto=v\(peer.protocolVersion) relay=\(peer.relayEnabled) bound=[\(peer.boundKeys.sorted().joined(separator: ","))] connected=[\(peer.connectedKeys.sorted().joined(separator: ","))]"
                            )
                        }
                    } else {
                        DebugTrace.shared.log(
                            "LAN_NET",
                            "peer_discovered host=\(peer.hostName) peerId=\(peer.id) proto=v\(peer.protocolVersion) relay=\(peer.relayEnabled) bound=[\(peer.boundKeys.sorted().joined(separator: ","))] connected=[\(peer.connectedKeys.sorted().joined(separator: ","))]"
                        )
                    }
                }
                for (peerId, prev) in previousPeers.sorted(by: { $0.key < $1.key }) where nextPeers[peerId] == nil {
                    DebugTrace.shared.log(
                        "LAN_NET",
                        "peer_removed host=\(prev.hostName) peerId=\(prev.id) proto=v\(prev.protocolVersion) relay=\(prev.relayEnabled) bound=[\(prev.boundKeys.sorted().joined(separator: ","))] connected=[\(prev.connectedKeys.sorted().joined(separator: ","))]"
                    )
                }
            }
            peers = nextPeers
            let hostNames = Set(nextPeers.values.map { $0.hostName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }.filter { !$0.isEmpty })
            if hostNames != lastPeerHostNames {
                lastPeerHostNames = hostNames
                onPeerHostNamesChanged?(hostNames)
            }
            recomputeConflictsAndRelay()
        }
    }

    private func recomputeConflictsAndRelay() {
        let localByFP = Dictionary(grouping: localKeys, by: { $0.fingerprint })
        let localFPs = Set(localByFP.keys)

        var notices: [ConflictNotice] = []
        var desiredSubscriptions: [String: (peer: PeerInfo, keys: Set<String>)] = [:]

        for peer in peers.values.sorted(by: { $0.hostName < $1.hostName }) {
            let overlap = localFPs.intersection(peer.boundKeys)
            guard !overlap.isEmpty else { continue }

            let matchedNames = overlap.sorted().compactMap { localByFP[$0]?.first?.name }
            let peerActiveOverlap = overlap.intersection(peer.connectedKeys)
            let peerHolding = !peerActiveOverlap.isEmpty

            // 只要双方均已开启同局域网信号共享且绑定同一设备，即预先保持轻量长连接待命（空闲 0 流量），
            // 避免蓝牙在两台 Mac 间切换时临时建连慢 10+ 秒撞上 15 秒离桌锁屏线导致“误锁后秒解”
            let shouldSubscribe = relayEnabled && peer.relayEnabled
            if shouldSubscribe {
                desiredSubscriptions[peer.id] = (peer, overlap)
            }

            let isRelaying = shouldSubscribe && peerHolding && (outgoingSubscriptions[peer.id]?.isReady == true)
            let notice = ConflictNotice(
                peerId: peer.id,
                peerHostName: peer.hostName,
                deviceNames: matchedNames,
                peerHoldingActiveBLE: peerHolding,
                peerRelayEnabled: peer.relayEnabled,
                isActivelyRelaying: isRelaying
            )
            notices.append(notice)

            if !loggedConflictSignatures.contains(notice.signature) {
                loggedConflictSignatures.insert(notice.signature)
                let joined = matchedNames.joined(separator: "、")
                if peerHolding {
                    onDiagnosticEvent?("log.lan.peer_connected", [peer.hostName, joined], true)
                } else {
                    onDiagnosticEvent?("log.lan.peer_bound", [peer.hostName, joined], false)
                }
            }
        }

        // 同步按需 TCP 订阅（只连真正需要且双方同意协作的对端）
        syncOutgoingSubscriptions(desired: desiredSubscriptions)

        // 刷新最新的 isActivelyRelaying 状态
        let finalized = notices.map { n in
            ConflictNotice(
                peerId: n.peerId,
                peerHostName: n.peerHostName,
                deviceNames: n.deviceNames,
                peerHoldingActiveBLE: n.peerHoldingActiveBLE,
                peerRelayEnabled: n.peerRelayEnabled,
                isActivelyRelaying: desiredSubscriptions[n.peerId] != nil && n.peerHoldingActiveBLE && (outgoingSubscriptions[n.peerId]?.isReady == true)
            )
        }

        if finalized != lastConflicts {
            lastConflicts = finalized
            onConflictsChanged?(finalized)
        }
    }

    // MARK: - Relay Server (Outgoing Signals to Same-Desk Peers)

    private func handleIncomingConnection(_ connection: NWConnection) {
        guard discoveryEnabled, relayEnabled else {
            connection.cancel()
            return
        }
        // 仅允许最多 4 个局域网同桌订阅端，避免异常连接堆积
        guard incomingSubscribers.count < 4 else {
            connection.cancel()
            return
        }

        let subscriber = IncomingSubscriber(connection: connection)
        let subId = subscriber.id
        incomingSubscribers[subId] = subscriber

        connection.stateUpdateHandler = { [weak self] state in
            MainActor.assumeIsolated {
                guard let self, let sub = self.incomingSubscribers[subId] else { return }
                switch state {
                case .ready:
                    self.receiveFromIncomingSubscriber(subId: sub.id)
                case .failed(let error):
                    DebugTrace.shared.log(
                        "LAN_NET",
                        "server_sub_failed peerId=\(sub.peerId.isEmpty ? "unknown" : sub.peerId) err=\(Self.briefError(error))"
                    )
                    self.incomingSubscribers.removeValue(forKey: subId)
                case .cancelled:
                    DebugTrace.shared.log(
                        "LAN_NET",
                        "server_sub_closed peerId=\(sub.peerId.isEmpty ? "unknown" : sub.peerId) reason=cancelled"
                    )
                    self.incomingSubscribers.removeValue(forKey: subId)
                default:
                    break
                }
            }
        }
        connection.start(queue: .main)
    }

    private func receiveFromIncomingSubscriber(subId: ObjectIdentifier) {
        guard let sub = incomingSubscribers[subId] else { return }
        sub.connection.receive(minimumIncompleteLength: 1, maximumLength: 2048) { [weak self] data, _, isComplete, error in
            MainActor.assumeIsolated {
                guard let self, let currentSub = self.incomingSubscribers[subId] else { return }
                if let data, !data.isEmpty {
                    currentSub.buffer.append(data)
                    if currentSub.buffer.count > 4096 {
                        DebugTrace.shared.log(
                            "LAN_NET",
                            "server_sub_closed peerId=\(currentSub.peerId.isEmpty ? "unknown" : currentSub.peerId) reason=buffer_overflow"
                        )
                        currentSub.connection.cancel()
                        self.incomingSubscribers.removeValue(forKey: subId)
                        return
                    }
                    self.drainIncomingLines(for: currentSub)
                }
                if isComplete || error != nil {
                    DebugTrace.shared.log(
                        "LAN_NET",
                        "server_sub_closed peerId=\(currentSub.peerId.isEmpty ? "unknown" : currentSub.peerId) eof=\(isComplete) err=\(error.map { Self.briefError($0) } ?? "none")"
                    )
                    currentSub.connection.cancel()
                    self.incomingSubscribers.removeValue(forKey: subId)
                } else if self.relayEnabled {
                    self.receiveFromIncomingSubscriber(subId: subId)
                } else {
                    DebugTrace.shared.log(
                        "LAN_NET",
                        "server_sub_closed peerId=\(currentSub.peerId.isEmpty ? "unknown" : currentSub.peerId) reason=relay_disabled"
                    )
                    currentSub.connection.cancel()
                    self.incomingSubscribers.removeValue(forKey: subId)
                }
            }
        }
    }

    /// 入站订阅一阶段校验（无协议变更）：
    /// 仅允许 Bonjour 已发现、同样启用了中继、且 `boundKeys` 与本机存在交集的对端订阅交集内的指纹集合。
    static func validatedIncomingSubscriptionKeys(
        peerId: String,
        requestedKeys: [String],
        localKeys: Set<String>,
        knownPeers: [String: PeerInfo]
    ) -> Set<String>? {
        guard !peerId.isEmpty,
              let peer = knownPeers[peerId],
              peer.relayEnabled else {
            return nil
        }
        let sharedKeys = localKeys.intersection(peer.boundKeys)
        let allowed = Set(requestedKeys).intersection(sharedKeys)
        return allowed.isEmpty ? nil : allowed
    }

    private func drainIncomingLines(for sub: IncomingSubscriber) {
        while let newlineIndex = sub.buffer.firstIndex(of: 0x0A) {
            let lineData = sub.buffer.prefix(upTo: newlineIndex)
            sub.buffer.removeSubrange(...newlineIndex)
            guard !lineData.isEmpty,
                  let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
                  let type = obj["type"] as? String else { continue }

            if type == "sub", let reqKeys = obj["keys"] as? [String] {
                let peerId = (obj["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let localFPs = Set(localKeys.map { $0.fingerprint })
                guard let allowed = Self.validatedIncomingSubscriptionKeys(
                    peerId: peerId,
                    requestedKeys: reqKeys,
                    localKeys: localFPs,
                    knownPeers: peers
                ) else {
                    DebugTrace.shared.log(
                        "LAN_NET",
                        "server_sub_rejected peerId=\(peerId.isEmpty ? "unknown" : peerId) known=\(peers[peerId] != nil) reqKeys=\(reqKeys.count)"
                    )
                    sub.connection.cancel()
                    incomingSubscribers.removeValue(forKey: sub.id)
                    return
                }
                // 每个对端仅保留 1 条活跃入站订阅：若同 peerId 存在旧连接（如对端刚重连），主动回收旧槽位防止占满 4 个上限
                for (existingId, existingSub) in incomingSubscribers where existingId != sub.id && existingSub.peerId == peerId {
                    DebugTrace.shared.log("LAN_NET", "server_sub_replaced_stale peerId=\(peerId)")
                    existingSub.connection.cancel()
                    incomingSubscribers.removeValue(forKey: existingId)
                }
                sub.peerId = peerId
                sub.subscribedKeys = allowed
                DebugTrace.shared.log(
                    "LAN_NET",
                    "server_subscribed peerId=\(sub.peerId) keysCount=\(allowed.count)"
                )
                pushCachedRSSI(to: sub)
                sendPong(to: sub)
            } else if type == "ping", !sub.subscribedKeys.isEmpty {
                pushCachedRSSI(to: sub)
                sendPong(to: sub)
            } else if type == "probe",
                      let fp = obj["fp"] as? String,
                      sub.subscribedKeys.contains(fp),
                      let peer = peers[sub.peerId] {
                onPeerRequestedBLEProbe?(fp, peer.hostName)
            }
        }
    }

    private func sendPong(to sub: IncomingSubscriber) {
        let payload = Data("{\"type\":\"pong\"}\n".utf8)
        sub.connection.send(content: payload, completion: .idempotent)
    }

    private func pushCachedRSSI(to sub: IncomingSubscriber) {
        let now = Date()
        for fp in sub.subscribedKeys {
            if let cached = latestLocalRSSI[fp], now.timeIntervalSince(cached.timestamp) <= 4.0 {
                let msg = "{\"type\":\"rssi\",\"fp\":\"\(fp)\",\"rssi\":\(cached.rssi)}\n"
                if let payload = msg.data(using: .utf8) {
                    sub.connection.send(content: payload, completion: .idempotent)
                }
            }
        }
    }

    // MARK: - Relay Client (Receiving Signals from Same-Desk Peer)

    private func syncOutgoingSubscriptions(desired: [String: (peer: PeerInfo, keys: Set<String>)]) {
        // 移除不再需要的订阅
        for peerId in Array(outgoingSubscriptions.keys) where desired[peerId] == nil {
            outgoingSubscriptions[peerId]?.connection.cancel()
            outgoingSubscriptions.removeValue(forKey: peerId)
            retryTimers[peerId]?.invalidate()
            retryTimers.removeValue(forKey: peerId)
        }

        // 建立或更新需要的订阅（若对端 Bonjour 端点已变更则立即切换重连；若正处于失败退避计时中，待退避到期后再重连）
        for (peerId, target) in desired {
            if let existing = outgoingSubscriptions[peerId] {
                if existing.endpoint != target.peer.endpoint {
                    DebugTrace.shared.log("LAN_NET", "client_endpoint_changed peer=\(target.peer.hostName) peerId=\(peerId)")
                    existing.connection.cancel()
                    outgoingSubscriptions.removeValue(forKey: peerId)
                    retryTimers[peerId]?.invalidate()
                    retryTimers.removeValue(forKey: peerId)
                } else {
                    if existing.subscribedKeys != target.keys {
                        existing.subscribedKeys = target.keys
                        if existing.isReady {
                            sendSubscribePacket(to: existing)
                        }
                    }
                    continue
                }
            }
            if retryTimers[peerId] != nil {
                continue
            }
            openOutgoingSubscription(peer: target.peer, keys: target.keys)
        }
    }

    private func openOutgoingSubscription(peer: PeerInfo, keys: Set<String>) {
        retryTimers[peer.id]?.invalidate()
        retryTimers.removeValue(forKey: peer.id)

        let params = Self.makeKeepaliveTCPParameters()
        let conn = NWConnection(to: peer.endpoint, using: params)
        let sub = OutgoingSubscription(
            peerId: peer.id,
            peerHostName: peer.hostName,
            endpoint: peer.endpoint,
            connection: conn,
            keys: keys
        )
        let peerId = peer.id
        let peerHostName = peer.hostName
        let connId = ObjectIdentifier(conn)
        outgoingSubscriptions[peerId] = sub

        conn.stateUpdateHandler = { [weak self] state in
            MainActor.assumeIsolated {
                guard let self,
                      let current = self.outgoingSubscriptions[peerId],
                      ObjectIdentifier(current.connection) == connId else { return }
                switch state {
                case .ready:
                    current.isReady = true
                    current.lastDataReceivedAt = Date()
                    current.pendingPingSentAt = nil
                    DebugTrace.shared.log(
                        "LAN_NET",
                        "client_state state=ready peer=\(peerHostName) peerId=\(peerId) keysCount=\(current.subscribedKeys.count)"
                    )
                    self.sendSubscribePacket(to: current)
                    self.receiveFromOutgoingSubscription(peerId: peerId, connId: connId)
                    if !self.loggedRelayConnectedPeers.contains(peerId) {
                        self.loggedRelayConnectedPeers.insert(peerId)
                        self.onDiagnosticEvent?("log.lan.relay_connected", [peerHostName], false)
                    }
                    self.recomputeConflictsAndRelay()
                case .waiting(let error):
                    // Apple Network.framework 在对端重启换端口 / ECONNREFUSED 时会进入 .waiting 而非 .failed，
                    // 必须主动取消并按退避重新解析 Bonjour 端口，否则会永久僵死无套接字！
                    DebugTrace.shared.log(
                        "LAN_NET",
                        "client_state state=waiting peer=\(peerHostName) peerId=\(peerId) err=\(Self.briefError(error))"
                    )
                    current.isReady = false
                    current.connection.cancel()
                    self.outgoingSubscriptions.removeValue(forKey: peerId)
                    self.scheduleRetryIfStillDesired(peerId: peerId)
                    self.recomputeConflictsAndRelay()
                case .failed(let error):
                    DebugTrace.shared.log(
                        "LAN_NET",
                        "client_state state=failed peer=\(peerHostName) peerId=\(peerId) err=\(Self.briefError(error))"
                    )
                    current.isReady = false
                    self.outgoingSubscriptions.removeValue(forKey: peerId)
                    self.scheduleRetryIfStillDesired(peerId: peerId)
                    self.recomputeConflictsAndRelay()
                case .cancelled:
                    DebugTrace.shared.log(
                        "LAN_NET",
                        "client_state state=cancelled peer=\(peerHostName) peerId=\(peerId)"
                    )
                    current.isReady = false
                    self.outgoingSubscriptions.removeValue(forKey: peerId)
                    self.scheduleRetryIfStillDesired(peerId: peerId)
                    self.recomputeConflictsAndRelay()
                default:
                    break
                }
            }
        }
        conn.start(queue: .main)
    }

    private func sendSubscribePacket(to sub: OutgoingSubscription) {
        let keysJSON = sub.subscribedKeys.sorted().map { "\"\($0)\"" }.joined(separator: ",")
        let packet = "{\"type\":\"sub\",\"id\":\"\(instanceId)\",\"keys\":[\(keysJSON)]}\n"
        guard let data = packet.data(using: .utf8) else { return }
        sub.connection.send(content: data, completion: .idempotent)
    }

    private func receiveFromOutgoingSubscription(peerId: String, connId: ObjectIdentifier) {
        guard let sub = outgoingSubscriptions[peerId], ObjectIdentifier(sub.connection) == connId else { return }
        sub.connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, isComplete, error in
            MainActor.assumeIsolated {
                guard let self,
                      let current = self.outgoingSubscriptions[peerId],
                      ObjectIdentifier(current.connection) == connId else { return }
                if let data, !data.isEmpty {
                    current.lastDataReceivedAt = Date()
                    current.pendingPingSentAt = nil
                    current.buffer.append(data)
                    if current.buffer.count > 8192 {
                        current.connection.cancel()
                        return
                    }
                    self.drainOutgoingLines(for: current)
                }
                if isComplete || error != nil {
                    if let error {
                        DebugTrace.shared.log(
                            "LAN_NET",
                            "client_recv_error peer=\(current.peerHostName) peerId=\(peerId) eof=\(isComplete) err=\(Self.briefError(error))"
                        )
                    }
                    current.connection.cancel()
                } else {
                    self.receiveFromOutgoingSubscription(peerId: peerId, connId: connId)
                }
            }
        }
    }

    private func drainOutgoingLines(for sub: OutgoingSubscription) {
        while let newlineIndex = sub.buffer.firstIndex(of: 0x0A) {
            let lineData = sub.buffer.prefix(upTo: newlineIndex)
            sub.buffer.removeSubrange(...newlineIndex)
            guard !lineData.isEmpty,
                  let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
                  let type = obj["type"] as? String else { continue }

            if type == "pong" {
                continue
            }
            guard let fp = obj["fp"] as? String else { continue }
            guard sub.subscribedKeys.contains(fp) else {
                DebugTrace.shared.logThrottled(
                    key: "lan.drop_unsub.\(sub.peerId).\(fp)",
                    minInterval: 5.0,
                    category: "LAN_NET",
                    "client_drop_unsubscribed_fp peer=\(sub.peerHostName) peerId=\(sub.peerId) type=\(type) fp=\(fp)"
                )
                continue
            }

            if type == "rssi", let rssi = obj["rssi"] as? Int, (-110...0).contains(rssi) {
                onRelayedRSSI?(fp, rssi, sub.peerHostName, sub.peerId)
            } else if type == "lost" {
                onRelayedLost?(fp, sub.peerHostName)
            } else if type == "yield" {
                onPeerYieldedBLE?(fp, sub.peerHostName)
            }
        }
    }

    private func scheduleRetryIfStillDesired(peerId: String) {
        guard discoveryEnabled, relayEnabled else { return }
        retryTimers[peerId]?.invalidate()
        retryTimers[peerId] = Timer.scheduledTimer(withTimeInterval: 2.5, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.retryTimers.removeValue(forKey: peerId)
                self.recomputeConflictsAndRelay()
            }
        }
    }

    private func tearDownAllRelayConnections(resetLogDedup: Bool = true) {
        for timer in retryTimers.values {
            timer.invalidate()
        }
        retryTimers.removeAll()
        for sub in outgoingSubscriptions.values {
            sub.connection.cancel()
        }
        outgoingSubscriptions.removeAll()
        for sub in incomingSubscribers.values {
            sub.connection.cancel()
        }
        incomingSubscribers.removeAll()
        lastRelaySendAt.removeAll()
        if resetLogDedup {
            loggedRelayConnectedPeers.removeAll()
        }
    }

    // MARK: - Helpers

    private static func briefError(_ error: NWError) -> String {
        switch error {
        case .posix(let code):
            let raw = String(describing: error)
            if let colonIdx = raw.firstIndex(of: ":") {
                let msg = raw[raw.index(after: colonIdx)...].trimmingCharacters(in: .whitespaces)
                if !msg.isEmpty {
                    return "posix(\(code.rawValue)):\(msg)"
                }
            }
            return "posix(\(code.rawValue))"
        case .dns(let code):
            return "dns(\(code))"
        case .tls(let status):
            return "tls(\(status))"
        default:
            let nsErr = error as NSError
            return "\(nsErr.domain):\(nsErr.code)"
        }
    }

    private static func parseCSVSet(_ raw: String?) -> Set<String> {
        guard let raw, !raw.isEmpty else { return [] }
        return Set(raw.split(separator: ",").map { String($0) }.filter { !$0.isEmpty })
    }

    private static func truncateUTF8(_ value: String, maxBytes: Int) -> String {
        var result = ""
        var count = 0
        for ch in value {
            let len = String(ch).utf8.count
            if count + len > maxBytes { break }
            result.append(ch)
            count += len
        }
        return result
    }
}
