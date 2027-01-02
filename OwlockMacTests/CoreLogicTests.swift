import XCTest
@testable import Owlock

final class OwlockDistanceAndSmootherTests: XCTestCase {

    // MARK: - OwlockDistance

    func testEstimatedMetersAtReferencePointAndBounds() {
        XCTAssertEqual(OwlockDistance.estimatedMeters(for: -63.2), 1.0, accuracy: 0.01)
        // Very strong signal clamps at 0.2m
        XCTAssertEqual(OwlockDistance.estimatedMeters(for: -20.0), 0.2, accuracy: 0.0001)
        // Very weak signal clamps at 15.0m
        XCTAssertEqual(OwlockDistance.estimatedMeters(for: -120.0), 15.0, accuracy: 0.0001)
    }

    func testEstimatedMetersDecreasesMonotonicallyWithStrongerSignal() {
        let samples: [Double] = [-90, -80, -74, -64, -55, -48]
        let distances = samples.map { OwlockDistance.estimatedMeters(for: $0) }
        for i in 1..<distances.count {
            XCTAssertLessThan(distances[i], distances[i - 1])
        }
    }

    // MARK: - RSSISmoother

    func testSmootherSuppressesSinglePacketMultipathDip() {
        var smoother = RSSISmoother()
        XCTAssertEqual(smoother.filter(-65), -65)
        XCTAssertEqual(smoother.filter(-65), -65)
        // Single-packet drop to -92 is rejected by 3-point median -> median remains -65
        XCTAssertEqual(smoother.filter(-92), -65)
    }

    func testSmootherSlowDecayOnDeparture() {
        var smoother = RSSISmoother()
        XCTAssertEqual(smoother.filter(-64), -64)
        XCTAssertEqual(smoother.filter(-70), -64) // 2-element window [-70, -64], sorted[1] = -64
        // Sustained departure: window [-70, -72, -72], median = -72 (diff 8 < 10 -> alpha 0.30)
        // -64 * 0.70 + -72 * 0.30 = -66.4 -> -66
        let step1 = smoother.filter(-72)
        XCTAssertEqual(step1, -66)
        // Next sample -72: median = -72 -> -66.4 * 0.70 + -72 * 0.30 = -68.08 -> -68
        let step2 = smoother.filter(-72)
        XCTAssertEqual(step2, -68)
        XCTAssertGreaterThan(step2, -72, "Slow decay should approach -72 gradually rather than jumping immediately")
    }

    func testSmootherFastAttackOnApproach() {
        var smoother = RSSISmoother()
        XCTAssertEqual(smoother.filter(-82), -82)
        XCTAssertEqual(smoother.filter(-82), -82)
        // Strong approach jump (+22 dB >= 6 dB): fast-attack blends 20% prev + 80% raw = -64.4 -> -64
        let fast = smoother.filter(-60)
        XCTAssertEqual(fast, -64)
    }

    func testSmootherResetClearsWindowAndHistory() {
        var smoother = RSSISmoother()
        XCTAssertEqual(smoother.sampleCount, 0)
        _ = smoother.filter(-80)
        XCTAssertEqual(smoother.sampleCount, 1)
        _ = smoother.filter(-80)
        XCTAssertEqual(smoother.sampleCount, 2)
        _ = smoother.filter(-80)
        XCTAssertEqual(smoother.sampleCount, 3)
        _ = smoother.filter(-78)
        XCTAssertEqual(smoother.sampleCount, 4)

        smoother.reset()
        XCTAssertEqual(smoother.sampleCount, 0)
        // Immediately after reset, first sample is returned verbatim without smoothing against -80
        XCTAssertEqual(smoother.filter(-58), -58)
        XCTAssertEqual(smoother.sampleCount, 1)
    }
}

final class ProximityPolicyTests: XCTestCase {

    func testFactoryDefaultsMatchOwlockDefaults() {
        let policy = ProximityPolicy()
        XCTAssertEqual(policy.unlockRssiThreshold, OwlockDefaults.unlockRssiThreshold)
        XCTAssertEqual(policy.lockRssiThreshold, OwlockDefaults.lockRssiThreshold)
        XCTAssertEqual(policy.autoLockOnLeave, OwlockDefaults.autoLockOnLeave)
        XCTAssertEqual(policy.autoLockDelaySeconds, OwlockDefaults.autoLockDelaySeconds)
    }

