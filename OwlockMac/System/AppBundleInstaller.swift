import Foundation
import AppKit
import OSLog

/// Owlock 应用包解压、安装路径解析、首次启动自签名转正与原子替换重启执行器。
enum AppBundleInstaller {
    static let openPanelAfterBootstrapKey = OwlockDefaults.Key.openPanelAfterBootstrap
    private static let bootstrapSkippedVersionKey = OwlockDefaults.Key.bootstrapSignSkippedVersion

    private static let logger = Logger(subsystem: "com.hurbai.owlock.mac", category: "AppBundleInstaller")

    // MARK: - Package Extraction

    static func extractAppBundle(from packageURL: URL, into extractDir: URL) throws -> URL {
        try FileManager.default.createDirectory(at: extractDir, withIntermediateDirectories: true)
        let lowerName = packageURL.lastPathComponent.lowercased()

        if lowerName.hasSuffix(".zip") {
            let result = try SubprocessRunner.run("/usr/bin/ditto", arguments: ["-xk", packageURL.path, extractDir.path])
            guard result.status == 0 else {
                throw UpdateError.extractZipFailed(result.stderr)
            }
            return try findAppBundle(in: extractDir)
        }

        if lowerName.hasSuffix(".dmg") {
            let mountPoint = extractDir.appendingPathComponent("mnt", isDirectory: true)
            try FileManager.default.createDirectory(at: mountPoint, withIntermediateDirectories: true)
            let attach = try SubprocessRunner.run("/usr/bin/hdiutil", arguments: [
                "attach", "-nobrowse", "-readonly", "-mountpoint", mountPoint.path, packageURL.path
            ])
            guard attach.status == 0 else {
                throw UpdateError.mountDMGFailed(attach.stderr)
            }
            defer {
                _ = try? SubprocessRunner.run("/usr/bin/hdiutil", arguments: ["detach", mountPoint.path, "-force"])
            }
            let mountedApp = try findAppBundle(in: mountPoint)
            let copiedApp = extractDir.appendingPathComponent("Owlock.app", isDirectory: true)
            let copyRes = try SubprocessRunner.run("/usr/bin/ditto", arguments: [mountedApp.path, copiedApp.path])
            guard copyRes.status == 0 else {
                throw UpdateError.copyDMGAppFailed(copyRes.stderr)
            }
            return copiedApp
        }

        throw UpdateError.unsupportedPackageFormat(packageURL.lastPathComponent)
    }

