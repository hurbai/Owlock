import XCTest
import Network
@testable import Owlock

@MainActor
final class MacLanCoordinatorTests: XCTestCase {

    func testShouldYieldBLEFourDecibelArbitration() {
        let coordinator = MacLanCoordinator(instanceId: "aaaaaaaa")

        // Peer stronger by >= 4 dB -> yield even though local instanceId is smaller
        XCTAssertTrue(coordinator.shouldYieldBLE(localRSSI: -70, peerRSSI: -66, toPeerId: "zzzzzzzz"))
        XCTAssertTrue(coordinator.shouldYieldBLE(localRSSI: -70, peerRSSI: -65, toPeerId: "zzzzzzzz"))

        // Local stronger by >= 4 dB -> keep BLE even though local instanceId is larger
        let larger = MacLanCoordinator(instanceId: "zzzzzzzz")
        XCTAssertFalse(larger.shouldYieldBLE(localRSSI: -66, peerRSSI: -70, toPeerId: "aaaaaaaa"))
        XCTAssertFalse(larger.shouldYieldBLE(localRSSI: -64, peerRSSI: -70, toPeerId: "aaaaaaaa"))
    }

    func testShouldYieldBLEDeterministicTieBreakWithinThreeDecibels() {
        let lower = MacLanCoordinator(instanceId: "1111aaaa")
        let higher = MacLanCoordinator(instanceId: "9999ffff")

        // Within ±3 dB, higher instanceId yields to lower instanceId (anti-ping-pong)
        for (local, peer) in [(-68, -68), (-70, -67), (-67, -70)] {
            XCTAssertFalse(
                lower.shouldYieldBLE(localRSSI: local, peerRSSI: peer, toPeerId: "9999ffff"),
                "Lower instanceId should keep BLE for local=\(local), peer=\(peer)"
            )
            XCTAssertTrue(
                higher.shouldYieldBLE(localRSSI: local, peerRSSI: peer, toPeerId: "1111aaaa"),
                "Higher instanceId should yield BLE for local=\(local), peer=\(peer)"
            )
        }

        // Nil localRSSI also falls back to deterministic tie-break
        XCTAssertFalse(lower.shouldYieldBLE(localRSSI: nil, peerRSSI: -65, toPeerId: "9999ffff"))
        XCTAssertTrue(higher.shouldYieldBLE(localRSSI: nil, peerRSSI: -65, toPeerId: "1111aaaa"))
    }

    func testFingerprintDeterminismAndGenericNameFiltering() {
        let fp1 = MacLanCoordinator.fingerprint(for: "  Alice's iPhone  ")
        let fp2 = MacLanCoordinator.fingerprint(for: "alice's iphone")
        XCTAssertNotNil(fp1)
        XCTAssertEqual(fp1?.count, 8)
        XCTAssertEqual(fp1, fp2)

        let fpOther = MacLanCoordinator.fingerprint(for: "Bob's Watch")
        XCTAssertNotNil(fpOther)
        XCTAssertNotEqual(fp1, fpOther)

        // Generic placeholder names must be filtered out
        let genericNames = [
            "", "   ", "未知设备", "未知裝置", "Unknown", "unknown device",
            "Apple Device", "Bluetooth Device",
            "iPhone", "Apple Watch", "iPad"
        ]
        for generic in genericNames {
            XCTAssertNil(
                MacLanCoordinator.fingerprint(for: generic),
                "Expected generic name '\(generic)' to produce nil fingerprint"
            )
        }
    }

    func testPeerInfoEqualityIncludesEndpoint() {
        let ep1 = NWEndpoint.hostPort(host: .ipv4(.loopback), port: 12345)
        let ep2 = NWEndpoint.hostPort(host: .ipv4(.loopback), port: 12346)
        let a = MacLanCoordinator.PeerInfo(
            id: "peer1",
            hostName: "Mac mini",
            boundKeys: ["5fbb40ae"],
            connectedKeys: ["5fbb40ae"],
            relayEnabled: true,
            protocolVersion: 2,
            endpoint: ep1
        )
        let bSame = MacLanCoordinator.PeerInfo(
            id: "peer1",
            hostName: "Mac mini",
            boundKeys: ["5fbb40ae"],
            connectedKeys: ["5fbb40ae"],
            relayEnabled: true,
            protocolVersion: 2,
            endpoint: ep1
        )
        let cNewPort = MacLanCoordinator.PeerInfo(
            id: "peer1",
            hostName: "Mac mini",
            boundKeys: ["5fbb40ae"],
            connectedKeys: ["5fbb40ae"],
            relayEnabled: true,
            protocolVersion: 2,
            endpoint: ep2
        )
        XCTAssertEqual(a, bSame)
        XCTAssertNotEqual(a, cNewPort, "PeerInfo equality must detect endpoint port changes so clients reconnect")
    }