    func testDeepAndReleaseThresholds() {
        let normal = ProximityPolicy(unlockRssiThreshold: -64, lockRssiThreshold: -74)
        XCTAssertEqual(normal.deepDepartureThreshold, -80)
        XCTAssertEqual(normal.farWeakReleaseThreshold, -82)

        // Inverted thresholds: deepDeparture uses min(unlock, lock) - 6
        let inverted = ProximityPolicy(unlockRssiThreshold: -76, lockRssiThreshold: -66)
        XCTAssertEqual(inverted.deepDepartureThreshold, -82)
        XCTAssertEqual(inverted.farWeakReleaseThreshold, -82)

        // Very far lock threshold pushes release below -82
        let farLock = ProximityPolicy(unlockRssiThreshold: -70, lockRssiThreshold: -80)
        XCTAssertEqual(farLock.farWeakReleaseThreshold, -86)
    }

    func testShouldInstantHitApproachBlocksFirstPacketEdgeGlitch() {
        // Post-reset 1st packet right on edge (-64 == target -64) must NOT instant-hit
        XCTAssertFalse(ProximityPolicy.shouldInstantHitApproach(
            rawRSSI: -64,
            filteredRSSI: -64,
            effectiveRSSI: -64,
            targetRSSI: -64,
            sampleCount: 1
        ))
        // Post-reset 1st packet slightly above edge (+3 dB < +4 dB) still waits for 2nd packet
        XCTAssertFalse(ProximityPolicy.shouldInstantHitApproach(
            rawRSSI: -61,
            filteredRSSI: -61,
            effectiveRSSI: -61,
            targetRSSI: -64,
            sampleCount: 1
        ))
        // Post-reset 1st packet strong near-field (>= target + 4 dB) instant-hits immediately
        XCTAssertTrue(ProximityPolicy.shouldInstantHitApproach(
            rawRSSI: -60,
            filteredRSSI: -60,
            effectiveRSSI: -60,
            targetRSSI: -64,
            sampleCount: 1
        ))
        XCTAssertTrue(ProximityPolicy.shouldInstantHitApproach(
            rawRSSI: -42,
            filteredRSSI: -42,
            effectiveRSSI: -42,
            targetRSSI: -58,
            sampleCount: 1
        ))
        // 2nd packet with both raw and filtered >= target instant-hits cleanly
        XCTAssertTrue(ProximityPolicy.shouldInstantHitApproach(
            rawRSSI: -64,
            filteredRSSI: -64,
            effectiveRSSI: -64,
            targetRSSI: -64,
            sampleCount: 2
        ))
        // 2nd packet where filtered lags below target (and effective < target + 4) does NOT instant-hit
        XCTAssertFalse(ProximityPolicy.shouldInstantHitApproach(
            rawRSSI: -63,
            filteredRSSI: -66,
            effectiveRSSI: -63,
            targetRSSI: -64,
            sampleCount: 2
        ))
        // 2nd packet where raw dips below target does NOT instant-hit
        XCTAssertFalse(ProximityPolicy.shouldInstantHitApproach(
            rawRSSI: -65,
            filteredRSSI: -64,
            effectiveRSSI: -64,
            targetRSSI: -64,
            sampleCount: 2
        ))
    }

    func testShouldResetUnattendedSuppressionRequiresContinuousFiveMinutes() {
        XCTAssertEqual(ProximityPolicy.unattendedSuppressionResetSilenceSeconds, 300.0)

        // 30s BLE dropout must NOT wipe unattended suppression
        XCTAssertFalse(ProximityPolicy.shouldResetUnattendedSuppression(
            continuousSilenceSeconds: 30,
            suppressedElapsedSeconds: 30
        ))
        // Just short of 5 minutes on either side must NOT reset
        XCTAssertFalse(ProximityPolicy.shouldResetUnattendedSuppression(
            continuousSilenceSeconds: 299.9,
            suppressedElapsedSeconds: 300.0
        ))
        XCTAssertFalse(ProximityPolicy.shouldResetUnattendedSuppression(
            continuousSilenceSeconds: 300.0,
            suppressedElapsedSeconds: 299.9
        ))
        // Long pre-lock silence but fresh suppression must NOT reset prematurely
        XCTAssertFalse(ProximityPolicy.shouldResetUnattendedSuppression(
            continuousSilenceSeconds: 600.0,
            suppressedElapsedSeconds: 10.0
        ))
        // Both continuous silence and suppression duration >= 300s resets cleanly
        XCTAssertTrue(ProximityPolicy.shouldResetUnattendedSuppression(
            continuousSilenceSeconds: 300.0,
            suppressedElapsedSeconds: 300.0
        ))
        XCTAssertTrue(ProximityPolicy.shouldResetUnattendedSuppression(
            continuousSilenceSeconds: 420.0,
            suppressedElapsedSeconds: 360.0
        ))
    }

