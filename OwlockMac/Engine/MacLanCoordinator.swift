import Foundation
import Network
import CryptoKit

/// 轻量级局域网 Bonjour 多机冲突检测与同桌信号协作器：
/// - 发现层：通过 `_owlock._tcp` mDNS TXT 广播脱敏设备指纹（8 位 SHA-256，不广播原始设备名）与活跃连接状态，零服务器、稳态零流量；
/// - 配对与认证层：首次开启「同桌多机信号共享」时通过一次性 6 位配对码 + X25519 ECDH 协商 256-bit 长期共享密钥；
///   日常信号连接强制执行双向挑战-应答（HKDF + HMAC-SHA256）与逐消息递增序号防重放校验，未配对设备一律拒绝中继，绝不传输开机密码。
@MainActor
final class MacLanCoordinator {
    static let serviceType = "_owlock._tcp"
    private static let instanceIdDefaultsKey = OwlockDefaults.Key.lanInstanceId
    static let pairingCodeTTLSeconds: TimeInterval = 180.0
    static let maxPairingFailedAttempts: Int = 5

    enum PairingError: Equatable, Sendable {
        case peerNotFound
        case invalidCode
        case notHosting
        case connectionFailed
        case cancelled
    }

    enum PairingResult: Equatable, Sendable {
        case success(hostName: String)
        case failure(PairingError)
    }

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
        var isHostingPairing: Bool
        var protocolVersion: Int
        var endpoint: NWEndpoint

        init(
            id: String,
            hostName: String,
            boundKeys: Set<String>,
            connectedKeys: Set<String>,
            relayEnabled: Bool,
            isHostingPairing: Bool = false,
            protocolVersion: Int,
            endpoint: NWEndpoint
        ) {
            self.id = id
            self.hostName = hostName
            self.boundKeys = boundKeys
            self.connectedKeys = connectedKeys
            self.relayEnabled = relayEnabled
            self.isHostingPairing = isHostingPairing
            self.protocolVersion = protocolVersion
            self.endpoint = endpoint
        }

        static func == (lhs: PeerInfo, rhs: PeerInfo) -> Bool {
            lhs.id == rhs.id
                && lhs.hostName == rhs.hostName
                && lhs.boundKeys == rhs.boundKeys
                && lhs.connectedKeys == rhs.connectedKeys
                && lhs.relayEnabled == rhs.relayEnabled
                && lhs.isHostingPairing == rhs.isHostingPairing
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
        let isPaired: Bool
        let isActivelyRelaying: Bool

        init(
            peerId: String,
            peerHostName: String,
            deviceNames: [String],
            peerHoldingActiveBLE: Bool,
            peerRelayEnabled: Bool,
            isPaired: Bool = true,
            isActivelyRelaying: Bool
        ) {
            self.peerId = peerId
            self.peerHostName = peerHostName
            self.deviceNames = deviceNames
            self.peerHoldingActiveBLE = peerHoldingActiveBLE
            self.peerRelayEnabled = peerRelayEnabled
            self.isPaired = isPaired
            self.isActivelyRelaying = isActivelyRelaying
        }

        var id: String { peerId }
        var signature: String {
            "\(peerId)|\(deviceNames.sorted().joined(separator: ","))"
        }
    }

    // MARK: - Callbacks

    var onConflictsChanged: (([ConflictNotice]) -> Void)?
    var onDiscoveredPeersChanged: (([PeerInfo]) -> Void)?
    var onPairedPeersChanged: (([LanPairedPeer]) -> Void)?
    var onPairingStateChanged: ((String?, Date?) -> Void)?
    var onPairingCompleted: ((String) -> Void)?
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
    private let pairingStore: LanPairingStore

    private(set) var discoveryEnabled: Bool = false
    private(set) var relayEnabled: Bool = false

    private var pairedPeers: [String: LanPairedPeer] = [:]
    private(set) var activePairingCode: String? = nil
    private(set) var activePairingExpiresAt: Date? = nil
    private var activePairingFailedAttempts: Int = 0
    private var pairingHostTimer: Timer?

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

    private struct PendingHostPairing {
        let joinerId: String
        let joinerHost: String
        let longTermKeyData: Data
        let confirmKey: SymmetricKey
        let hostPub: Data
        let joinerPub: Data
    }

    // 作为信号提供方（Server）：记录订阅本机信号的已配对同桌对端
    private final class IncomingSubscriber {
        let id: ObjectIdentifier
        let connection: NWConnection
        let serverNonce: Data = LanPairingCrypto.randomNonce()
        var peerId: String = ""
        var subscribedKeys: Set<String> = []
        var sessionKey: SymmetricKey? = nil
        var isAuthenticated: Bool = false
        var txSeq: UInt64 = 0
        var lastRxSeq: UInt64 = 0
        var pendingPairing: PendingHostPairing? = nil
        var buffer = Data()

        init(connection: NWConnection) {
            self.id = ObjectIdentifier(connection)
            self.connection = connection
        }
    }
    private var incomingSubscribers: [ObjectIdentifier: IncomingSubscriber] = [:]
    private var lastRelaySendAt: [String: Date] = [:]
    private var latestLocalRSSI: [String: (rssi: Int, timestamp: Date)] = [:]

    // 作为信号接收方（Client）：按需连向已配对的同桌对端
    private final class OutgoingSubscription {
        let peerId: String
        let peerHostName: String
        let endpoint: NWEndpoint
        let connection: NWConnection
        var subscribedKeys: Set<String>
        var sessionKey: SymmetricKey? = nil
        var isAuthenticated: Bool = false
        var txSeq: UInt64 = 0
        var lastRxSeq: UInt64 = 0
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

    private final class OutgoingPairingSession {
        let peer: PeerInfo
        let code: String
        let connection: NWConnection
        let joinerPriv = Curve25519.KeyAgreement.PrivateKey()
        let joinerNonce = LanPairingCrypto.randomNonce()
        var pendingLongTermKey: Data? = nil
        var resolvedHostName: String
        var buffer = Data()
        var timeoutTimer: Timer?
        var completed = false
        let completion: (PairingResult) -> Void

        init(peer: PeerInfo, code: String, connection: NWConnection, completion: @escaping (PairingResult) -> Void) {
            self.peer = peer
            self.code = code
            self.connection = connection
            self.resolvedHostName = peer.hostName
            self.completion = completion
        }
    }