    func testValidatedIncomingSubscriptionKeysEnforcesBonjourPeerAndSharedBounds() {
        let ep = NWEndpoint.hostPort(host: .ipv4(.loopback), port: 12345)
        let relayPeer = MacLanCoordinator.PeerInfo(
            id: "peerA",
            hostName: "MacBook",
            boundKeys: ["fp_shared", "fp_peer_only"],
            connectedKeys: [],
            relayEnabled: true,
            protocolVersion: 2,
            endpoint: ep
        )
        let noRelayPeer = MacLanCoordinator.PeerInfo(
            id: "peerB",
            hostName: "OtherMac",
            boundKeys: ["fp_shared"],
            connectedKeys: [],
            relayEnabled: false,
            protocolVersion: 2,
            endpoint: ep
        )
        let knownPeers = ["peerA": relayPeer, "peerB": noRelayPeer]
        let localKeys: Set<String> = ["fp_shared", "fp_local_only"]

        // Unknown peer not seen via Bonjour must be rejected
        XCTAssertNil(MacLanCoordinator.validatedIncomingSubscriptionKeys(
            peerId: "stranger",
            requestedKeys: ["fp_shared"],
            localKeys: localKeys,
            knownPeers: knownPeers
        ))

        // Peer with relayEnabled == false must be rejected
        XCTAssertNil(MacLanCoordinator.validatedIncomingSubscriptionKeys(
            peerId: "peerB",
            requestedKeys: ["fp_shared"],
            localKeys: localKeys,
            knownPeers: knownPeers
        ))

        // Known peer requesting keys outside local ∩ peer.boundKeys gets clamped strictly to shared overlap
        let allowed = MacLanCoordinator.validatedIncomingSubscriptionKeys(
            peerId: "peerA",
            requestedKeys: ["fp_shared", "fp_local_only", "fp_peer_only", "fp_fake"],
            localKeys: localKeys,
            knownPeers: knownPeers
        )
        XCTAssertEqual(allowed, ["fp_shared"])

        // Known peer requesting only unshared keys must be rejected
        XCTAssertNil(MacLanCoordinator.validatedIncomingSubscriptionKeys(
            peerId: "peerA",
            requestedKeys: ["fp_local_only", "fp_fake"],
            localKeys: localKeys,
            knownPeers: knownPeers
        ))
    }

    func testLanProbePolicyBlocksCrosstalkWhenPeerCloseEnough() {
        let now = Date()
        XCTAssertEqual(MacLanCoordinator.LanProbePolicy.peerCloseEnoughRSSI, -48)
        XCTAssertEqual(MacLanCoordinator.LanProbePolicy.probeCooldownSeconds, 8.0)
        XCTAssertEqual(MacLanCoordinator.LanProbePolicy.peerShiftDeltaForReprobe, 4)

        // Peer is right next to user's keyboard (-48 dBm or stronger) -> locked peer stays quietly yielded
        XCTAssertFalse(MacLanCoordinator.LanProbePolicy.shouldKeepLocalBLEOpenForLockedProbe(
            isScreenLocked: true,
            isApproachArmed: true,
            peerRSSI: -48,
            lastProbePeerRSSI: nil,
            probeWindowStart: nil,
            lastProbeRequestedAt: .distantPast,
            now: now
        ))
        XCTAssertFalse(MacLanCoordinator.LanProbePolicy.shouldKeepLocalBLEOpenForLockedProbe(
            isScreenLocked: true,
            isApproachArmed: true,
            peerRSSI: -42,
            lastProbePeerRSSI: nil,
            probeWindowStart: nil,
            lastProbeRequestedAt: .distantPast,
            now: now
        ))

        // Mid-range peer signal (-49..-56 dBm, e.g. same desk/nearby Mac) does NOT suppress initial locked probe
        for rssi in [-49, -52, -56] {
            XCTAssertTrue(MacLanCoordinator.LanProbePolicy.shouldKeepLocalBLEOpenForLockedProbe(
                isScreenLocked: true,
                isApproachArmed: true,
                peerRSSI: rssi,
                lastProbePeerRSSI: nil,
                probeWindowStart: nil,
                lastProbeRequestedAt: .distantPast,
                now: now
            ), "Expected peerRSSI \(rssi) to allow initial locked probe")
        }
    }

