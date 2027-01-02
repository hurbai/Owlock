import XCTest
@testable import Owlock

final class LocalizationLogAndSubprocessTests: XCTestCase {

    // MARK: - AppLanguage.render(key:args:)

    func testAppLanguagePositionalSequentialAndNestedArgs() {
        // Real localized key with positional %1$@..%4$@
        let enCal = AppLanguage.en.render(key: "log.calibration.done", args: ["-58", "-78", "-66", "-76"])
        XCTAssertEqual(enCal, "Calibration done (near=-58, far=-78) -> Unlock -66 / Lock -76 dBm")

        // Out-of-order positional placeholders
        let reordered = AppLanguage.en.render(key: "Second=%2$@ First=%1$@", args: ["A", "B"])
        XCTAssertEqual(reordered, "Second=B First=A")

        // Sequential %@ placeholders
        let sequential = AppLanguage.en.render(key: "Key %@ at %@ dBm", args: ["iPhone", "-62"])
        XCTAssertEqual(sequential, "Key iPhone at -62 dBm")

        // Nested @key expansion across locales
        let enNested = AppLanguage.en.render(key: "Mode: %1$@", args: ["@common.dark"])
        XCTAssertEqual(enNested, "Mode: Dark")

        let zhHansNested = AppLanguage.zhHans.render(key: "模式：%1$@", args: ["@common.dark"])
        XCTAssertEqual(zhHansNested, "模式：深色")

        let zhHantNested = AppLanguage.zhHant.render(key: "模式：%1$@", args: ["@common.dark"])
        XCTAssertEqual(zhHantNested, "模式：深色")

        // Bare "@" and unknown @-prefixed device names are preserved literally
        XCTAssertEqual(AppLanguage.en.render(key: "Symbol %1$@", args: ["@"]), "Symbol @")
        XCTAssertEqual(
            AppLanguage.en.render(key: "Key: %1$@", args: ["@Alice's iPhone"]),
            "Key: @Alice's iPhone"
        )

        // Real multi-key status template across locales
        let enMulti = AppLanguage.en.render(key: "status.monitoring_multi_keys", args: ["iPhone", "2"])
        XCTAssertTrue(enMulti.contains("iPhone") && enMulti.contains("2"))
        let zhMulti = AppLanguage.zhHans.render(key: "status.monitoring_multi_keys", args: ["iPhone", "2"])
        XCTAssertTrue(zhMulti.contains("iPhone") && zhMulti.contains("2"))
        XCTAssertNotEqual(enMulti, zhMulti)
    }

    // MARK: - EventLogStore

    func testEventLogStoreJSONLWriteReadTimestampAndNoLogDoubleRead() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("OwlockLogTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: tempDir.appendingPathComponent("mac_events.log").path)
            try? FileManager.default.removeItem(at: tempDir)
        }

        let store = EventLogStore(directory: tempDir, queueLabel: "com.owlock.test.log.\(UUID().uuidString)")
        let fixedDate = Date(timeIntervalSince1970: 1_767_225_600) // 2026-01-01 00:00:00 UTC

        store.log(key: "log.device.bound", category: .info, args: ["Test Phone"], isKeyEvent: true, language: .en, timestamp: fixedDate)
        store.log(key: "log.device.renamed", category: .info, args: ["Renamed Phone"], isKeyEvent: false, language: .en, timestamp: fixedDate)
        store.flush()