    private var activeOutgoingPairing: OutgoingPairingSession?
    private var outgoingSubscriptions: [String: OutgoingSubscription] = [:]
    private var retryTimers: [String: Timer] = [:]
    private var listenerRetryTimer: Timer?
    private var browserRetryTimer: Timer?
    private var listenerRetryAttempt: Int = 0
    private var browserRetryAttempt: Int = 0
    private static let bonjourRetryDelays: [TimeInterval] = [2.0, 5.0, 15.0]

    init(instanceId overrideInstanceId: String? = nil, pairingStore: LanPairingStore = LanPairingStore()) {
        self.pairingStore = pairingStore
        self.pairedPeers = pairingStore.loadAll()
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
        pairingHostTimer?.invalidate()
        activeOutgoingPairing?.timeoutTimer?.invalidate()
        activeOutgoingPairing?.connection.cancel()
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

    // MARK: - Pairing & Trusted Peer Management

    func allPairedPeers() -> [LanPairedPeer] {
        pairedPeers.values.sorted { $0.pairedAt < $1.pairedAt }
    }

    func allDiscoveredPeers() -> [PeerInfo] {
        peers.values.sorted { $0.hostName.localizedCaseInsensitiveCompare($1.hostName) == .orderedAscending }
    }

    func isPeerPaired(_ peerId: String) -> Bool {
        pairedPeers[peerId] != nil
    }

    /// 发起一次性 6 位配对码（有效期 180 秒，最多 5 次输错自动作废），供另一台同局域网 Mac 输入以协商长期共享密钥。
    @discardableResult
    func startHostingPairingCode() -> String {
        pairingHostTimer?.invalidate()
        let code = LanPairingCrypto.generateSixDigitCode()
        let expiresAt = Date().addingTimeInterval(Self.pairingCodeTTLSeconds)
        activePairingCode = code
        activePairingExpiresAt = expiresAt
        activePairingFailedAttempts = 0
        syncServiceLifecycle()
        refreshPublishedTXTIfNeeded()
        onPairingStateChanged?(code, expiresAt)
        DebugTrace.shared.log("LAN_NET", "pair_host_started ttl=\(Int(Self.pairingCodeTTLSeconds))s")

        pairingHostTimer = Timer.scheduledTimer(withTimeInterval: Self.pairingCodeTTLSeconds, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.cancelHostingPairingCode()
            }
        }
        return code
    }

    func cancelHostingPairingCode() {
        pairingHostTimer?.invalidate()
        pairingHostTimer = nil
        let hadCode = (activePairingCode != nil)
        activePairingCode = nil
        activePairingExpiresAt = nil
        activePairingFailedAttempts = 0
        if hadCode {
            refreshPublishedTXTIfNeeded()
            onPairingStateChanged?(nil, nil)
            syncServiceLifecycle()
            DebugTrace.shared.log("LAN_NET", "pair_host_stopped")
        }
    }

    func cancelOutgoingPairing() {
        guard let session = activeOutgoingPairing else { return }
        activeOutgoingPairing = nil
        finishOutgoingPairing(session, result: .failure(.cancelled))
    }

    /// 使用对方显示的 6 位配对码发起 X25519 + HKDF 双向验证配对。
    func pairWithPeer(peerId: String, code rawCode: String, completion: @escaping (PairingResult) -> Void) {
        let code = LanPairingCrypto.normalizeCode(rawCode)
        guard code.count == 6 else {
            completion(.failure(.invalidCode))
            return
        }
        guard let peer = peers[peerId] else {
            completion(.failure(.peerNotFound))
            return
        }
        if let prev = activeOutgoingPairing {
            activeOutgoingPairing = nil
            finishOutgoingPairing(prev, result: .failure(.cancelled))
        }

        let conn = NWConnection(to: peer.endpoint, using: Self.makeKeepaliveTCPParameters())
        let session = OutgoingPairingSession(peer: peer, code: code, connection: conn, completion: completion)
        activeOutgoingPairing = session
        let sessionId = ObjectIdentifier(session)

        session.timeoutTimer = Timer.scheduledTimer(withTimeInterval: 10.0, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let cur = self.activeOutgoingPairing, ObjectIdentifier(cur) == sessionId else { return }
                self.activeOutgoingPairing = nil
                self.finishOutgoingPairing(cur, result: .failure(.connectionFailed))
            }
        }

        conn.stateUpdateHandler = { [weak self] state in
            MainActor.assumeIsolated {
                guard let self, let cur = self.activeOutgoingPairing, ObjectIdentifier(cur) == sessionId else { return }
                switch state {
                case .ready:
                    let req: [String: Any] = [
                        "type": "pair_req",
                        "v": 3,
                        "id": self.instanceId,
                        "h": self.localHostName,
                        "pub": cur.joinerPriv.publicKey.rawRepresentation.base64EncodedString(),
                        "nonce": cur.joinerNonce.base64EncodedString()
                    ]
                    self.sendJSON(req, over: cur.connection)
                    self.receiveOutgoingPairing(session: cur, sessionId: sessionId)
                case .waiting, .failed, .cancelled:
                    self.activeOutgoingPairing = nil
                    self.finishOutgoingPairing(cur, result: .failure(.connectionFailed))
                default:
                    break
                }
            }
        }
        conn.start(queue: .main)
    }

    func unpairPeer(peerId: String) {
        guard pairedPeers.removeValue(forKey: peerId) != nil else { return }
        _ = pairingStore.saveAll(pairedPeers)
        if let out = outgoingSubscriptions.removeValue(forKey: peerId) {
            out.connection.cancel()
        }
        retryTimers[peerId]?.invalidate()
        retryTimers.removeValue(forKey: peerId)
        for (subId, sub) in Array(incomingSubscribers) where sub.peerId == peerId {
            sub.connection.cancel()
            incomingSubscribers.removeValue(forKey: subId)
        }
        loggedRelayConnectedPeers.remove(peerId)
        onPairedPeersChanged?(allPairedPeers())
        recomputeConflictsAndRelay()
        DebugTrace.shared.log("LAN_NET", "peer_unpaired peerId=\(peerId)")
    }

    private func finishOutgoingPairing(_ session: OutgoingPairingSession, result: PairingResult) {
        guard !session.completed else { return }
        session.completed = true
        session.timeoutTimer?.invalidate()
        session.timeoutTimer = nil
        session.connection.cancel()
        session.completion(result)
    }