    func testLanProbePolicyOpensWindowAndTriggersBidirectionalReprobeThenBacksOff() {
        let t0 = Date(timeIntervalSince1970: 1_000)

        // First non-close peer signal (-64 dBm) opens local BLE probe window
        XCTAssertTrue(MacLanCoordinator.LanProbePolicy.shouldKeepLocalBLEOpenForLockedProbe(
            isScreenLocked: true,
            isApproachArmed: true,
            peerRSSI: -64,
            lastProbePeerRSSI: nil,
            probeWindowStart: nil,
            lastProbeRequestedAt: .distantPast,
            now: t0
        ))

        // At +1.5s: wait for local BLE first, do not send probe yet
        XCTAssertFalse(MacLanCoordinator.LanProbePolicy.shouldSendProbeRequest(
            probeWindowStart: t0,
            lastProbeRequestedAt: .distantPast,
            hasFreshLocalBLE: false,
            now: t0.addingTimeInterval(1.5)
        ))

        // At +2.1s without local BLE: send polite probe request to peer
        let probeSentAt = t0.addingTimeInterval(2.1)
        XCTAssertTrue(MacLanCoordinator.LanProbePolicy.shouldSendProbeRequest(
            probeWindowStart: t0,
            lastProbeRequestedAt: .distantPast,
            hasFreshLocalBLE: false,
            now: probeSentAt
        ))

        // If local BLE already connected, never send probe
        XCTAssertFalse(MacLanCoordinator.LanProbePolicy.shouldSendProbeRequest(
            probeWindowStart: t0,
            lastProbeRequestedAt: .distantPast,
            hasFreshLocalBLE: true,
            now: probeSentAt
        ))

        // After 5.5s window expires, close window and return to quiet yield
        XCTAssertFalse(MacLanCoordinator.LanProbePolicy.shouldKeepLocalBLEOpenForLockedProbe(
            isScreenLocked: true,
            isApproachArmed: true,
            peerRSSI: -64,
            lastProbePeerRSSI: -64,
            probeWindowStart: t0,
            lastProbeRequestedAt: probeSentAt,
            now: t0.addingTimeInterval(5.6)
        ))

        // Steady-state small jitter (< 4 dB in either direction) does NOT re-probe repeatedly
        for steadyRSSI in [-63, -61, -60, -59, -57] {
            XCTAssertFalse(MacLanCoordinator.LanProbePolicy.shouldKeepLocalBLEOpenForLockedProbe(
                isScreenLocked: true,
                isApproachArmed: true,
                peerRSSI: steadyRSSI,
                lastProbePeerRSSI: -60,
                probeWindowStart: nil,
                lastProbeRequestedAt: probeSentAt,
                now: probeSentAt.addingTimeInterval(20.0)
            ), "Expected steady RSSI \(steadyRSSI) (delta < 4 dB from -60) to stay quietly yielded")
        }

        // Within 8s cooldown, even a >= 4 dB shift waits until cooldown elapses
        XCTAssertFalse(MacLanCoordinator.LanProbePolicy.shouldKeepLocalBLEOpenForLockedProbe(
            isScreenLocked: true,
            isApproachArmed: true,
            peerRSSI: -58,
            lastProbePeerRSSI: -64,
            probeWindowStart: nil,
            lastProbeRequestedAt: probeSentAt,
            now: probeSentAt.addingTimeInterval(7.9)
        ))

        // Positive shift (+6 dB: doorway -64 -> walking toward MacBook where peer jumps to -58) triggers reprobe after 8s cooldown
        XCTAssertTrue(MacLanCoordinator.LanProbePolicy.shouldKeepLocalBLEOpenForLockedProbe(
            isScreenLocked: true,
            isApproachArmed: true,
            peerRSSI: -58,
            lastProbePeerRSSI: -64,
            probeWindowStart: nil,
            lastProbeRequestedAt: probeSentAt,
            now: probeSentAt.addingTimeInterval(8.0)
        ))

        // Negative shift (-5 dB: user walks away from peer -60 -> -65) triggers reprobe after 8s cooldown
        XCTAssertTrue(MacLanCoordinator.LanProbePolicy.shouldKeepLocalBLEOpenForLockedProbe(
            isScreenLocked: true,
            isApproachArmed: true,
            peerRSSI: -65,
            lastProbePeerRSSI: -60,
            probeWindowStart: nil,
            lastProbeRequestedAt: probeSentAt,
            now: probeSentAt.addingTimeInterval(8.0)
        ))

        // Walking away after previously being close to peer (-46 -> -55, shift 9 >= 4) triggers reprobe cleanly
        XCTAssertTrue(MacLanCoordinator.LanProbePolicy.shouldKeepLocalBLEOpenForLockedProbe(
            isScreenLocked: true,
            isApproachArmed: true,
            peerRSSI: -55,
            lastProbePeerRSSI: -46,
            probeWindowStart: nil,
            lastProbeRequestedAt: .distantPast,
            now: t0
        ))

        // Far-field noise jitter (<= -84 dBm, e.g. phone in living room bouncing -95 <-> -88) must NOT trigger endless reprobes
        XCTAssertFalse(MacLanCoordinator.LanProbePolicy.shouldKeepLocalBLEOpenForLockedProbe(
            isScreenLocked: true,
            isApproachArmed: true,
            peerRSSI: -88,
            lastProbePeerRSSI: -95,
            probeWindowStart: nil,
            lastProbeRequestedAt: probeSentAt,
            now: probeSentAt.addingTimeInterval(20.0)
        ))
        XCTAssertFalse(MacLanCoordinator.LanProbePolicy.shouldKeepLocalBLEOpenForLockedProbe(
            isScreenLocked: true,
            isApproachArmed: true,
            peerRSSI: -84,
            lastProbePeerRSSI: -95,
            probeWindowStart: nil,
            lastProbeRequestedAt: probeSentAt,
            now: probeSentAt.addingTimeInterval(20.0)
        ))

        // Returning toward the study (> -84 dBm, e.g. -95 -> -80) immediately wakes reprobe again
        XCTAssertTrue(MacLanCoordinator.LanProbePolicy.shouldKeepLocalBLEOpenForLockedProbe(
            isScreenLocked: true,
            isApproachArmed: true,
            hasConfirmedDeepDeparture: true,
            peerRSSI: -80,
            lastProbePeerRSSI: -95,
            probeWindowStart: nil,
            lastProbeRequestedAt: probeSentAt,
            now: probeSentAt.addingTimeInterval(8.0)
        ))

        // Deep departure confirmed + peer still in far-field noise (<= -84 dBm) stays quiet even after 30s silence resets lastProbePeerRSSI to nil
        XCTAssertFalse(MacLanCoordinator.LanProbePolicy.shouldKeepLocalBLEOpenForLockedProbe(
            isScreenLocked: true,
            isApproachArmed: true,
            hasConfirmedDeepDeparture: true,
            peerRSSI: -92,
            lastProbePeerRSSI: nil,
            probeWindowStart: nil,
            lastProbeRequestedAt: .distantPast,
            now: probeSentAt.addingTimeInterval(60.0)
        ))
        XCTAssertFalse(MacLanCoordinator.LanProbePolicy.shouldKeepLocalBLEOpenForLockedProbe(
            isScreenLocked: true,
            isApproachArmed: true,
            hasConfirmedDeepDeparture: true,
            peerRSSI: -84,
            lastProbePeerRSSI: nil,
            probeWindowStart: nil,
            lastProbeRequestedAt: .distantPast,
            now: probeSentAt.addingTimeInterval(60.0)
        ))
        // As soon as peer rises above -84 dBm (-83 dBm) with lastProbePeerRSSI == nil, probe opens immediately
        XCTAssertTrue(MacLanCoordinator.LanProbePolicy.shouldKeepLocalBLEOpenForLockedProbe(
            isScreenLocked: true,
            isApproachArmed: true,
            hasConfirmedDeepDeparture: true,
            peerRSSI: -83,
            lastProbePeerRSSI: nil,
            probeWindowStart: nil,
            lastProbeRequestedAt: .distantPast,
            now: probeSentAt.addingTimeInterval(60.0)
        ))
    }