    func testEffectiveApproachUnlockThresholdWithNarrowAndInvertedGaps() {
        // Normal 10 dB gap: unaffected even before deep departure
        let normal = ProximityPolicy(unlockRssiThreshold: -64, lockRssiThreshold: -74, autoLockOnLeave: true)
        XCTAssertEqual(normal.effectiveApproachUnlockThreshold(hasConfirmedDeepDeparture: false, suppressedBorderline: false), -64)
        XCTAssertEqual(normal.effectiveApproachUnlockThreshold(hasConfirmedDeepDeparture: true, suppressedBorderline: false), -64)

        // Narrow 2 dB gap: raised to lock + 6 before deep departure, restored after deep departure
        let narrow = ProximityPolicy(unlockRssiThreshold: -64, lockRssiThreshold: -66, autoLockOnLeave: true)
        XCTAssertEqual(narrow.effectiveApproachUnlockThreshold(hasConfirmedDeepDeparture: false, suppressedBorderline: false), -60)
        XCTAssertEqual(narrow.effectiveApproachUnlockThreshold(hasConfirmedDeepDeparture: true, suppressedBorderline: false), -64)

        // Inverted thresholds (unlock < lock): raised to lock + 6 before deep departure
        let inverted = ProximityPolicy(unlockRssiThreshold: -74, lockRssiThreshold: -68, autoLockOnLeave: true)
        XCTAssertEqual(inverted.effectiveApproachUnlockThreshold(hasConfirmedDeepDeparture: false, suppressedBorderline: false), -62)
        XCTAssertEqual(inverted.effectiveApproachUnlockThreshold(hasConfirmedDeepDeparture: true, suppressedBorderline: false), -74)

        // When autoLockOnLeave is disabled, narrow gap does not raise threshold
        let noAutoLock = ProximityPolicy(unlockRssiThreshold: -64, lockRssiThreshold: -66, autoLockOnLeave: false)
        XCTAssertEqual(noAutoLock.effectiveApproachUnlockThreshold(hasConfirmedDeepDeparture: false, suppressedBorderline: false), -64)
    }

    func testUnattendedAntiLoopSuppressionAndMaxClamping() {
        // Standard gap: max(unlock + 6, lock + 8) = max(-58, -66) = -58
        let normal = ProximityPolicy(unlockRssiThreshold: -64, lockRssiThreshold: -74, autoLockOnLeave: true)
        XCTAssertEqual(normal.effectiveApproachUnlockThreshold(hasConfirmedDeepDeparture: true, suppressedBorderline: true), -58)

        // Narrow/inverted gap: lock + 8 dominates -> max(-60, -56) = -56
        let inverted = ProximityPolicy(unlockRssiThreshold: -66, lockRssiThreshold: -64, autoLockOnLeave: true)
        XCTAssertEqual(inverted.effectiveApproachUnlockThreshold(hasConfirmedDeepDeparture: true, suppressedBorderline: true), -56)

        // Auto-lock disabled: unlock + 6 only
        let noAutoLock = ProximityPolicy(unlockRssiThreshold: -66, lockRssiThreshold: -60, autoLockOnLeave: false)
        XCTAssertEqual(noAutoLock.effectiveApproachUnlockThreshold(hasConfirmedDeepDeparture: true, suppressedBorderline: true), -60)

        // Clamping at OwlockDefaults.maxRssiThreshold (-48) for both suppression & narrow gap
        let high = ProximityPolicy(unlockRssiThreshold: -50, lockRssiThreshold: -52, autoLockOnLeave: true)
        XCTAssertEqual(high.effectiveApproachUnlockThreshold(hasConfirmedDeepDeparture: false, suppressedBorderline: false), -48)
        XCTAssertEqual(high.effectiveApproachUnlockThreshold(hasConfirmedDeepDeparture: true, suppressedBorderline: true), -48)
    }