    static func findAppBundle(in directory: URL) throws -> URL {
        let fm = FileManager.default
        let direct = directory.appendingPathComponent("Owlock.app", isDirectory: true)
        if fm.fileExists(atPath: direct.path) {
            return direct
        }
        guard let enumerator = fm.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            throw UpdateError.appBundleNotFound
        }
        for case let url as URL in enumerator {
            if url.pathExtension == "app" {
                enumerator.skipDescendants()
                return url
            }
        }
        throw UpdateError.appBundleNotFound
    }

    // MARK: - Install Target Detection

    static func resolveInstallTargetURL() -> URL {
        let currentPath = Bundle.main.bundleURL.path
        if currentPath.hasPrefix("/Applications/") || currentPath.hasPrefix("\(NSHomeDirectory())/Applications/") {
            return Bundle.main.bundleURL
        }
        return URL(fileURLWithPath: "/Applications/Owlock.app", isDirectory: true)
    }

    static func isInstalledInApplicationsFolder(_ bundleURL: URL = Bundle.main.bundleURL) -> Bool {
        let path = bundleURL.path
        return path.hasPrefix("/Applications/") || path.hasPrefix("\(NSHomeDirectory())/Applications/")
    }

    // MARK: - First-Launch Self-Signing Bootstrap

    /// `.dmg` 首次启动自签名转正：
    /// 在请求蓝牙、辅助功能权限与保存钥匙串密码之前，先将 `/Applications/Owlock.app` 从临时 Ad-hoc 签名切换为本机 20 年信任证书签名并自动重启，
    /// 使首次授予的全部系统权限从首次启动起直接绑定长期证书，后续任意版本升级均 100% 零密码弹窗、零重新授权。
    /// - Returns: `true` 表示已完成原地重签并触发重启（调用方应停止后续初始化）；`false` 表示无需处理或用户选择跳过/失败，继续正常启动。
    @MainActor
    static func bootstrapSelfSignatureOnFirstLaunchIfNeeded() async -> Bool {
        let appURL = Bundle.main.bundleURL
        guard isInstalledInApplicationsFolder(appURL), LocalCodeSigner.isBundleAdHocSigned(appURL) else {
            return false
        }

        let currentVer = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "1.0.0"
        if UserDefaults.standard.string(forKey: bootstrapSkippedVersionKey) == currentVer {
            return false
        }

        let lang = AppLanguage(rawValue: UserDefaults.standard.string(forKey: OwlockDefaults.Key.appLanguage) ?? "") ?? OwlockDefaults.appLanguage

        let hasExistingSigner = await Task.detached(priority: .userInitiated) {
            LocalCodeSigner.findTrustedLocalSignerIdentity() != nil
        }.value

        // 若本机尚未创建过信任证书，先弹一次简洁说明框让用户知晓接下来的系统信任密码用途（若已有证书则全静默 0 弹窗直接转正）
        if !hasExistingSigner {
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.alertStyle = .informational
            alert.icon = NSApp.applicationIconImage
            alert.messageText = lang.s("update.first_launch_setup")
            alert.informativeText = lang.s("update.owlock_will_set_up_a")
            alert.addButton(withTitle: lang.s("update.continue"))
            alert.addButton(withTitle: lang.s("update.skip_for_now"))

            let response = alert.runModal()
            if response != .alertFirstButtonReturn {
                UserDefaults.standard.set(currentVer, forKey: bootstrapSkippedVersionKey)
                return false
            }
        }

        let workDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("OwlockBootstrap-\(UUID().uuidString)", isDirectory: true)
        do {
            try await Task.detached(priority: .userInitiated) {
                try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
                let stagedAppURL = workDir.appendingPathComponent("Owlock.app", isDirectory: true)
                let copyRes = try SubprocessRunner.run("/usr/bin/ditto", arguments: [appURL.path, stagedAppURL.path])
                guard copyRes.status == 0 else {
                    throw UpdateError.copyAppBundleFailed(copyRes.stderr)
                }
                // 包含 Intel / macOS 14-15 `errSecItemNotFound` 自动重建钥匙串重试
                try LocalCodeSigner.ensureIdentityAndResignAppBundle(at: stagedAppURL)
                UserDefaults.standard.set(true, forKey: Self.openPanelAfterBootstrapKey)
                try Self.launchAtomicSwapAndRestart(
                    stagedAppURL: stagedAppURL,
                    targetAppURL: appURL,
                    workDir: workDir
                )
            }.value

            try? await Task.sleep(nanoseconds: 150_000_000)
            NSApplication.shared.terminate(nil)
            return true
        } catch {
            let detail: String
            if let updateErr = error as? UpdateError {
                detail = updateErr.localizedDescription(in: lang)
            } else {
                detail = error.localizedDescription
            }
            logger.error("First-launch self-signature bootstrap failed: \(detail, privacy: .public)")
            UserDefaults.standard.removeObject(forKey: openPanelAfterBootstrapKey)
            try? FileManager.default.removeItem(at: workDir)
            return false
        }
    }

    // MARK: - Atomic Swap & Restart

    static func launchAtomicSwapAndRestart(
        stagedAppURL: URL,
        targetAppURL: URL,
        workDir: URL
    ) throws {
        let pid = ProcessInfo.processInfo.processIdentifier
        let userUID = getuid()
        let userGID = getgid()
        let targetDir = targetAppURL.deletingLastPathComponent().path
        let fm = FileManager.default
        let targetExists = fm.fileExists(atPath: targetAppURL.path)
        let writable = fm.isWritableFile(atPath: targetDir) && (!targetExists || fm.isWritableFile(atPath: targetAppURL.path))

        let backupPath = targetAppURL.path + ".owlock-backup"

        if writable {
            let swapScriptURL = workDir.appendingPathComponent("swap_and_restart.sh")
            let scriptBody = """
            #!/bin/sh
            OLD_PID=\(pid)
            STAGED=\(shellSingleQuoted(stagedAppURL.path))
            TARGET=\(shellSingleQuoted(targetAppURL.path))
            BACKUP=\(shellSingleQuoted(backupPath))
            WORKDIR=\(shellSingleQuoted(workDir.path))

            i=0
            while kill -0 "$OLD_PID" 2>/dev/null && [ $i -lt 50 ]; do
                sleep 0.2
                i=$((i + 1))
            done

            rm -rf "$BACKUP"
            if [ -e "$TARGET" ]; then
                if ! mv "$TARGET" "$BACKUP"; then
                    /usr/bin/open -n "$TARGET" 2>/dev/null || true
                    exit 1
                fi
            fi

            if mv "$STAGED" "$TARGET" || /usr/bin/ditto "$STAGED" "$TARGET"; then
                rm -rf "$BACKUP" "$WORKDIR"
                /usr/bin/open -n "$TARGET"
            else
                [ -e "$BACKUP" ] && mv "$BACKUP" "$TARGET"
                rm -rf "$WORKDIR"
                /usr/bin/open -n "$TARGET" 2>/dev/null || true
                exit 1
            fi
            """
            try scriptBody.write(to: swapScriptURL, atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: swapScriptURL.path)

            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/bin/sh")
            proc.arguments = ["-c", "nohup \(shellSingleQuoted(swapScriptURL.path)) >/dev/null 2>&1 &"]
            proc.standardInput = FileHandle.nullDevice
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice
            try proc.run()
        } else {
            // 若 /Applications/Owlock.app 属于 root，直接将静态命令体与单引号参数内联传给管理员 shell，
            // 不再落盘并执行用户可写临时目录中的 .sh 文件，杜绝输密码窗口期的 TOCTOU 篡改风险
            let inlineCmd = Self.buildInlineAdminSwapCommand(
                oldPID: pid,
                stagedPath: stagedAppURL.path,
                targetPath: targetAppURL.path,
                backupPath: backupPath,
                workDirPath: workDir.path,
                userUID: userUID,
                userGID: userGID
            )
            let res = try runAppleScriptAdminShell(inlineCmd)
            guard res.status == 0 else {
                throw UpdateError.adminPermissionRequired(res.stderr)
            }
        }
    }

    /// 构造不依赖外部脚本文件的纯内联管理员替换命令（静态命令体不含任何路径插值与单引号，所有路径均作为独立位置参数传递）
    static func buildInlineAdminSwapCommand(
        oldPID: Int32,
        stagedPath: String,
        targetPath: String,
        backupPath: String,
        workDirPath: String,
        userUID: uid_t,
        userGID: gid_t
    ) -> String {
        let body = "OLD_PID=$1; STAGED=$2; TARGET=$3; BACKUP=$4; WORKDIR=$5; UID_NUM=$6; GID_NUM=$7; i=0; while kill -0 \"$OLD_PID\" 2>/dev/null && [ $i -lt 50 ]; do sleep 0.2; i=$((i + 1)); done; rm -rf \"$BACKUP\"; if [ -e \"$TARGET\" ]; then if ! mv \"$TARGET\" \"$BACKUP\"; then /bin/launchctl asuser \"$UID_NUM\" /usr/bin/open -n \"$TARGET\" 2>/dev/null || true; exit 1; fi; fi; if mv \"$STAGED\" \"$TARGET\" || /usr/bin/ditto \"$STAGED\" \"$TARGET\"; then chown -R \"${UID_NUM}:${GID_NUM}\" \"$TARGET\" 2>/dev/null || true; rm -rf \"$BACKUP\" \"$WORKDIR\"; /bin/launchctl asuser \"$UID_NUM\" /usr/bin/open -n \"$TARGET\"; else [ -e \"$BACKUP\" ] && mv \"$BACKUP\" \"$TARGET\"; rm -rf \"$WORKDIR\"; /bin/launchctl asuser \"$UID_NUM\" /usr/bin/open -n \"$TARGET\" 2>/dev/null || true; exit 1; fi"
        let args = [
            shellSingleQuoted(String(oldPID)),
            shellSingleQuoted(stagedPath),
            shellSingleQuoted(targetPath),
            shellSingleQuoted(backupPath),
            shellSingleQuoted(workDirPath),
            shellSingleQuoted(String(userUID)),
            shellSingleQuoted(String(userGID))
        ].joined(separator: " ")
        return "nohup /bin/sh -c '\(body)' _ \(args) >/dev/null 2>&1 &"
    }

    static func shellSingleQuoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func runAppleScriptAdminShell(_ shellCommand: String) throws -> SubprocessResult {
        let escaped = shellCommand
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let script = "do shell script \"\(escaped)\" with administrator privileges"
        // 管理员授权弹窗由用户交互输入密码或按 Touch ID，不设超时限制（用户点取消会立即返回）
        return try SubprocessRunner.run("/usr/bin/osascript", arguments: ["-e", script], timeout: 0)
    }
}