    func testLanProbePolicyHostAcceptsOrDeclinesProbeAndThreshold() {
        let now = Date(timeIntervalSince1970: 2_000)

        // Declines if not actually holding an active .connected BLE link
        XCTAssertFalse(MacLanCoordinator.LanProbePolicy.shouldAcceptPeerProbeRequest(
            localRSSI: -92,
            isHoldingActiveBLE: false,
            isUserActivelyTypingOrMoving: false,
            lastHandoverAt: .distantPast,
            now: now
        ))

        // Declines if user actively typing/moving or phone is right next to host (>= -48 dBm) or within 8s cooldown
        XCTAssertFalse(MacLanCoordinator.LanProbePolicy.shouldAcceptPeerProbeRequest(
            localRSSI: -66,
            isHoldingActiveBLE: true,
            isUserActivelyTypingOrMoving: true,
            lastHandoverAt: .distantPast,
            now: now
        ))
        XCTAssertFalse(MacLanCoordinator.LanProbePolicy.shouldAcceptPeerProbeRequest(
            localRSSI: -48,
            isHoldingActiveBLE: true,
            isUserActivelyTypingOrMoving: false,
            lastHandoverAt: .distantPast,
            now: now
        ))
        XCTAssertFalse(MacLanCoordinator.LanProbePolicy.shouldAcceptPeerProbeRequest(
            localRSSI: -44,
            isHoldingActiveBLE: true,
            isUserActivelyTypingOrMoving: false,
            lastHandoverAt: .distantPast,
            now: now
        ))
        XCTAssertFalse(MacLanCoordinator.LanProbePolicy.shouldAcceptPeerProbeRequest(
            localRSSI: -66,
            isHoldingActiveBLE: true,
            isUserActivelyTypingOrMoving: false,
            lastHandoverAt: now.addingTimeInterval(-7.5),
            now: now
        ))

        // Accepts politely when connected, idle and < -48 dBm (including -52 dBm) once 8s cooldown has elapsed
        XCTAssertTrue(MacLanCoordinator.LanProbePolicy.shouldAcceptPeerProbeRequest(
            localRSSI: -52,
            isHoldingActiveBLE: true,
            isUserActivelyTypingOrMoving: false,
            lastHandoverAt: now.addingTimeInterval(-8.0),
            now: now
        ))
        XCTAssertTrue(MacLanCoordinator.LanProbePolicy.shouldAcceptPeerProbeRequest(
            localRSSI: -66,
            isHoldingActiveBLE: true,
            isUserActivelyTypingOrMoving: false,
            lastHandoverAt: now.addingTimeInterval(-8.5),
            now: now
        ))

        // Earlier weak-handover threshold uses max(lock - 2, unlock - 2)
        XCTAssertEqual(
            MacLanCoordinator.LanProbePolicy.activeWeakHandoverThreshold(unlockThreshold: -64, lockThreshold: -74),
            -66
        )
        XCTAssertEqual(
            MacLanCoordinator.LanProbePolicy.activeWeakHandoverThreshold(unlockThreshold: -70, lockThreshold: -68),
            -70
        )
    }