        // Verify strict en_US_POSIX timestamp format (YYYY-MM-DD HH:mm:ss, 24-hour, no AM/PM)
        let jsonlRaw = try String(contentsOf: store.structuredLogFileURL, encoding: .utf8)
        let firstLine = try XCTUnwrap(jsonlRaw.split(separator: "\n").first)
        let record = try JSONDecoder().decode(EventLogStore.StoredLogRecord.self, from: Data(firstLine.utf8))
        let posixRegex = try NSRegularExpression(pattern: #"^\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}$"#)
        let tsRange = NSRange(record.ts.startIndex..<record.ts.endIndex, in: record.ts)
        XCTAssertNotNil(posixRegex.firstMatch(in: record.ts, range: tsRange), "Timestamp '\(record.ts)' must match en_US_POSIX 24h format")

        // Replace mac_events.log with unreadable sentinel (chmod 000) to prove JSONL reads never touch .log
        try "[2026-01-01 00:00:00] SENTINEL_LEGACY_LINE\n".write(to: store.logFileURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: store.logFileURL.path)

        let enEntries = store.loadRecentLogs(language: .en, keyOnly: false)
        XCTAssertEqual(enEntries.count, 2)
        XCTAssertEqual(enEntries[0].message, "Renamed Bluetooth key to: Renamed Phone")
        XCTAssertEqual(enEntries[1].message, "Bound Bluetooth key: Test Phone")
        XCTAssertFalse(enEntries.contains { $0.message.contains("SENTINEL_LEGACY_LINE") })

        // Dynamic translation to zh-Hans + keyOnly filter
        let zhKeyOnly = store.loadRecentLogs(language: .zhHans, keyOnly: true)
        XCTAssertEqual(zhKeyOnly.count, 1)
        XCTAssertTrue(zhKeyOnly[0].message.contains("Test Phone"))
        XCTAssertNotEqual(zhKeyOnly[0].message, enEntries[1].message)

        // Restore permission before clearLogFile
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: store.logFileURL.path)
        store.clearLogFile()
        XCTAssertTrue(store.loadRecentLogs(language: .en, keyOnly: false).isEmpty)
    }

    func testEventLogStoreLegacyPlainTextFallback() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("OwlockLegacyLogTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = EventLogStore(directory: tempDir, queueLabel: "com.owlock.test.legacy.\(UUID().uuidString)")
        let legacyText = """
        [2026-01-01 09:15:30] 蓝牙连接成功
        [2026-01-01 09:16:00] 已自动解锁桌面
        [2026-01-01 09:20:00] 离开自动锁屏
        """
        try legacyText.write(to: store.logFileURL, atomically: true, encoding: .utf8)

        let allEntries = store.loadRecentLogs(language: .zhHans, keyOnly: false)
        XCTAssertEqual(allEntries.count, 3)
        XCTAssertEqual(allEntries[0].kind, .lock)
        XCTAssertEqual(allEntries[0].time, "09:20:00")
        XCTAssertEqual(allEntries[1].kind, .unlock)

        let keyEntries = store.loadRecentLogs(language: .zhHans, keyOnly: true)
        XCTAssertEqual(keyEntries.count, 2)
        XCTAssertFalse(keyEntries.contains { $0.message.contains("蓝牙连接成功") })
    }

    // MARK: - SubprocessRunner

    func testSubprocessRunnerDualPipeNonDeadlockOnLargeStdoutAndStderr() throws {
        // Emit >200 KB to BOTH stdout and stderr concurrently (far exceeding macOS 64 KB pipe buffer)
        let script = """
        /usr/bin/perl -e 'print STDOUT "O" x 220000; print STDERR "E" x 220000;'
        """
        let result = try SubprocessRunner.run("/bin/sh", arguments: ["-c", script])
        XCTAssertEqual(result.status, 0)
        XCTAssertEqual(result.stdout.count, 220_000)
        XCTAssertEqual(result.stderr.count, 220_000)
    }

    func testSubprocessRunnerExitCodeAndRunQuiet() throws {
        let failResult = try SubprocessRunner.run("/bin/sh", arguments: ["-c", "echo err_msg >&2; exit 7"])
        XCTAssertEqual(failResult.status, 7)
        XCTAssertEqual(failResult.stderr, "err_msg")

        let quietStatus = try SubprocessRunner.runQuiet("/bin/sh", arguments: ["-c", "echo ignored; exit 0"])
        XCTAssertEqual(quietStatus, 0)
    }

    func testSubprocessRunnerTimeoutTerminatesHungChild() throws {
        let startedAt = Date()
        let result = try SubprocessRunner.run("/bin/sleep", arguments: ["5"], timeout: 0.3)
        let elapsed = Date().timeIntervalSince(startedAt)
        XCTAssertEqual(result.status, SubprocessRunner.timedOutExitStatus)
        XCTAssertLessThan(elapsed, 2.0)

        let quietStarted = Date()
        let quietStatus = try SubprocessRunner.runQuiet("/bin/sleep", arguments: ["5"], timeout: 0.3)
        XCTAssertEqual(quietStatus, SubprocessRunner.timedOutExitStatus)
        XCTAssertLessThan(Date().timeIntervalSince(quietStarted), 2.0)
    }

    // MARK: - DebugTrace

    func testDebugTraceDisabledSkipsAutoclosureAndFileCreation() throws {
        XCTAssertFalse(OwlockDefaults.debugTraceEnabled)

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("OwlockDebugTraceOff-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let trace = DebugTrace(
            directory: tempDir,
            enabledByDefault: false,
            queueLabel: "com.owlock.test.trace.off.\(UUID().uuidString)"
        )
        var evaluated = false
        trace.log("BLE", {
            evaluated = true
            return "should not run"
        }())
        trace.logThrottled(key: "k1", minInterval: 1.0, category: "SIG", {
            evaluated = true
            return "should not run"
        }())
        trace.flush()

        XCTAssertFalse(evaluated)
        XCTAssertFalse(FileManager.default.fileExists(atPath: trace.logFileURL.path))
    }

    func testDebugTraceWritesMillisecondsThrottlesRotatesAndClears() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("OwlockDebugTraceOn-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let trace = DebugTrace(
            directory: tempDir,
            enabledByDefault: false,
            maxBytes: 260,
            keepTailLines: 2,
            queueLabel: "com.owlock.test.trace.on.\(UUID().uuidString)"
        )
        trace.setEnabled(true, sessionSummary: "v=1.0.31 test")

        let t0 = Date(timeIntervalSince1970: 1_767_225_600.123)
        trace.logThrottled(key: "sig", minInterval: 3.0, category: "SIG", "first", timestamp: t0)
        trace.logThrottled(key: "sig", minInterval: 3.0, category: "SIG", "dropped", timestamp: t0.addingTimeInterval(1.5))
        trace.logThrottled(key: "sig", minInterval: 3.0, category: "SIG", "second", timestamp: t0.addingTimeInterval(3.1))
        trace.flush()

        let content = try String(contentsOf: trace.logFileURL, encoding: .utf8)
        XCTAssertTrue(content.contains("=== DEBUG TRACE ENABLED v=1.0.31 test ==="))
        XCTAssertTrue(content.contains("[SIG] first"))
        XCTAssertFalse(content.contains("[SIG] dropped"))
        XCTAssertTrue(content.contains("[SIG] second"))

        let regex = try NSRegularExpression(pattern: #"\[\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}\.\d{3}\] \[SIG\] first"#)
        let range = NSRange(content.startIndex..<content.endIndex, in: content)
        XCTAssertNotNil(regex.firstMatch(in: content, range: range))

        // Trigger rotation above maxBytes=260 and verify tail lines survive
        for idx in 0..<8 {
            trace.log("BLE", "line-\(idx)-\(String(repeating: "x", count: 40))", timestamp: t0.addingTimeInterval(Double(idx + 5)))
        }
        trace.flush()
        let rotated = try String(contentsOf: trace.logFileURL, encoding: .utf8)
        XCTAssertTrue(rotated.contains("line-7-"))
        XCTAssertFalse(rotated.contains("=== DEBUG TRACE ENABLED"))

        trace.clearLogFile()
        let cleared = try String(contentsOf: trace.logFileURL, encoding: .utf8)
        XCTAssertTrue(cleared.isEmpty)
    }

    // MARK: - DebugTapTrigger (Hidden 5-Tap Version Pill Toggle)

    func testDebugTapTriggerFiveTapsWithinWindowAndResetsAfterToggle() {
        var trigger = DebugTapTrigger()
        let t0 = Date(timeIntervalSince1970: 1_767_225_600)

        XCTAssertFalse(trigger.recordTap(at: t0))
        XCTAssertEqual(trigger.tapCount, 1)

        XCTAssertFalse(trigger.recordTap(at: t0.addingTimeInterval(0.4)))
        XCTAssertEqual(trigger.tapCount, 2)

        XCTAssertFalse(trigger.recordTap(at: t0.addingTimeInterval(1.2)))
        XCTAssertEqual(trigger.tapCount, 3)

        // Exact 2.5s boundary between taps still counts
        XCTAssertFalse(trigger.recordTap(at: t0.addingTimeInterval(3.7)))
        XCTAssertEqual(trigger.tapCount, 4)

        // 5th tap within 2.5s triggers toggle and resets state
        XCTAssertTrue(trigger.recordTap(at: t0.addingTimeInterval(6.2)))
        XCTAssertEqual(trigger.tapCount, 0)
        XCTAssertNil(trigger.lastTapDate)

        // Immediately tapping again starts a fresh 5-tap cycle
        XCTAssertFalse(trigger.recordTap(at: t0.addingTimeInterval(6.4)))
        XCTAssertEqual(trigger.tapCount, 1)
    }

    func testDebugTapTriggerInterTapTimeoutResetsToOneAndLocalizationKeysResolve() {
        var trigger = DebugTapTrigger()
        let t0 = Date(timeIntervalSince1970: 1_767_225_600)

        XCTAssertFalse(trigger.recordTap(at: t0))
        XCTAssertFalse(trigger.recordTap(at: t0.addingTimeInterval(0.5)))
        XCTAssertFalse(trigger.recordTap(at: t0.addingTimeInterval(1.0)))
        XCTAssertEqual(trigger.tapCount, 3)

        // > 2.5s gap resets count to 1
        let tReset = t0.addingTimeInterval(3.51)
        XCTAssertFalse(trigger.recordTap(at: tReset))
        XCTAssertEqual(trigger.tapCount, 1)

        // Backwards timestamp also safely resets count to 1
        XCTAssertFalse(trigger.recordTap(at: tReset.addingTimeInterval(-1.0)))
        XCTAssertEqual(trigger.tapCount, 1)

        // 4 more taps within window complete the 5-tap toggle
        for step in 1...3 {
            XCTAssertFalse(trigger.recordTap(at: tReset.addingTimeInterval(-1.0 + Double(step) * 0.3)))
            XCTAssertEqual(trigger.tapCount, step + 1)
        }
        XCTAssertTrue(trigger.recordTap(at: tReset.addingTimeInterval(-1.0 + 1.2)))
        XCTAssertEqual(trigger.tapCount, 0)

        // Verify 5-tap toast localization keys exist across all 3 locales
        for locale in [AppLanguage.en, .zhHans, .zhHant] {
            let enabledText = locale.s("settings.debug_trace_enabled")
            let disabledText = locale.s("settings.debug_trace_disabled")
            XCTAssertNotEqual(enabledText, "settings.debug_trace_enabled")
            XCTAssertNotEqual(disabledText, "settings.debug_trace_disabled")
            XCTAssertTrue(enabledText.contains("mac_debug.log"))
        }
    }
}
