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
    var onDiagnosticEvent: ((String, [String], Bool) -> Void)?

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
        let connection: NWConnection
        var subscribedKeys: Set<String>
        var buffer = Data()
        var isReady = false
        let createdAt = Date()
        var lastDataReceivedAt = Date()
        var pendingPingSentAt: Date? = nil

        init(peerId: String, peerHostName: String, connection: NWConnection, keys: Set<String>) {
            self.peerId = peerId
            self.peerHostName = peerHostName
            self.connection = connection
            self.subscribedKeys = keys
        }
    }
    private var outgoingSubscriptions: [String: OutgoingSubscription] = [:]
    private var retryTimers: [String: Timer] = [:]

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
            "apple device", "bluetooth device"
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
        for sub in matching {
            sub.connection.send(content: data, completion: .idempotent)
        }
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
                sub.connection.cancel()
                outgoingSubscriptions.removeValue(forKey: peerId)
                retryTimers[peerId]?.invalidate()
                retryTimers.removeValue(forKey: peerId)
                needRecompute = true
            } else {
                if peers[peerId]?.protocolVersion ?? 1 >= 2, sub.pendingPingSentAt == nil {
                    sub.pendingPingSentAt = now
                }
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
                        sub.connection.send(content: pingData, completion: .idempotent)
                    }
                }
            } else {
                // 兼容旧版（v1，不回 pong）对端：留足高于 12 秒 activeFPs 窗口 + Bonjour 传播延迟的宽限，不误杀静默连接
                if peerHolding && now.timeIntervalSince(sub.lastDataReceivedAt) > 20.0 {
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
                if case .failed = state {
                    self?.listener?.cancel()
                    self?.listener = nil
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
                if case .failed = state {
                    self?.browser?.cancel()
                    self?.browser = nil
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
                case .failed, .cancelled:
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
                        currentSub.connection.cancel()
                        self.incomingSubscribers.removeValue(forKey: subId)
                        return
                    }
                    self.drainIncomingLines(for: currentSub)
                }
                if isComplete || error != nil {
                    currentSub.connection.cancel()
                    self.incomingSubscribers.removeValue(forKey: subId)
                } else if self.relayEnabled {
                    self.receiveFromIncomingSubscriber(subId: subId)
                } else {
                    currentSub.connection.cancel()
                    self.incomingSubscribers.removeValue(forKey: subId)
                }
            }
        }
    }

    private func drainIncomingLines(for sub: IncomingSubscriber) {
        while let newlineIndex = sub.buffer.firstIndex(of: 0x0A) {
            let lineData = sub.buffer.prefix(upTo: newlineIndex)
            sub.buffer.removeSubrange(...newlineIndex)
            guard !lineData.isEmpty,
                  let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
                  let type = obj["type"] as? String else { continue }

            if type == "sub", let reqKeys = obj["keys"] as? [String] {
                let localFPs = Set(localKeys.map { $0.fingerprint })
                let allowed = Set(reqKeys).intersection(localFPs)
                sub.peerId = (obj["id"] as? String) ?? ""
                sub.subscribedKeys = allowed
                if allowed.isEmpty {
                    sub.connection.cancel()
                    incomingSubscribers.removeValue(forKey: sub.id)
                    return
                }
                pushCachedRSSI(to: sub)
                sendPong(to: sub)
            } else if type == "ping" {
                pushCachedRSSI(to: sub)
                sendPong(to: sub)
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

        // 建立或更新需要的订阅（若某对端正处于失败退避计时中，待退避到期后再重连）
        for (peerId, target) in desired {
            if let existing = outgoingSubscriptions[peerId] {
                if existing.subscribedKeys != target.keys {
                    existing.subscribedKeys = target.keys
                    if existing.isReady {
                        sendSubscribePacket(to: existing)
                    }
                }
                continue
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
                    self.sendSubscribePacket(to: current)
                    self.receiveFromOutgoingSubscription(peerId: peerId, connId: connId)
                    if !self.loggedRelayConnectedPeers.contains(peerId) {
                        self.loggedRelayConnectedPeers.insert(peerId)
                        self.onDiagnosticEvent?("log.lan.relay_connected", [peerHostName], false)
                    }
                    self.recomputeConflictsAndRelay()
                case .waiting:
                    // Apple Network.framework 在对端重启换端口 / ECONNREFUSED 时会进入 .waiting 而非 .failed，
                    // 必须主动取消并按退避重新解析 Bonjour 端口，否则会永久僵死无套接字！
                    current.isReady = false
                    current.connection.cancel()
                    self.outgoingSubscriptions.removeValue(forKey: peerId)
                    self.scheduleRetryIfStillDesired(peerId: peerId)
                    self.recomputeConflictsAndRelay()
                case .failed, .cancelled:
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