    func testActiveWeakHandoverRequiresUnlockedActiveConnectedBLEAndLockedLocalIsNotPollutedByRelay() {
        // Locked far-field (e.g. phone in living room at -95 dBm) must NEVER loop active weak handover yield
        XCTAssertFalse(MacLanCoordinator.LanProbePolicy.shouldTriggerActiveWeakHandover(
            isScreenLocked: true,
            hasSharedPeer: true,
            isHoldingActiveBLE: true,
            isUserActivelyTypingOrMoving: false,
            filteredRSSI: -95,
            unlockThreshold: -63,
            lockThreshold: -69
        ))
        // Not connected (e.g. passive scan) must NEVER trigger active weak handover yield
        XCTAssertFalse(MacLanCoordinator.LanProbePolicy.shouldTriggerActiveWeakHandover(
            isScreenLocked: false,
            hasSharedPeer: true,
            isHoldingActiveBLE: false,
            isUserActivelyTypingOrMoving: false,
            filteredRSSI: -90,
            unlockThreshold: -63,
            lockThreshold: -69
        ))
        // Unlocked + actively connected & idle & weak below threshold -> yields politely
        XCTAssertTrue(MacLanCoordinator.LanProbePolicy.shouldTriggerActiveWeakHandover(
            isScreenLocked: false,
            hasSharedPeer: true,
            isHoldingActiveBLE: true,
            isUserActivelyTypingOrMoving: false,
            filteredRSSI: -79,
            unlockThreshold: -63,
            lockThreshold: -69
        ))
        // User typing -> never yields
        XCTAssertFalse(MacLanCoordinator.LanProbePolicy.shouldTriggerActiveWeakHandover(
            isScreenLocked: false,
            hasSharedPeer: true,
            isHoldingActiveBLE: true,
            isUserActivelyTypingOrMoving: true,
            filteredRSSI: -79,
            unlockThreshold: -63,
            lockThreshold: -69
        ))

        // Locked with fresh local BLE + open probe window or pending hit1 must NOT feed LAN RSSI into local smoother/hits
        XCTAssertFalse(MacLanCoordinator.LanProbePolicy.shouldFeedRelayedSignalIntoLocalState(
            isScreenLocked: true,
            hasFreshLocalBLE: true,
            keepLocalOpenForProbe: true,
            hasPendingApproachHit: false
        ))
        XCTAssertFalse(MacLanCoordinator.LanProbePolicy.shouldFeedRelayedSignalIntoLocalState(
            isScreenLocked: true,
            hasFreshLocalBLE: true,
            keepLocalOpenForProbe: false,
            hasPendingApproachHit: true
        ))
        // Locked with NO fresh local BLE -> still accepts LAN relay for departure sync / wake input
        XCTAssertTrue(MacLanCoordinator.LanProbePolicy.shouldFeedRelayedSignalIntoLocalState(
            isScreenLocked: true,
            hasFreshLocalBLE: false,
            keepLocalOpenForProbe: true,
            hasPendingApproachHit: false
        ))
        // Unlocked -> normal LAN relay arbitration allowed
        XCTAssertTrue(MacLanCoordinator.LanProbePolicy.shouldFeedRelayedSignalIntoLocalState(
            isScreenLocked: false,
            hasFreshLocalBLE: true,
            keepLocalOpenForProbe: false,
            hasPendingApproachHit: false
        ))
    }