    func testEffectiveAwayThresholdAndRequiredIdleSeconds() {
        let withAutoLock = ProximityPolicy(unlockRssiThreshold: -64, lockRssiThreshold: -74, autoLockOnLeave: true, autoLockDelaySeconds: 3)
        XCTAssertEqual(withAutoLock.effectiveApproachAwayThreshold, -74)
        XCTAssertEqual(withAutoLock.requiredIdleSecondsForAutoLock, 3)

        let withoutAutoLock = ProximityPolicy(unlockRssiThreshold: -64, lockRssiThreshold: -74, autoLockOnLeave: false, autoLockDelaySeconds: 10)
        XCTAssertEqual(withoutAutoLock.effectiveApproachAwayThreshold, -70)
        XCTAssertEqual(withoutAutoLock.requiredIdleSecondsForAutoLock, 5)
    }

    func testApplyRecommendedThresholdGap() {
        // Normal case: pushes lock down by 8 dB
        let normal = ProximityPolicy.applyRecommendedThresholdGap(unlockRssi: -64)
        XCTAssertEqual(normal.unlock, -64)
        XCTAssertEqual(normal.lock, -72)

        // Floor hit: unlock near -87 bumps unlock up to -79 while lock stays at -87
        let bottom = ProximityPolicy.applyRecommendedThresholdGap(unlockRssi: -83)
        XCTAssertEqual(bottom.unlock, -79)
        XCTAssertEqual(bottom.lock, -87)

        // Ceiling clamp: unlock above -48 clamps to -48
        let top = ProximityPolicy.applyRecommendedThresholdGap(unlockRssi: -40)
        XCTAssertEqual(top.unlock, -48)
        XCTAssertEqual(top.lock, -56)

        // Mutating API updates both thresholds in place
        var mutablePolicy = ProximityPolicy(unlockRssiThreshold: -84, lockRssiThreshold: -85)
        mutablePolicy.applyRecommendedThresholdGap()
        XCTAssertEqual(mutablePolicy.unlockRssiThreshold, -79)
        XCTAssertEqual(mutablePolicy.lockRssiThreshold, -87)
    }

    func testCalibratedThresholdsAndMedianSample() {
        // Normal separation: mid = -68 -> unlock = -66, lock = min(-76, -74) = -76
        let normal = ProximityPolicy.calibratedThresholds(nearRssi: -58, farRssi: -78)
        XCTAssertEqual(normal.unlock, -66)
        XCTAssertEqual(normal.lock, -76)

        // Close samples still enforce >= 8 dB recommended gap
        let close = ProximityPolicy.calibratedThresholds(nearRssi: -60, farRssi: -64)
        XCTAssertEqual(close.unlock, -60)
        XCTAssertEqual(close.lock, -68)
        XCTAssertGreaterThanOrEqual(close.unlock - close.lock, OwlockDefaults.recommendedThresholdGap)

        // Extreme values clamp inside [-87, -48]
        let extremeHigh = ProximityPolicy.calibratedThresholds(nearRssi: -30, farRssi: -40)
        XCTAssertEqual(extremeHigh.unlock, -48)
        XCTAssertEqual(extremeHigh.lock, -56)

        let extremeLow = ProximityPolicy.calibratedThresholds(nearRssi: -95, farRssi: -100)
        XCTAssertEqual(extremeLow.unlock, -79)
        XCTAssertEqual(extremeLow.lock, -87)
        XCTAssertGreaterThanOrEqual(extremeLow.unlock - extremeLow.lock, OwlockDefaults.recommendedThresholdGap)

        // medianSample
        XCTAssertNil(ProximityPolicy.medianSample([]))
        XCTAssertEqual(ProximityPolicy.medianSample([-70]), -70)
        XCTAssertEqual(ProximityPolicy.medianSample([-80, -60, -70]), -70)
        XCTAssertEqual(ProximityPolicy.medianSample([-80, -60, -72, -68]), -68)
    }
}

final class MacQuietHoursTests: XCTestCase {