    private func receiveOutgoingPairing(session: OutgoingPairingSession, sessionId: ObjectIdentifier) {
        session.connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, isComplete, error in
            MainActor.assumeIsolated {
                guard let self, let cur = self.activeOutgoingPairing, ObjectIdentifier(cur) == sessionId else { return }
                if let data, !data.isEmpty {
                    cur.buffer.append(data)
                    if cur.buffer.count > 8192 {
                        self.activeOutgoingPairing = nil
                        self.finishOutgoingPairing(cur, result: .failure(.connectionFailed))
                        return
                    }
                    self.drainOutgoingPairingLines(session: cur, sessionId: sessionId)
                }
                guard let stillCur = self.activeOutgoingPairing, ObjectIdentifier(stillCur) == sessionId else { return }
                if isComplete || error != nil {
                    self.activeOutgoingPairing = nil
                    self.finishOutgoingPairing(stillCur, result: .failure(.connectionFailed))
                } else {
                    self.receiveOutgoingPairing(session: stillCur, sessionId: sessionId)
                }
            }
        }
    }

    private func drainOutgoingPairingLines(session: OutgoingPairingSession, sessionId: ObjectIdentifier) {
        while let nl = session.buffer.firstIndex(of: 0x0A) {
            let line = session.buffer.prefix(upTo: nl)
            session.buffer.removeSubrange(...nl)
            guard !line.isEmpty,
                  let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  let type = obj["type"] as? String else { continue }

            if type == "auth_challenge" {
                continue
            } else if type == "pair_err" {
                let reason = (obj["reason"] as? String) ?? ""
                let err: PairingError = (reason == "not_hosting") ? .notHosting : .invalidCode
                activeOutgoingPairing = nil
                finishOutgoingPairing(session, result: .failure(err))
                return
            } else if type == "pair_challenge" {
                guard let hostId = obj["id"] as? String, hostId == session.peer.id,
                      let hostPubB64 = obj["pub"] as? String,
                      let hostPubData = Data(base64Encoded: hostPubB64),
                      let hostPubKey = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: hostPubData),
                      let hostNonceB64 = obj["nonce"] as? String,
                      let hostNonce = Data(base64Encoded: hostNonceB64), hostNonce.count == 16,
                      let proofB64 = obj["proof"] as? String,
                      let hostProof = Data(base64Encoded: proofB64),
                      let shared = try? session.joinerPriv.sharedSecretFromKeyAgreement(with: hostPubKey) else {
                    activeOutgoingPairing = nil
                    finishOutgoingPairing(session, result: .failure(.connectionFailed))
                    return
                }
                if let h = obj["h"] as? String, !h.isEmpty {
                    session.resolvedHostName = h
                }
                let derived = LanPairingCrypto.derivePairingKeys(
                    sharedSecret: shared,
                    pairingCode: session.code,
                    joinerNonce: session.joinerNonce,
                    hostNonce: hostNonce
                )
                let joinerPubData = session.joinerPriv.publicKey.rawRepresentation
                guard LanPairingCrypto.verifyPairingProof(
                    hostProof,
                    role: "host",
                    hostId: hostId,
                    joinerId: instanceId,
                    hostPublicKey: hostPubData,
                    joinerPublicKey: joinerPubData,
                    confirmKey: derived.confirmKey
                ) else {
                    activeOutgoingPairing = nil
                    finishOutgoingPairing(session, result: .failure(.invalidCode))
                    return
                }
                session.pendingLongTermKey = derived.longTermKeyData
                let joinerProof = LanPairingCrypto.computePairingProof(
                    role: "joiner",
                    hostId: hostId,
                    joinerId: instanceId,
                    hostPublicKey: hostPubData,
                    joinerPublicKey: joinerPubData,
                    confirmKey: derived.confirmKey
                )
                sendJSON(["type": "pair_confirm", "proof": joinerProof.base64EncodedString()], over: session.connection)
            } else if type == "pair_ok" {
                guard let keyData = session.pendingLongTermKey, keyData.count == 32 else {
                    activeOutgoingPairing = nil
                    finishOutgoingPairing(session, result: .failure(.connectionFailed))
                    return
                }
                let peerHost = (obj["h"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? session.resolvedHostName
                let paired = LanPairedPeer(
                    id: session.peer.id,
                    hostName: peerHost,
                    sharedKeyBase64: keyData.base64EncodedString(),
                    pairedAt: Date()
                )
                pairedPeers[paired.id] = paired
                _ = pairingStore.saveAll(pairedPeers)
                activeOutgoingPairing = nil
                finishOutgoingPairing(session, result: .success(hostName: peerHost))
                onPairedPeersChanged?(allPairedPeers())
                onDiagnosticEvent?("log.lan.paired_success", [peerHost], false)
                recomputeConflictsAndRelay()
                DebugTrace.shared.log("LAN_NET", "pair_client_completed peer=\(peerHost) peerId=\(paired.id)")
                return
            }
        }
    }

    /// 本地真实 BLE 收到新信号时调用：若有已配对同桌对端订阅了此设备且本机已开启共享，立即以 HMAC 认证帧转发（每秒最多 1 次）
    func publishLocalRSSI(fingerprint: String, rssi: Int) {
        let now = Date()
        latestLocalRSSI[fingerprint] = (rssi, now)

        guard discoveryEnabled, relayEnabled, !incomingSubscribers.isEmpty else { return }
        if let lastSent = lastRelaySendAt[fingerprint], now.timeIntervalSince(lastSent) < 0.9 {
            return
        }
        let matching = incomingSubscribers.values.filter { $0.isAuthenticated && $0.subscribedKeys.contains(fingerprint) }
        guard !matching.isEmpty else { return }
        lastRelaySendAt[fingerprint] = now

        for sub in matching {
            sendSignedServerFrame(to: sub, type: "rssi", fp: fingerprint, rssi: rssi)
        }
    }

    /// 本机真实 BLE 长时间静默或链路断开时通知已配对订阅者，确保同桌另一台 Mac 同样按时锁屏
    func publishLocalKeyLost(fingerprint: String) {
        latestLocalRSSI.removeValue(forKey: fingerprint)
        guard discoveryEnabled, relayEnabled, !incomingSubscribers.isEmpty else { return }
        let matching = incomingSubscribers.values.filter { $0.isAuthenticated && $0.subscribedKeys.contains(fingerprint) }
        guard !matching.isEmpty else { return }

        DebugTrace.shared.log("LAN_NET", "send_lost fp=\(fingerprint) subs=\(matching.count)")
        for sub in matching {
            sendSignedServerFrame(to: sub, type: "lost", fp: fingerprint)
        }
    }

    /// 主机信号持续变弱时主动让贤：通知已配对订阅端立刻尝试就近接管蓝牙
    func publishLocalKeyYield(fingerprint: String) {
        guard discoveryEnabled, relayEnabled, !incomingSubscribers.isEmpty else { return }
        let matching = incomingSubscribers.values.filter { $0.isAuthenticated && $0.subscribedKeys.contains(fingerprint) }
        guard !matching.isEmpty else { return }

        DebugTrace.shared.log("LAN_NET", "send_yield fp=\(fingerprint) subs=\(matching.count)")
        for sub in matching {
            sendSignedServerFrame(to: sub, type: "yield", fp: fingerprint)
        }
    }

    /// 锁屏待解锁端向已配对持主对端请求礼貌松手 3.5 秒以便自测真实距离
    func requestPeerBLEProbe(fingerprint: String, toPeerId peerId: String) {
        guard discoveryEnabled, relayEnabled,
              let sub = outgoingSubscriptions[peerId],
              sub.isReady, sub.isAuthenticated else { return }
        DebugTrace.shared.log("LAN_NET", "send_probe fp=\(fingerprint) peer=\(sub.peerHostName) peerId=\(peerId)")
        sendSignedClientFrame(to: sub, type: "probe", fp: fingerprint)
    }

    /// 收到锁屏键鼠唤醒但本机暂无新鲜信号时调用：主动向已配对同局域网共享对端请求立即回传最新缓存信号
    func requestImmediateRefresh() {
        guard discoveryEnabled, relayEnabled else { return }
        let now = Date()
        var needRecompute = false

        for (peerId, sub) in Array(outgoingSubscriptions) {
            let pingTimedOut = sub.pendingPingSentAt.map { now.timeIntervalSince($0) >= 4.0 } ?? false
            if !sub.isReady || !sub.isAuthenticated || pingTimedOut {
                if !sub.isReady || !sub.isAuthenticated {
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
                if sub.pendingPingSentAt == nil {
                    sub.pendingPingSentAt = now
                }
                DebugTrace.shared.logThrottled(
                    key: "lan_net.ping_sent.refresh.\(peerId)",
                    minInterval: 2.0,
                    category: "LAN_NET",
                    "ping_sent src=refresh peer=\(sub.peerHostName) peerId=\(peerId) proto=v3"
                )
                sendSignedClientFrame(to: sub, type: "ping")
            }
        }
        // 若存在已配对应共享但尚未建连的对端，立刻取消退避并拉起连接
        let localFPs = Set(localKeys.map { $0.fingerprint })
        for peer in peers.values where peer.relayEnabled && isPeerPaired(peer.id) && !localFPs.isDisjoint(with: peer.boundKeys) {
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

    /// 定期巡检：清理卡在 `.preparing/.waiting` 或未完成认证超过 6 秒的连接；对已认证连接按需发加密 `ping`/`pong` 心跳确认
    func checkConnectionHealth(now: Date = Date()) {
        guard discoveryEnabled, relayEnabled else { return }
        var needRecompute = false

        for (peerId, sub) in Array(outgoingSubscriptions) {
            let peer = peers[peerId]
            let peerHolding = peer?.connectedKeys.isEmpty == false

            if !sub.isReady || !sub.isAuthenticated {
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
                    sendSignedClientFrame(to: sub, type: "ping")
                }
            }
        }

        let localFPs = Set(localKeys.map { $0.fingerprint })
        for peer in peers.values where peer.relayEnabled && isPeerPaired(peer.id) && !localFPs.isDisjoint(with: peer.boundKeys) {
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
        cancelOutgoingPairing()
        pairingHostTimer?.invalidate()
        pairingHostTimer = nil
        if activePairingCode != nil {
            activePairingCode = nil
            activePairingExpiresAt = nil
            activePairingFailedAttempts = 0
            onPairingStateChanged?(nil, nil)
        }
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
        let hadPeers = !peers.isEmpty
        peers.removeAll()
        if hadPeers {
            onDiscoveredPeersChanged?([])
        }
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

    private var shouldRunBonjourServices: Bool {
        discoveryEnabled && (!localKeys.isEmpty || relayEnabled || activePairingCode != nil)
    }

    private func syncServiceLifecycle() {
        guard shouldRunBonjourServices else {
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
        let pairFlag = (activePairingCode != nil) ? "1" : "0"
        let sig = "\(boundStr)|\(activeStr)|\(relayFlag)|\(pairFlag)"

        var txt = NWTXTRecord()
        txt["v"] = "3"
        txt["id"] = instanceId
        txt["h"] = localHostName
        txt["k"] = boundStr
        txt["c"] = activeStr
        txt["r"] = relayFlag
        txt["p"] = pairFlag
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
        guard shouldRunBonjourServices else { return }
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
                    if self.shouldRunBonjourServices && self.listener == nil {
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
                    if self.shouldRunBonjourServices && self.browser == nil {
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
            let peerHostingPairing = (txt["p"] == "1")
            let protoVer = txt["v"].flatMap { Int($0) } ?? 1

            nextPeers[peerId] = PeerInfo(
                id: peerId,
                hostName: hostName,
                boundKeys: bound,
                connectedKeys: connected,
                relayEnabled: peerRelay,
                isHostingPairing: peerHostingPairing,
                protocolVersion: protoVer,
                endpoint: result.endpoint
            )
            // 若已配对对端改了电脑名，同步更新本地名称
            if var paired = pairedPeers[peerId], paired.hostName != hostName {
                paired.hostName = hostName
                pairedPeers[peerId] = paired
                _ = pairingStore.saveAll(pairedPeers)
                onPairedPeersChanged?(allPairedPeers())
            }
        }

        if nextPeers != peers {
            if DebugTrace.shared.isEnabled {
                let previousPeers = peers
                for (peerId, peer) in nextPeers.sorted(by: { $0.key < $1.key }) {
                    if let prev = previousPeers[peerId] {
                        if prev.connectedKeys != peer.connectedKeys || prev.relayEnabled != peer.relayEnabled || prev.isHostingPairing != peer.isHostingPairing {
                            DebugTrace.shared.log(
                                "LAN_NET",
                                "peer_updated host=\(peer.hostName) peerId=\(peer.id) proto=v\(peer.protocolVersion) relay=\(peer.relayEnabled) pairHost=\(peer.isHostingPairing) paired=\(isPeerPaired(peer.id)) bound=[\(peer.boundKeys.sorted().joined(separator: ","))] connected=[\(peer.connectedKeys.sorted().joined(separator: ","))]"
                            )
                        }
                    } else {
                        DebugTrace.shared.log(
                            "LAN_NET",
                            "peer_discovered host=\(peer.hostName) peerId=\(peer.id) proto=v\(peer.protocolVersion) relay=\(peer.relayEnabled) pairHost=\(peer.isHostingPairing) paired=\(isPeerPaired(peer.id)) bound=[\(peer.boundKeys.sorted().joined(separator: ","))] connected=[\(peer.connectedKeys.sorted().joined(separator: ","))]"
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
            onDiscoveredPeersChanged?(allDiscoveredPeers())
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
            let paired = isPeerPaired(peer.id)

            // 严格安全策略：仅当双方已开启同桌共享且「已完成一次性 6 位配对码配对」时，才建立 HMAC 认证信号连接；
            // 未配对设备即使在同 Wi-Fi 下绑定了同名设备，也绝不自动接入信号中继，防止公司网络伪造与同事同名串台。
            let shouldSubscribe = relayEnabled && peer.relayEnabled && paired
            if shouldSubscribe {
                desiredSubscriptions[peer.id] = (peer, overlap)
            }

            let isAuthedReady = (outgoingSubscriptions[peer.id]?.isReady == true && outgoingSubscriptions[peer.id]?.isAuthenticated == true)
            let isRelaying = shouldSubscribe && peerHolding && isAuthedReady
            let notice = ConflictNotice(
                peerId: peer.id,
                peerHostName: peer.hostName,
                deviceNames: matchedNames,
                peerHoldingActiveBLE: peerHolding,
                peerRelayEnabled: peer.relayEnabled,
                isPaired: paired,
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

        // 同步按需加密认证 TCP 订阅（只连已配对且双方同意协作的对端）
        syncOutgoingSubscriptions(desired: desiredSubscriptions)

        // 刷新最新的 isActivelyRelaying 状态
        let finalized = notices.map { n in
            let isAuthedReady = (outgoingSubscriptions[n.peerId]?.isReady == true && outgoingSubscriptions[n.peerId]?.isAuthenticated == true)
            return ConflictNotice(
                peerId: n.peerId,
                peerHostName: n.peerHostName,
                deviceNames: n.deviceNames,
                peerHoldingActiveBLE: n.peerHoldingActiveBLE,
                peerRelayEnabled: n.peerRelayEnabled,
                isPaired: n.isPaired,
                isActivelyRelaying: desiredSubscriptions[n.peerId] != nil && n.peerHoldingActiveBLE && isAuthedReady
            )
        }

        if finalized != lastConflicts {
            lastConflicts = finalized
            onConflictsChanged?(finalized)
        }
    }

    // MARK: - Relay Server (Outgoing Signals to Paired Same-Desk Peers)

    private func handleIncomingConnection(_ connection: NWConnection) {
        guard discoveryEnabled, (relayEnabled || activePairingCode != nil) else {
            connection.cancel()
            return
        }
        // 入站连接总上限 8（含短暂配对握手），已认证活跃订阅上限 4
        guard incomingSubscribers.count < 8 else {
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
                    // 先下发随机 16 字节挑战 Nonce；常规订阅端据此完成 HMAC 双向认证，配对端则忽略此行并直接发 pair_req
                    self.sendJSON([
                        "type": "auth_challenge",
                        "v": 3,
                        "id": self.instanceId,
                        "nonce": sub.serverNonce.base64EncodedString()
                    ], over: sub.connection)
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
        sub.connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, isComplete, error in
            MainActor.assumeIsolated {
                guard let self, let currentSub = self.incomingSubscribers[subId] else { return }
                if let data, !data.isEmpty {
                    currentSub.buffer.append(data)
                    if currentSub.buffer.count > 8192 {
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
                guard self.incomingSubscribers[subId] != nil else { return }
                if isComplete || error != nil {
                    DebugTrace.shared.log(
                        "LAN_NET",
                        "server_sub_closed peerId=\(currentSub.peerId.isEmpty ? "unknown" : currentSub.peerId) eof=\(isComplete) err=\(error.map { Self.briefError($0) } ?? "none")"
                    )
                    currentSub.connection.cancel()
                    self.incomingSubscribers.removeValue(forKey: subId)
                } else if self.relayEnabled || self.activePairingCode != nil {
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

    /// 入站订阅认证校验（纯函数，便于单测锁定安全边界）：
    /// 仅允许已配对对端（`pairedPeers[peerId]` 存在合法 256-bit 长期密钥）、HMAC 签名有效且订阅指纹与本机有交集时放行。
    static func validatedAuthenticatedSubscription(
        peerId: String,
        requestedKeys: [String],
        clientNonceBase64: String,
        macBase64: String,
        serverId: String,
        serverNonce: Data,
        localKeys: Set<String>,
        pairedPeers: [String: LanPairedPeer]
    ) -> (allowedKeys: Set<String>, sessionKey: SymmetricKey)? {
        guard !peerId.isEmpty,
              let paired = pairedPeers[peerId],
              let longTermKey = paired.symmetricKey,
              let clientNonce = Data(base64Encoded: clientNonceBase64),
              clientNonce.count == 16 else {
            return nil
        }
        let sortedReq = Array(Set(requestedKeys)).sorted()
        guard !sortedReq.isEmpty else { return nil }
        let sessionKey = LanPairingCrypto.deriveSessionKey(
            longTermKey: longTermKey,
            serverNonce: serverNonce,
            clientNonce: clientNonce,
            serverId: serverId,
            clientId: peerId
        )
        guard LanPairingCrypto.verifySubscribeMAC(
            macBase64,
            sessionKey: sessionKey,
            clientId: peerId,
            serverId: serverId,
            sortedKeys: sortedReq
        ) else {
            return nil
        }
        let allowed = Set(sortedReq).intersection(localKeys)
        guard !allowed.isEmpty else { return nil }
        return (allowed, sessionKey)
    }

    private func drainIncomingLines(for sub: IncomingSubscriber) {
        while let newlineIndex = sub.buffer.firstIndex(of: 0x0A) {
            let lineData = sub.buffer.prefix(upTo: newlineIndex)
            sub.buffer.removeSubrange(...newlineIndex)
            guard !lineData.isEmpty,
                  let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
                  let type = obj["type"] as? String else { continue }

            // 1. 一次性 6 位配对码握手（X25519 + 双向 HMAC 确认）
            if type == "pair_req" {
                handleIncomingPairRequest(obj, for: sub)
                if incomingSubscribers[sub.id] == nil { return }
                continue
            } else if type == "pair_confirm" {
                handleIncomingPairConfirm(obj, for: sub)
                if incomingSubscribers[sub.id] == nil { return }
                continue
            }

            // 2. 日常信号共享订阅（强制已配对 + HMAC 双向挑战认证）
            if type == "sub" {
                guard relayEnabled,
                      let reqKeys = obj["keys"] as? [String],
                      let cnonceB64 = obj["cnonce"] as? String,
                      let macB64 = obj["mac"] as? String else {
                    DebugTrace.shared.log("LAN_NET", "server_sub_rejected reason=missing_auth_fields")
                    sub.connection.cancel()
                    incomingSubscribers.removeValue(forKey: sub.id)
                    return
                }
                let peerId = (obj["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let localFPs = Set(localKeys.map { $0.fingerprint })
                guard let verified = Self.validatedAuthenticatedSubscription(
                    peerId: peerId,
                    requestedKeys: reqKeys,
                    clientNonceBase64: cnonceB64,
                    macBase64: macB64,
                    serverId: instanceId,
                    serverNonce: sub.serverNonce,
                    localKeys: localFPs,
                    pairedPeers: pairedPeers
                ) else {
                    DebugTrace.shared.log(
                        "LAN_NET",
                        "server_sub_rejected peerId=\(peerId.isEmpty ? "unknown" : peerId) paired=\(pairedPeers[peerId] != nil) reqKeys=\(reqKeys.count)"
                    )
                    sub.connection.cancel()
                    incomingSubscribers.removeValue(forKey: sub.id)
                    return
                }
                // 每个已配对对端仅保留 1 条活跃入站订阅，回收旧连接，且活跃认证订阅上限为 4
                for (existingId, existingSub) in Array(incomingSubscribers) where existingId != sub.id && existingSub.peerId == peerId {
                    DebugTrace.shared.log("LAN_NET", "server_sub_replaced_stale peerId=\(peerId)")
                    existingSub.connection.cancel()
                    incomingSubscribers.removeValue(forKey: existingId)
                }
                let authedCount = incomingSubscribers.values.filter { $0.isAuthenticated }.count
                guard authedCount < 4 else {
                    sub.connection.cancel()
                    incomingSubscribers.removeValue(forKey: sub.id)
                    return
                }

                sub.peerId = peerId
                sub.subscribedKeys = verified.allowedKeys
                sub.sessionKey = verified.sessionKey
                sub.isAuthenticated = true
                sub.txSeq = 0
                sub.lastRxSeq = 0
                DebugTrace.shared.log(
                    "LAN_NET",
                    "server_subscribed peerId=\(sub.peerId) keysCount=\(verified.allowedKeys.count) auth=hmac_v3"
                )
                sendJSON([
                    "type": "auth_ok",
                    "mac": LanPairingCrypto.authOKMAC(sessionKey: verified.sessionKey, serverId: instanceId, clientId: peerId)
                ], over: sub.connection)
                pushCachedRSSI(to: sub)
                sendSignedServerFrame(to: sub, type: "pong")
                continue
            }

            // 3. 业务帧（ping / probe）：严格要求已完成认证、递增序号防重放且 HMAC 校验通过
            guard sub.isAuthenticated,
                  let key = sub.sessionKey,
                  let seq = Self.parseUInt64(obj["seq"]),
                  seq > sub.lastRxSeq,
                  let mac = obj["mac"] as? String else {
                DebugTrace.shared.log("LAN_NET", "server_frame_auth_failed peerId=\(sub.peerId.isEmpty ? "unknown" : sub.peerId) type=\(type)")
                sub.connection.cancel()
                incomingSubscribers.removeValue(forKey: sub.id)
                return
            }
            let fp = (obj["fp"] as? String) ?? ""
            guard LanPairingCrypto.verifyFrameMAC(
                mac,
                sessionKey: key,
                direction: "c2s",
                seq: seq,
                type: type,
                fp: fp,
                rssi: nil
            ) else {
                DebugTrace.shared.log("LAN_NET", "server_frame_mac_mismatch peerId=\(sub.peerId) type=\(type)")
                sub.connection.cancel()
                incomingSubscribers.removeValue(forKey: sub.id)
                return
            }
            sub.lastRxSeq = seq

            if type == "ping" {
                pushCachedRSSI(to: sub)
                sendSignedServerFrame(to: sub, type: "pong")
            } else if type == "probe", sub.subscribedKeys.contains(fp) {
                let peerHost = pairedPeers[sub.peerId]?.hostName ?? peers[sub.peerId]?.hostName ?? "Mac"
                onPeerRequestedBLEProbe?(fp, peerHost)
            }
        }
    }

    private func handleIncomingPairRequest(_ obj: [String: Any], for sub: IncomingSubscriber) {
        guard let code = activePairingCode,
              let expiresAt = activePairingExpiresAt,
              Date() < expiresAt,
              activePairingFailedAttempts < Self.maxPairingFailedAttempts else {
            sendJSON(["type": "pair_err", "reason": "not_hosting"], over: sub.connection)
            sub.connection.cancel()
            incomingSubscribers.removeValue(forKey: sub.id)
            return
        }
        guard let joinerId = (obj["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !joinerId.isEmpty, joinerId != instanceId,
              let joinerPubB64 = obj["pub"] as? String,
              let joinerPubData = Data(base64Encoded: joinerPubB64),
              let joinerPubKey = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: joinerPubData),
              let joinerNonceB64 = obj["nonce"] as? String,
              let joinerNonce = Data(base64Encoded: joinerNonceB64), joinerNonce.count == 16 else {
            sendJSON(["type": "pair_err", "reason": "invalid_request"], over: sub.connection)
            sub.connection.cancel()
            incomingSubscribers.removeValue(forKey: sub.id)
            return
        }
        let rawHost = (obj["h"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let joinerHost = Self.truncateUTF8(rawHost.isEmpty ? "Mac" : rawHost, maxBytes: 36)

        let hostPriv = Curve25519.KeyAgreement.PrivateKey()
        let hostPubData = hostPriv.publicKey.rawRepresentation
        let hostNonce = LanPairingCrypto.randomNonce()
        guard let shared = try? hostPriv.sharedSecretFromKeyAgreement(with: joinerPubKey) else {
            sub.connection.cancel()
            incomingSubscribers.removeValue(forKey: sub.id)
            return
        }
        let derived = LanPairingCrypto.derivePairingKeys(
            sharedSecret: shared,
            pairingCode: code,
            joinerNonce: joinerNonce,
            hostNonce: hostNonce
        )
        let hostProof = LanPairingCrypto.computePairingProof(
            role: "host",
            hostId: instanceId,
            joinerId: joinerId,
            hostPublicKey: hostPubData,
            joinerPublicKey: joinerPubData,
            confirmKey: derived.confirmKey
        )
        sub.pendingPairing = PendingHostPairing(
            joinerId: joinerId,
            joinerHost: joinerHost,
            longTermKeyData: derived.longTermKeyData,
            confirmKey: derived.confirmKey,
            hostPub: hostPubData,
            joinerPub: joinerPubData
        )
        sendJSON([
            "type": "pair_challenge",
            "id": instanceId,
            "h": localHostName,
            "pub": hostPubData.base64EncodedString(),
            "nonce": hostNonce.base64EncodedString(),
            "proof": hostProof.base64EncodedString()
        ], over: sub.connection)
    }

    private func handleIncomingPairConfirm(_ obj: [String: Any], for sub: IncomingSubscriber) {
        guard let pending = sub.pendingPairing,
              let proofB64 = obj["proof"] as? String,
              let proofData = Data(base64Encoded: proofB64) else {
            sub.connection.cancel()
            incomingSubscribers.removeValue(forKey: sub.id)
            return
        }
        sub.pendingPairing = nil

        guard LanPairingCrypto.verifyPairingProof(
            proofData,
            role: "joiner",
            hostId: instanceId,
            joinerId: pending.joinerId,
            hostPublicKey: pending.hostPub,
            joinerPublicKey: pending.joinerPub,
            confirmKey: pending.confirmKey
        ) else {
            activePairingFailedAttempts += 1
            DebugTrace.shared.log("LAN_NET", "pair_host_invalid_code attempts=\(activePairingFailedAttempts)")
            sendJSON(["type": "pair_err", "reason": "invalid_code"], over: sub.connection)
            sub.connection.cancel()
            incomingSubscribers.removeValue(forKey: sub.id)
            if activePairingFailedAttempts >= Self.maxPairingFailedAttempts {
                cancelHostingPairingCode()
            }
            return
        }

        let paired = LanPairedPeer(
            id: pending.joinerId,
            hostName: pending.joinerHost,
            sharedKeyBase64: pending.longTermKeyData.base64EncodedString(),
            pairedAt: Date()
        )
        pairedPeers[paired.id] = paired
        _ = pairingStore.saveAll(pairedPeers)

        sendJSON(["type": "pair_ok", "id": instanceId, "h": localHostName], over: sub.connection)
        // 配对完成立即销毁一次性 6 位码，并延迟 0.2s 关闭临时配对连接，确保对端完整收到 pair_ok
        cancelHostingPairingCode()
        let subId = sub.id
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            if let old = self?.incomingSubscribers.removeValue(forKey: subId) {
                old.connection.cancel()
            }
        }
        onPairedPeersChanged?(allPairedPeers())
        onPairingCompleted?(pending.joinerHost)
        onDiagnosticEvent?("log.lan.paired_success", [pending.joinerHost], false)
        recomputeConflictsAndRelay()
        DebugTrace.shared.log("LAN_NET", "pair_host_completed peer=\(pending.joinerHost) peerId=\(paired.id)")
    }

    private func sendSignedServerFrame(to sub: IncomingSubscriber, type: String, fp: String = "", rssi: Int? = nil) {
        guard sub.isAuthenticated, let key = sub.sessionKey else { return }
        sub.txSeq &+= 1
        let seq = sub.txSeq
        let mac = LanPairingCrypto.frameMAC(
            sessionKey: key,
            direction: "s2c",
            seq: seq,
            type: type,
            fp: fp,
            rssi: rssi
        )
        var obj: [String: Any] = ["type": type, "seq": seq, "mac": mac]
        if !fp.isEmpty { obj["fp"] = fp }
        if let rssi { obj["rssi"] = rssi }
        sendJSON(obj, over: sub.connection)
    }

    private func sendSignedClientFrame(to sub: OutgoingSubscription, type: String, fp: String = "") {
        guard sub.isAuthenticated, let key = sub.sessionKey else { return }
        sub.txSeq &+= 1
        let seq = sub.txSeq
        let mac = LanPairingCrypto.frameMAC(
            sessionKey: key,
            direction: "c2s",
            seq: seq,
            type: type,
            fp: fp,
            rssi: nil
        )
        var obj: [String: Any] = ["type": type, "seq": seq, "mac": mac]
        if !fp.isEmpty { obj["fp"] = fp }
        sendJSON(obj, over: sub.connection)
    }

    private func sendJSON(_ object: [String: Any], over connection: NWConnection) {
        guard var data = try? JSONSerialization.data(withJSONObject: object, options: []) else { return }
        data.append(0x0A)
        connection.send(content: data, completion: .idempotent)
    }

    private func pushCachedRSSI(to sub: IncomingSubscriber) {
        guard sub.isAuthenticated else { return }
        let now = Date()
        for fp in sub.subscribedKeys {
            if let cached = latestLocalRSSI[fp], now.timeIntervalSince(cached.timestamp) <= 4.0 {
                sendSignedServerFrame(to: sub, type: "rssi", fp: fp, rssi: cached.rssi)
            }
        }
    }

    // MARK: - Relay Client (Receiving Signals from Paired Same-Desk Peer)

    private func syncOutgoingSubscriptions(desired: [String: (peer: PeerInfo, keys: Set<String>)]) {
        // 移除不再需要或已解除配对的订阅
        for peerId in Array(outgoingSubscriptions.keys) where desired[peerId] == nil {
            outgoingSubscriptions[peerId]?.connection.cancel()
            outgoingSubscriptions.removeValue(forKey: peerId)
            retryTimers[peerId]?.invalidate()
            retryTimers.removeValue(forKey: peerId)
        }

        // 建立或更新需要的加密认证订阅（若端点或订阅键集合变更，直接重连走全新挑战-应答握手）
        for (peerId, target) in desired {
            if let existing = outgoingSubscriptions[peerId] {
                if existing.endpoint != target.peer.endpoint || existing.subscribedKeys != target.keys {
                    DebugTrace.shared.log("LAN_NET", "client_reconnect_changed peer=\(target.peer.hostName) peerId=\(peerId)")
                    existing.connection.cancel()
                    outgoingSubscriptions.removeValue(forKey: peerId)
                    retryTimers[peerId]?.invalidate()
                    retryTimers.removeValue(forKey: peerId)
                } else {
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
        guard isPeerPaired(peer.id) else { return }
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
                    current.lastDataReceivedAt = Date()
                    current.pendingPingSentAt = nil
                    // 等待服务端先下发 auth_challenge，完成双向 HMAC 校验后再将连接置为 isReady & isAuthenticated
                    self.receiveFromOutgoingSubscription(peerId: peerId, connId: connId)
                case .waiting(let error):
                    DebugTrace.shared.log(
                        "LAN_NET",
                        "client_state state=waiting peer=\(peerHostName) peerId=\(peerId) err=\(Self.briefError(error))"
                    )
                    current.isReady = false
                    current.isAuthenticated = false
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
                    current.isAuthenticated = false
                    self.outgoingSubscriptions.removeValue(forKey: peerId)
                    self.scheduleRetryIfStillDesired(peerId: peerId)
                    self.recomputeConflictsAndRelay()
                case .cancelled:
                    DebugTrace.shared.log(
                        "LAN_NET",
                        "client_state state=cancelled peer=\(peerHostName) peerId=\(peerId)"
                    )
                    current.isReady = false
                    current.isAuthenticated = false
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
                guard let stillCur = self.outgoingSubscriptions[peerId],
                      ObjectIdentifier(stillCur.connection) == connId else { return }
                if isComplete || error != nil {
                    if let error {
                        DebugTrace.shared.log(
                            "LAN_NET",
                            "client_recv_error peer=\(stillCur.peerHostName) peerId=\(peerId) eof=\(isComplete) err=\(Self.briefError(error))"
                        )
                    }
                    stillCur.connection.cancel()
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

            // 1. 收到服务端挑战 Nonce -> 用长期共享密钥派生会话密钥并发送带 HMAC 的 sub
            if type == "auth_challenge" {
                guard !sub.isAuthenticated,
                      let serverId = obj["id"] as? String, serverId == sub.peerId,
                      let nonceB64 = obj["nonce"] as? String,
                      let serverNonce = Data(base64Encoded: nonceB64), serverNonce.count == 16,
                      let longTermKey = pairedPeers[sub.peerId]?.symmetricKey else {
                    DebugTrace.shared.log("LAN_NET", "client_auth_challenge_invalid peer=\(sub.peerHostName) peerId=\(sub.peerId)")
                    sub.connection.cancel()
                    return
                }
                let clientNonce = LanPairingCrypto.randomNonce()
                let sessionKey = LanPairingCrypto.deriveSessionKey(
                    longTermKey: longTermKey,
                    serverNonce: serverNonce,
                    clientNonce: clientNonce,
                    serverId: serverId,
                    clientId: instanceId
                )
                let sortedKeys = sub.subscribedKeys.sorted()
                let mac = LanPairingCrypto.subscribeMAC(
                    sessionKey: sessionKey,
                    clientId: instanceId,
                    serverId: serverId,
                    sortedKeys: sortedKeys
                )
                sub.sessionKey = sessionKey
                sendJSON([
                    "type": "sub",
                    "v": 3,
                    "id": instanceId,
                    "keys": sortedKeys,
                    "cnonce": clientNonce.base64EncodedString(),
                    "mac": mac
                ], over: sub.connection)
                continue
            }

            // 2. 收到服务端双向认证确认 auth_ok -> 校验服务端 HMAC 后才正式激活加密共享连接
            if type == "auth_ok" {
                guard !sub.isAuthenticated,
                      let sessionKey = sub.sessionKey,
                      let mac = obj["mac"] as? String,
                      LanPairingCrypto.verifyAuthOKMAC(mac, sessionKey: sessionKey, serverId: sub.peerId, clientId: instanceId) else {
                    DebugTrace.shared.log("LAN_NET", "client_auth_ok_invalid peer=\(sub.peerHostName) peerId=\(sub.peerId)")
                    sub.connection.cancel()
                    return
                }
                sub.isAuthenticated = true
                sub.isReady = true
                sub.txSeq = 0
                sub.lastRxSeq = 0
                DebugTrace.shared.log(
                    "LAN_NET",
                    "client_state state=ready peer=\(sub.peerHostName) peerId=\(sub.peerId) keysCount=\(sub.subscribedKeys.count) auth=hmac_v3"
                )
                if !loggedRelayConnectedPeers.contains(sub.peerId) {
                    loggedRelayConnectedPeers.insert(sub.peerId)
                    onDiagnosticEvent?("log.lan.relay_connected", [sub.peerHostName], false)
                }
                recomputeConflictsAndRelay()
                continue
            }

            // 3. 业务帧（pong / rssi / lost / yield）：严格要求已通过双向认证、序号严格递增且 HMAC 校验通过
            guard sub.isAuthenticated,
                  let sessionKey = sub.sessionKey,
                  let seq = Self.parseUInt64(obj["seq"]),
                  seq > sub.lastRxSeq,
                  let mac = obj["mac"] as? String else {
                DebugTrace.shared.log("LAN_NET", "client_frame_auth_failed peer=\(sub.peerHostName) peerId=\(sub.peerId) type=\(type)")
                sub.connection.cancel()
                return
            }
            let fp = (obj["fp"] as? String) ?? ""
            let rssiVal = obj["rssi"] as? Int
            guard LanPairingCrypto.verifyFrameMAC(
                mac,
                sessionKey: sessionKey,
                direction: "s2c",
                seq: seq,
                type: type,
                fp: fp,
                rssi: rssiVal
            ) else {
                DebugTrace.shared.log("LAN_NET", "client_frame_mac_mismatch peer=\(sub.peerHostName) peerId=\(sub.peerId) type=\(type)")
                sub.connection.cancel()
                return
            }
            sub.lastRxSeq = seq

            if type == "pong" {
                continue
            }
            guard !fp.isEmpty, sub.subscribedKeys.contains(fp) else {
                DebugTrace.shared.logThrottled(
                    key: "lan.drop_unsub.\(sub.peerId).\(fp)",
                    minInterval: 5.0,
                    category: "LAN_NET",
                    "client_drop_unsubscribed_fp peer=\(sub.peerHostName) peerId=\(sub.peerId) type=\(type) fp=\(fp)"
                )
                continue
            }

            if type == "rssi", let rssi = rssiVal, (-110...0).contains(rssi) {
                onRelayedRSSI?(fp, rssi, sub.peerHostName, sub.peerId)
            } else if type == "lost" {
                onRelayedLost?(fp, sub.peerHostName)
            } else if type == "yield" {
                onPeerYieldedBLE?(fp, sub.peerHostName)
            }
        }
    }

    private func scheduleRetryIfStillDesired(peerId: String) {
        guard discoveryEnabled, relayEnabled, isPeerPaired(peerId) else { return }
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

    private static func parseUInt64(_ raw: Any?) -> UInt64? {
        if let u = raw as? UInt64 { return u }
        if let i = raw as? Int, i >= 0 { return UInt64(i) }
        if let n = raw as? NSNumber {
            let v = n.int64Value
            return v >= 0 ? UInt64(v) : nil
        }
        return nil
    }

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