    func testApproachSprintProtectsLocalBLEFromPrematureLanYield() {
        // Real incident (20:46:53): Mac mini at hit1 (-65 >= -66) receives peer -59 -> MUST protect local BLE
        XCTAssertTrue(MacLanCoordinator.LanProbePolicy.shouldProtectLocalBLEForApproachSprint(
            isScreenLocked: true,
            isApproachArmed: true,
            hasFreshLocalBLE: true,
            localEffectiveRSSI: -65,
            peerRSSI: -59,
            targetRSSI: -66,
            consecutiveApproachHits: 1
        ))
        // Even if peer is face-to-face (-46), once this Mac already hit1 (>= target), finish the last 0.5s unlock first
        XCTAssertTrue(MacLanCoordinator.LanProbePolicy.shouldProtectLocalBLEForApproachSprint(
            isScreenLocked: true,
            isApproachArmed: true,
            hasFreshLocalBLE: true,
            localEffectiveRSSI: -65,
            peerRSSI: -46,
            targetRSSI: -66,
            consecutiveApproachHits: 1
        ))
        // Approaching within 4 dB of unlock (-69 vs -66) while peer is not face-to-face (-59 < -48) -> protect sprint
        XCTAssertTrue(MacLanCoordinator.LanProbePolicy.shouldProtectLocalBLEForApproachSprint(
            isScreenLocked: true,
            isApproachArmed: true,
            hasFreshLocalBLE: true,
            localEffectiveRSSI: -69,
            peerRSSI: -59,
            targetRSSI: -66,
            consecutiveApproachHits: 0
        ))
        // Sitting face-to-face at peer (-42 >= -48) while this Mac is below unlock (-69, hits=0) -> yield politely (no contention)
        XCTAssertFalse(MacLanCoordinator.LanProbePolicy.shouldProtectLocalBLEForApproachSprint(
            isScreenLocked: true,
            isApproachArmed: true,
            hasFreshLocalBLE: true,
            localEffectiveRSSI: -69,
            peerRSSI: -42,
            targetRSSI: -66,
            consecutiveApproachHits: 0
        ))
        // Far away (-75 < -66 - 4) with hits=0 -> does not block normal yield
        XCTAssertFalse(MacLanCoordinator.LanProbePolicy.shouldProtectLocalBLEForApproachSprint(
            isScreenLocked: true,
            isApproachArmed: true,
            hasFreshLocalBLE: true,
            localEffectiveRSSI: -75,
            peerRSSI: -59,
            targetRSSI: -66,
            consecutiveApproachHits: 0
        ))
        // Unlocked -> normal LAN handover applies
        XCTAssertFalse(MacLanCoordinator.LanProbePolicy.shouldProtectLocalBLEForApproachSprint(
            isScreenLocked: false,
            isApproachArmed: false,
            hasFreshLocalBLE: true,
            localEffectiveRSSI: -65,
            peerRSSI: -59,
            targetRSSI: -66,
            consecutiveApproachHits: 0
        ))
    }