    private func makeDate(hour: Int, minute: Int = 0) -> (Date, Calendar) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        var comps = DateComponents()
        comps.year = 2026
        comps.month = 6
        comps.day = 15
        comps.hour = hour
        comps.minute = minute
        return (calendar.date(from: comps)!, calendar)
    }

    func testCrossMidnightWindow23To8() {
        let inside = [23, 0, 1, 5, 7]
        let outside = [8, 9, 12, 18, 22]

        for h in inside {
            let (date, cal) = makeDate(hour: h)
            XCTAssertTrue(
                MacQuietHours.isInQuietWindow(startHour: 23, endHour: 8, now: date, calendar: cal),
                "Expected hour \(h) to be inside 23->8"
            )
        }
        for h in outside {
            let (date, cal) = makeDate(hour: h)
            XCTAssertFalse(
                MacQuietHours.isInQuietWindow(startHour: 23, endHour: 8, now: date, calendar: cal),
                "Expected hour \(h) to be outside 23->8"
            )
        }
    }

    func testSameDayWindow1To8() {
        let inside = [1, 2, 5, 7]
        let outside = [0, 8, 12, 23]

        for h in inside {
            let (date, cal) = makeDate(hour: h)
            XCTAssertTrue(
                MacQuietHours.isInQuietWindow(startHour: 1, endHour: 8, now: date, calendar: cal),
                "Expected hour \(h) to be inside 1->8"
            )
        }
        for h in outside {
            let (date, cal) = makeDate(hour: h)
            XCTAssertFalse(
                MacQuietHours.isInQuietWindow(startHour: 1, endHour: 8, now: date, calendar: cal),
                "Expected hour \(h) to be outside 1->8"
            )
        }
    }

    func testEqualStartAndEndAlwaysFalse() {
        for hour in [0, 7, 15, 23] {
            let (date, cal) = makeDate(hour: hour)
            XCTAssertFalse(MacQuietHours.isInQuietWindow(startHour: hour, endHour: hour, now: date, calendar: cal))
        }
        // Modulo-24 equal (2 and 26 both normalize to 2)
        let (date, cal) = makeDate(hour: 2)
        XCTAssertFalse(MacQuietHours.isInQuietWindow(startHour: 2, endHour: 26, now: date, calendar: cal))
    }

    func testNegativeAndOverflowHourNormalization() {
        // -1 normalizes to 23, 32 normalizes to 8 -> equivalent to 23->8
        let (date23, cal) = makeDate(hour: 23)
        let (date3, _) = makeDate(hour: 3)
        let (date8, _) = makeDate(hour: 8)
        XCTAssertTrue(MacQuietHours.isInQuietWindow(startHour: -1, endHour: 32, now: date23, calendar: cal))
        XCTAssertTrue(MacQuietHours.isInQuietWindow(startHour: -1, endHour: 32, now: date3, calendar: cal))
        XCTAssertFalse(MacQuietHours.isInQuietWindow(startHour: -1, endHour: 32, now: date8, calendar: cal))

        XCTAssertEqual(MacQuietHours.formatHour(-1), "23:00")
        XCTAssertEqual(MacQuietHours.formatHour(0), "00:00")
        XCTAssertEqual(MacQuietHours.formatHour(8), "08:00")
        XCTAssertEqual(MacQuietHours.formatHour(25), "01:00")
    }
}

final class BLEConnectCycleTimingTests: XCTestCase {

    func testConnectCycleEliminatesLongBlindSpots() {
        let first = SingleModeBLEScanner.connectCycleTiming(forTimeoutCount: 0)
        XCTAssertEqual(first.pendingWindow, 5.0, accuracy: 0.001)
        XCTAssertLessThanOrEqual(first.rehangDelay, 0.5)

        let second = SingleModeBLEScanner.connectCycleTiming(forTimeoutCount: 1)
        XCTAssertEqual(second.pendingWindow, 8.0, accuracy: 0.001)
        XCTAssertLessThanOrEqual(second.rehangDelay, 0.5)

        // Sustained departure uses balanced 12s hardware pending connect + 0.20s re-hang -> >98% duty cycle without bluetoothd 25s stall
        for count in [2, 3, 10, 100] {
            let steady = SingleModeBLEScanner.connectCycleTiming(forTimeoutCount: count)
            XCTAssertEqual(steady.pendingWindow, 12.0, accuracy: 0.001)
            XCTAssertLessThanOrEqual(steady.rehangDelay, 0.25)
            let dutyCycle = steady.pendingWindow / (steady.pendingWindow + steady.rehangDelay)
            XCTAssertGreaterThan(dutyCycle, 0.98)
        }
    }

