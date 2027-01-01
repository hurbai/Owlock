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

        // Bare "@" is preserved literally (not treated as an empty key)
        XCTAssertEqual(AppLanguage.en.render(key: "Symbol %1$@", args: ["@"]), "Symbol @")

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
}