    func testLanHandoverPeerDropDetectionAndSilenceAutoLockDeferral() {
        let activePeer = MacLanCoordinator.ConflictNotice(
            peerId: "peer-a",
            peerHostName: "hurbai",
            deviceNames: ["iPhone 15 Pro"],
            peerHoldingActiveBLE: true,
            peerRelayEnabled: true,
            isActivelyRelaying: true
        )
        let droppedHoldPeer = MacLanCoordinator.ConflictNotice(
            peerId: "peer-a",
            peerHostName: "hurbai",
            deviceNames: ["iPhone 15 Pro"],
            peerHoldingActiveBLE: false,
            peerRelayEnabled: true,
            isActivelyRelaying: false
        )
        let droppedTcpOnlyPeer = MacLanCoordinator.ConflictNotice(
            peerId: "peer-a",
            peerHostName: "hurbai",
            deviceNames: ["iPhone 15 Pro"],
            peerHoldingActiveBLE: true,
            peerRelayEnabled: true,
            isActivelyRelaying: false
        )
        let passiveBoundPeer = MacLanCoordinator.ConflictNotice(
            peerId: "peer-a",
            peerHostName: "hurbai",
            deviceNames: ["iPhone 15 Pro"],
            peerHoldingActiveBLE: false,
            peerRelayEnabled: true,
            isActivelyRelaying: false
        )

        // Real incident (21:02:44): peer TXT drops connected=[] -> detected as active relay drop
        XCTAssertTrue(MacLanCoordinator.LanProbePolicy.didActiveRelayPeerDrop(
            previous: [activePeer],
            current: [droppedHoldPeer],
            hadYieldedTargets: false
        ))
        // Abrupt crash / update exit where TCP drops before mDNS TXT expires -> detected immediately
        XCTAssertTrue(MacLanCoordinator.LanProbePolicy.didActiveRelayPeerDrop(
            previous: [activePeer],
            current: [droppedTcpOnlyPeer],
            hadYieldedTargets: false
        ))
        // All peers disappear while local Mac was yielded -> detected
        XCTAssertTrue(MacLanCoordinator.LanProbePolicy.didActiveRelayPeerDrop(
            previous: [passiveBoundPeer],
            current: [],
            hadYieldedTargets: true
        ))
        // Steady state or peer gaining connection -> NOT a drop
        XCTAssertFalse(MacLanCoordinator.LanProbePolicy.didActiveRelayPeerDrop(
            previous: [activePeer],
            current: [activePeer],
            hadYieldedTargets: true
        ))
        XCTAssertFalse(MacLanCoordinator.LanProbePolicy.didActiveRelayPeerDrop(
            previous: [passiveBoundPeer],
            current: [activePeer],
            hadYieldedTargets: false
        ))

        // Silence auto-lock deferral during 10s LAN handover grace (e.g. peer restarted for update)
        XCTAssertEqual(MacLanCoordinator.LanProbePolicy.handoverSilenceLockGraceSeconds, 10.0)
        XCTAssertTrue(MacLanCoordinator.LanProbePolicy.shouldDeferSilenceAutoLockForLanHandover(
            lanRelayActive: true,
            sinceHandoverTransition: 1.9,
            allKeysExplicitlyWeak: false
        ))
        XCTAssertTrue(MacLanCoordinator.LanProbePolicy.shouldDeferSilenceAutoLockForLanHandover(
            lanRelayActive: true,
            sinceHandoverTransition: 9.9,
            allKeysExplicitlyWeak: false
        ))
        // Once 10s handover grace elapses, genuine departure locks cleanly
        XCTAssertFalse(MacLanCoordinator.LanProbePolicy.shouldDeferSilenceAutoLockForLanHandover(
            lanRelayActive: true,
            sinceHandoverTransition: 10.0,
            allKeysExplicitlyWeak: false
        ))
        // If all keys already explicitly measured weak (< lockRssiThreshold), never delay auto-lock
        XCTAssertFalse(MacLanCoordinator.LanProbePolicy.shouldDeferSilenceAutoLockForLanHandover(
            lanRelayActive: true,
            sinceHandoverTransition: 2.0,
            allKeysExplicitlyWeak: true
        ))
        // If LAN signal relay is disabled, never defer
        XCTAssertFalse(MacLanCoordinator.LanProbePolicy.shouldDeferSilenceAutoLockForLanHandover(
            lanRelayActive: false,
            sinceHandoverTransition: 2.0,
            allKeysExplicitlyWeak: false
        ))
    }

    func testShouldPublishActiveLocalKeyPreventsGhostHostAndRoutineReconnectCollision() {
        // Passive single-packet scan (not connected, not previously active) -> must NOT claim active host
        XCTAssertFalse(MacLanCoordinator.LanProbePolicy.shouldPublishActiveLocalKey(
            isTargetConnected: false,
            isLanYielded: false,
            wasPreviouslyActive: false,
            secondsSinceLocalSeen: 0.2
        ))
        // Truly connected host with fresh local reading -> publishes active host
        XCTAssertTrue(MacLanCoordinator.LanProbePolicy.shouldPublishActiveLocalKey(
            isTargetConnected: true,
            isLanYielded: false,
            wasPreviouslyActive: false,
            secondsSinceLocalSeen: 1.0
        ))
        // Routine 66s iOS idle disconnect (CBErrorDomain:7, 0.4s-5.9s reconnect gap) -> hold active claim, do NOT send_lost
        XCTAssertTrue(MacLanCoordinator.LanProbePolicy.shouldPublishActiveLocalKey(
            isTargetConnected: false,
            isLanYielded: false,
            wasPreviouslyActive: true,
            secondsSinceLocalSeen: 0.4
        ))
        XCTAssertTrue(MacLanCoordinator.LanProbePolicy.shouldPublishActiveLocalKey(
            isTargetConnected: false,
            isLanYielded: false,
            wasPreviouslyActive: true,
            secondsSinceLocalSeen: 6.0
        ))
        // Beyond 6s hold without reconnecting -> drop active claim so peer can take over
        XCTAssertFalse(MacLanCoordinator.LanProbePolicy.shouldPublishActiveLocalKey(
            isTargetConnected: false,
            isLanYielded: false,
            wasPreviouslyActive: true,
            secondsSinceLocalSeen: 6.1
        ))
        // Explicitly yielded host -> drops active claim immediately
        XCTAssertFalse(MacLanCoordinator.LanProbePolicy.shouldPublishActiveLocalKey(
            isTargetConnected: false,
            isLanYielded: true,
            wasPreviouslyActive: true,
            secondsSinceLocalSeen: 0.2
        ))
    }
}

final class MacUpdateManagerTests: XCTestCase {

    // MARK: - SemVer Comparison