    func testRecoverDoesNotSabotageHealthyPendingConnect() {
        // Normal watchdog must NOT cancel a healthy 5.4s pending connect inside an 8s or 12s window
        XCTAssertFalse(SingleModeBLEScanner.shouldCancelConnectingOnRecover(
            connectingAge: 5.4,
            pendingWindow: 8.0,
            interruptConnecting: false
        ))
        XCTAssertFalse(SingleModeBLEScanner.shouldCancelConnectingOnRecover(
            connectingAge: 11.5,
            pendingWindow: 12.0,
            interruptConnecting: false
        ))
        // Truly stuck (> pendingWindow + 2s) IS cancelled
        XCTAssertTrue(SingleModeBLEScanner.shouldCancelConnectingOnRecover(
            connectingAge: 14.1,
            pendingWindow: 12.0,
            interruptConnecting: false
        ))
        // Peer explicit yield interrupts stale >= 4s pending connect, but NEVER kills a fresh 0.0s connect
        XCTAssertFalse(SingleModeBLEScanner.shouldCancelConnectingOnRecover(
            connectingAge: 0.0,
            pendingWindow: 5.0,
            interruptConnecting: true
        ))
        XCTAssertFalse(SingleModeBLEScanner.shouldCancelConnectingOnRecover(
            connectingAge: 3.9,
            pendingWindow: 5.0,
            interruptConnecting: true
        ))
        XCTAssertTrue(SingleModeBLEScanner.shouldCancelConnectingOnRecover(
            connectingAge: 4.0,
            pendingWindow: 12.0,
            interruptConnecting: true
        ))
    }

    func testFailToConnectRetryDelayStaysResponsive() {
        XCTAssertEqual(SingleModeBLEScanner.failToConnectRetryDelay(forAttempts: 1), 1.0, accuracy: 0.001)
        XCTAssertEqual(SingleModeBLEScanner.failToConnectRetryDelay(forAttempts: 2), 2.0, accuracy: 0.001)
        XCTAssertEqual(SingleModeBLEScanner.failToConnectRetryDelay(forAttempts: 3), 3.0, accuracy: 0.001)
        XCTAssertEqual(SingleModeBLEScanner.failToConnectRetryDelay(forAttempts: 20), 3.0, accuracy: 0.001)
    }
}

final class BundledSudoPAMResourcesTests: XCTestCase {

    func testBundledPAMScriptsAndSourceExistAndResolveInsideAppBundle() throws {
        let fm = FileManager.default
        let resourceURL = try XCTUnwrap(Bundle.main.resourceURL, "Expected Bundle.main.resourceURL in test host")
        let standardizedResources = resourceURL.standardizedFileURL

        let installScript = standardizedResources.appendingPathComponent("scripts/install_sudo_pam.sh")
        let uninstallScript = standardizedResources.appendingPathComponent("scripts/uninstall_sudo_pam.sh")
        let pamSource = standardizedResources.appendingPathComponent("OwlockPAM/pam_owlock.c")

        XCTAssertTrue(fm.fileExists(atPath: installScript.path), "Missing bundled install_sudo_pam.sh at \(installScript.path)")
        XCTAssertTrue(fm.fileExists(atPath: uninstallScript.path), "Missing bundled uninstall_sudo_pam.sh at \(uninstallScript.path)")
        XCTAssertTrue(fm.fileExists(atPath: pamSource.path), "Missing bundled pam_owlock.c at \(pamSource.path)")

        // Confirm install_sudo_pam.sh's relative parent lookup locates the bundled pam_owlock.c.
        let resolvedRelativePam = installScript
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("OwlockPAM/pam_owlock.c")
            .standardizedFileURL
        XCTAssertEqual(resolvedRelativePam.path, pamSource.path)

        // Confirm resolveScriptPath resolves to the app bundle, not the developer source checkout.
        let resolvedInstall = try XCTUnwrap(MacAppController.resolveScriptPath(named: "install_sudo_pam.sh"))
        let resolvedInstallPath = URL(fileURLWithPath: resolvedInstall).standardizedFileURL.path
        XCTAssertEqual(resolvedInstallPath, installScript.path)
        XCTAssertTrue(
            resolvedInstallPath.hasPrefix(Bundle.main.bundleURL.standardizedFileURL.path + "/Contents/Resources/scripts/"),
            "Expected resolved path inside app bundle resources, got: \(resolvedInstallPath)"
        )

        let devRepoScriptPath = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("scripts/install_sudo_pam.sh")
            .standardizedFileURL
            .path
        XCTAssertNotEqual(resolvedInstallPath, devRepoScriptPath)

        // Confirm bundled scripts pass zsh syntax validation.
        for scriptURL in [installScript, uninstallScript] {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/zsh")
            process.arguments = ["-n", scriptURL.path]
            let stderrPipe = Pipe()
            process.standardError = stderrPipe
            try process.run()
            process.waitUntilExit()
            let stderrOutput = String(data: stderrPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            XCTAssertEqual(
                process.terminationStatus,
                0,
                "zsh -n failed for \(scriptURL.lastPathComponent): \(stderrOutput)"
            )
        }
    }
}