    func testCompareVersionsSemVerAndPrerelease() {
        XCTAssertEqual(MacUpdateManager.compareVersions("1.0.24", "v1.0.24"), .orderedSame)
        XCTAssertEqual(MacUpdateManager.compareVersions("V1.2", "1.2.0"), .orderedSame)
        XCTAssertEqual(MacUpdateManager.compareVersions("1.0.9", "1.0.10"), .orderedAscending)
        XCTAssertEqual(MacUpdateManager.compareVersions("1.9.9", "1.10.0"), .orderedAscending)
        XCTAssertEqual(MacUpdateManager.compareVersions("2.0.0", "1.99.99"), .orderedDescending)

        // Stable release > prerelease of same version
        XCTAssertEqual(MacUpdateManager.compareVersions("1.6.0", "1.6.0-beta.1"), .orderedDescending)
        XCTAssertEqual(MacUpdateManager.compareVersions("1.6.0-rc.1", "1.6.0"), .orderedAscending)

        // Numeric prerelease ordering
        XCTAssertEqual(MacUpdateManager.compareVersions("1.6.0-beta.2", "1.6.0-beta.10"), .orderedAscending)
        XCTAssertEqual(MacUpdateManager.compareVersions("1.6.0-alpha.1", "1.6.0-beta.1"), .orderedAscending)
        XCTAssertEqual(MacUpdateManager.compareVersions("1.6.0-rc.1", "1.6.0-rc.1"), .orderedSame)
    }

    // MARK: - SHA-256 Parsing

    func testParseSHA256StandardFormats() {
        let hashA = String(repeating: "a", count: 64)
        let hashB = String(repeating: "b", count: 64)

        XCTAssertEqual(
            MacUpdateManager.parseSHA256(from: "\(hashA)  Owlock-v1.0.24.zip\n", matchingFilename: "Owlock-v1.0.24.zip"),
            hashA
        )
        XCTAssertEqual(
            MacUpdateManager.parseSHA256(from: "\(hashA) *dist/Owlock-v1.0.24.zip\n", matchingFilename: "Owlock-v1.0.24.zip"),
            hashA
        )
        // Single bare hash line
        XCTAssertEqual(
            MacUpdateManager.parseSHA256(from: "  \(hashB)\n", matchingFilename: "Owlock-v1.0.24.zip"),
            hashB
        )
    }

    func testParseSHA256BSDAndMultiLineFormats() {
        let dmgHash = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
        let zipHash = "fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210"

        let bsdSingle = "SHA256 (Owlock-v1.0.24.dmg) = \(dmgHash)\n"
        XCTAssertEqual(
            MacUpdateManager.parseSHA256(from: bsdSingle, matchingFilename: "Owlock-v1.0.24.dmg"),
            dmgHash
        )

        let multiLine = """
        \(dmgHash)  dist/Owlock-v1.0.24.dmg
        SHA256 (dist/Owlock-v1.0.24.zip) = \(zipHash)
        """
        XCTAssertEqual(
            MacUpdateManager.parseSHA256(from: multiLine, matchingFilename: "Owlock-v1.0.24.dmg"),
            dmgHash
        )
        XCTAssertEqual(
            MacUpdateManager.parseSHA256(from: multiLine, matchingFilename: "Owlock-v1.0.24.zip"),
            zipHash
        )
    }

    func testParseSHA256FailClosedCases() {
        let validHash = String(repeating: "c", count: 64)
        let shortHash = String(repeating: "c", count: 63)
        let longHash = String(repeating: "c", count: 65)
        let nonHex = String(repeating: "g", count: 64)

        // Wrong filename -> nil
        XCTAssertNil(
            MacUpdateManager.parseSHA256(from: "\(validHash)  OtherApp.zip\n", matchingFilename: "Owlock-v1.0.24.zip")
        )
        XCTAssertNil(
            MacUpdateManager.parseSHA256(from: "SHA256 (OtherApp.dmg) = \(validHash)\n", matchingFilename: "Owlock-v1.0.24.dmg")
        )
        // Multi-line containing a bare hash + another file -> fail-closed
        let ambiguousMultiLine = """
        \(validHash)
        \(validHash)  OtherApp.zip
        """
        XCTAssertNil(
            MacUpdateManager.parseSHA256(from: ambiguousMultiLine, matchingFilename: "Owlock-v1.0.24.zip")
        )
        // Empty / malformed digests -> nil
        XCTAssertNil(MacUpdateManager.parseSHA256(from: "", matchingFilename: "Owlock-v1.0.24.zip"))
        XCTAssertNil(MacUpdateManager.parseSHA256(from: "\(shortHash)  Owlock-v1.0.24.zip", matchingFilename: "Owlock-v1.0.24.zip"))
        XCTAssertNil(MacUpdateManager.parseSHA256(from: "\(longHash)  Owlock-v1.0.24.zip", matchingFilename: "Owlock-v1.0.24.zip"))
        XCTAssertNil(MacUpdateManager.parseSHA256(from: "\(nonHex)  Owlock-v1.0.24.zip", matchingFilename: "Owlock-v1.0.24.zip"))
    }
}
