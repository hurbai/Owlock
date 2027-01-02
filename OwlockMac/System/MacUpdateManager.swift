import Foundation
import AppKit
import CryptoKit

// MARK: - Localized Update Errors

enum UpdateError: LocalizedError, Sendable {
    case invalidServerResponse
    case githubRateLimited
    case checkFailedHTTP(Int)
    case downloadFailedHTTP(Int)

    case checksumFetchFailed(statusCode: Int?)
    case checksumParseFailed(filename: String)
    case checksumUnavailable(filename: String)
    case checksumMismatch
    case invalidBundleIdentifier
    case versionDowngradeRejected(bundled: String, expected: String)

    case extractZipFailed(String)
    case mountDMGFailed(String)
    case copyDMGAppFailed(String)
    case unsupportedPackageFormat(String)
    case appBundleNotFound
    case copyAppBundleFailed(String)
    case adminPermissionRequired(String)

    case trustPolicyCreationFailed
    case trustAuthorizationCancelled
    case trustAuthorizationFailed(String)
    case createKeychainFailed(String)
    case unlockKeychainFailed(String)
    case generateCertificateFailed(String)
    case parseCertificateFailed
    case exportCertificateFailed(String)
    case importCertificateFailed(String)
    case configureKeychainPartitionFailed(String)
    case certificateNotEffectiveYet
    case codesignFailed(String)
    case codesignVerifyFailed(String)

    var errorDescription: String? {
        let stored = UserDefaults.standard.string(forKey: OwlockDefaults.Key.appLanguage) ?? ""
        let lang = AppLanguage(rawValue: stored) ?? OwlockDefaults.appLanguage
        return localizedDescription(in: lang)
    }

    func localizedDescription(in language: AppLanguage) -> String {
        switch self {
        case .invalidServerResponse:
            return language.s("update.invalid_server_response")
        case .githubRateLimited:
            return language.s("update.github_api_rate_limit_reached")
        case .checkFailedHTTP(let code):
            return language.f("update.update_check_failed_http", String(code))
        case .downloadFailedHTTP(let code):
            return Self.pick(
                language,
                zhHans: "下载更新包失败（HTTP \(code)）",
                zhHant: "下載更新包失敗（HTTP \(code)）",
                en: "Failed to download update package (HTTP \(code))"
            )
        case .checksumFetchFailed(let statusCode):
            if let statusCode {
                return Self.pick(
                    language,
                    zhHans: "下载校验文件失败（HTTP \(statusCode)），已中止更新",
                    zhHant: "下載校驗檔失敗（HTTP \(statusCode)），已中止更新",
                    en: "Failed to fetch checksum file (HTTP \(statusCode)); update aborted"
                )
            }
            return Self.pick(
                language,
                zhHans: "下载校验文件失败，已中止更新",
                zhHant: "下載校驗檔失敗，已中止更新",
                en: "Failed to fetch checksum file; update aborted"
            )
        case .checksumParseFailed(let filename):
            return Self.pick(
                language,
                zhHans: "无法从校验文件中解析 \(filename) 的 SHA-256，已中止更新",
                zhHant: "無法從校驗檔中解析 \(filename) 的 SHA-256，已中止更新",
                en: "Could not parse SHA-256 for \(filename) from checksum file; update aborted"
            )
        case .checksumUnavailable(let filename):
            return Self.pick(
                language,
                zhHans: "发布版本未提供 \(filename) 的 SHA-256 校验摘要，为保证安全已中止更新",
                zhHant: "發佈版本未提供 \(filename) 的 SHA-256 校驗摘要，為確保安全已中止更新",
                en: "Release does not provide a SHA-256 checksum for \(filename); update aborted for safety"
            )
        case .checksumMismatch:
            return language.s("update.package_sha_256_checksum_mismatch")
        case .invalidBundleIdentifier:
            return language.s("update.invalid_app_bundle_identifier_in")
        case .versionDowngradeRejected(let bundled, let expected):
            return Self.pick(
                language,
                zhHans: "更新包内版本（v\(bundled)）低于目标版本（v\(expected)），已中止更新",
                zhHant: "更新包內版本（v\(bundled)）低於目標版本（v\(expected)），已中止更新",
                en: "Bundled app version (v\(bundled)) is older than expected (v\(expected)); update aborted"
            )
        case .extractZipFailed(let detail):
            return Self.pick(
                language,
                zhHans: "解压更新包失败：\(detail)",
                zhHant: "解壓縮更新包失敗：\(detail)",
                en: "Failed to extract update archive: \(detail)"
            )
        case .mountDMGFailed(let detail):
            return Self.pick(
                language,
                zhHans: "挂载 DMG 失败：\(detail)",
                zhHant: "掛載 DMG 失敗：\(detail)",
                en: "Failed to mount DMG: \(detail)"
            )
        case .copyDMGAppFailed(let detail):
            return Self.pick(
                language,
                zhHans: "复制 DMG 内应用失败：\(detail)",
                zhHant: "複製 DMG 內應用程式失敗：\(detail)",
                en: "Failed to copy app from DMG: \(detail)"
            )
        case .unsupportedPackageFormat(let name):
            return Self.pick(
                language,
                zhHans: "不支持的更新包格式：\(name)",
                zhHant: "不支援的更新包格式：\(name)",
                en: "Unsupported update package format: \(name)"
            )
        case .appBundleNotFound:
            return Self.pick(
                language,
                zhHans: "未能在更新包中找到 Owlock.app",
                zhHant: "未能在更新包中找到 Owlock.app",
                en: "Could not find Owlock.app in update package"
            )
        case .copyAppBundleFailed(let detail):
            return Self.pick(
                language,
                zhHans: "复制应用包失败：\(detail)",
                zhHant: "複製應用程式套件失敗：\(detail)",
                en: "Failed to copy app bundle: \(detail)"
            )
        case .adminPermissionRequired(let detail):
            return Self.pick(
                language,
                zhHans: "替换应用需要管理员权限：\(detail)",
                zhHant: "替換應用程式需要管理員權限：\(detail)",
                en: "Administrator privileges required to replace app: \(detail)"
            )
        case .trustPolicyCreationFailed:
            return Self.pick(
                language,
                zhHans: "无法创建代码签名信任策略",
                zhHant: "無法建立程式碼簽章信任原則",
                en: "Failed to create code-signing trust policy"
            )
        case .trustAuthorizationCancelled:
            return Self.pick(
                language,
                zhHans: "已取消管理员证书信任授权（可随时重试）",
                zhHant: "已取消管理員憑證信任授權（可隨時重試）",
                en: "Cancelled administrator certificate trust authorization (you can retry anytime)"
            )
        case .trustAuthorizationFailed(let detail):
            return Self.pick(
                language,
                zhHans: "未能完成本地证书信任授权：\(detail)",
                zhHant: "未能完成本機憑證信任授權：\(detail)",
                en: "Failed to trust local signing certificate: \(detail)"
            )
        case .createKeychainFailed(let detail):
            return Self.pick(
                language,
                zhHans: "创建本地签名钥匙串失败：\(detail)",
                zhHant: "建立本機簽章鑰匙圈失敗：\(detail)",
                en: "Failed to create local signing keychain: \(detail)"
            )
        case .unlockKeychainFailed(let detail):
            return Self.pick(
                language,
                zhHans: "解锁本地签名钥匙串失败：\(detail)",
                zhHant: "解鎖本機簽章鑰匙圈失敗：\(detail)",
                en: "Failed to unlock local signing keychain: \(detail)"
            )
        case .generateCertificateFailed(let detail):
            return Self.pick(
                language,
                zhHans: "生成本地签名证书失败：\(detail)",
                zhHant: "產生本機簽章憑證失敗：\(detail)",
                en: "Failed to generate local signing certificate: \(detail)"
            )
        case .parseCertificateFailed:
            return Self.pick(
                language,
                zhHans: "解析本地签名证书数据失败",
                zhHant: "解析本機簽章憑證資料失敗",
                en: "Failed to parse local signing certificate data"
            )
        case .exportCertificateFailed(let detail):
            return Self.pick(
                language,
                zhHans: "导出本地签名证书失败：\(detail)",
                zhHant: "匯出本機簽章憑證失敗：\(detail)",
                en: "Failed to export local signing certificate: \(detail)"
            )
        case .importCertificateFailed(let detail):
            return Self.pick(
                language,
                zhHans: "导入本地证书到独立签名钥匙串失败：\(detail)",
                zhHant: "匯入本機憑證至獨立簽章鑰匙圈失敗：\(detail)",
                en: "Failed to import local certificate into dedicated signing keychain: \(detail)"
            )
        case .configureKeychainPartitionFailed(let detail):
            return Self.pick(
                language,
                zhHans: "配置本地签名钥匙串免弹窗权限失败：\(detail)",
                zhHant: "設定本機簽章鑰匙圈免彈窗權限失敗：\(detail)",
                en: "Failed to configure signing keychain partition list: \(detail)"
            )
        case .certificateNotEffectiveYet:
            return Self.pick(
                language,
                zhHans: "本地证书已信任但尚未在独立钥匙串生效，请重试",
                zhHant: "本機憑證已信任但尚未在獨立鑰匙圈生效，請重試",
                en: "Local certificate trusted but not yet active in dedicated keychain; please retry"
            )
        case .codesignFailed(let detail):
            return Self.pick(
                language,
                zhHans: "使用本地证书签名失败：\(detail)",
                zhHant: "使用本機憑證簽章失敗：\(detail)",
                en: "Failed to sign app with local certificate: \(detail)"
            )
        case .codesignVerifyFailed(let detail):
            return Self.pick(
                language,
                zhHans: "重签后校验失败：\(detail)",
                zhHant: "重新簽章後校驗失敗：\(detail)",
                en: "Code signature verification failed after re-signing: \(detail)"
            )
        }
    }

    private static func pick(_ language: AppLanguage, zhHans: String, zhHant: String, en: String) -> String {
        switch language.resolved {
        case .zhHans, .system:
            return zhHans
        case .zhHant:
            return zhHant
        case .en:
            return en
        }
    }
}

/// Owlock 原生轻量更新管理器：
/// - 零第三方依赖，直接通过 GitHub Releases API (`hurbai/Owlock`) 检查与下载更新；
/// - 配合 `LocalCodeSigner` 使用本机 20 年有效期自签名证书重签新版本，
///   确保无付费 Apple 开发者账号时更新后辅助功能、蓝牙与钥匙串开机密码 100% 保留。
@MainActor
final class MacUpdateManager: NSObject, ObservableObject {
    nonisolated static let githubRepo = "hurbai/Owlock"
    nonisolated static let expectedBundleIdentifier = "com.hurbai.owlock.mac"
    private static let autoCheckInterval: TimeInterval = 24 * 60 * 60

    // MARK: - Models & State

    struct ReleaseAsset: Equatable, Sendable {
        let name: String
        let downloadURL: URL
        let size: Int64
        let sha256Digest: String?
    }

    struct ReleaseInfo: Equatable, Sendable {
        let version: String
        let tagName: String
        let title: String
        let notes: String
        let htmlURL: URL
        let publishedAt: String?
        let packageAsset: ReleaseAsset?
        let checksumAsset: ReleaseAsset?
    }

    enum UpdateState: Equatable {
        case idle
        case checking
        case upToDate(latestVersion: String)
        case available(ReleaseInfo)
        case downloading(progress: Double, release: ReleaseInfo)
        case verifying(ReleaseInfo)
        case signing(ReleaseInfo)
        case installing(ReleaseInfo)
        case failed(String)

        var availableRelease: ReleaseInfo? {
            switch self {
            case .available(let info),
                 .downloading(_, let info),
                 .verifying(let info),
                 .signing(let info),
                 .installing(let info):
                return info
            default:
                return nil
            }
        }

        var isBusy: Bool {
            switch self {
            case .checking, .downloading, .verifying, .signing, .installing:
                return true
            default:
                return false
            }
        }
    }

    @Published private(set) var state: UpdateState = .idle
    @Published private(set) var isChecking: Bool = false
    @Published private(set) var lastCheckedAt: Date?
    @Published var dismissedBannerVersion: String?
    @Published var autoCheckEnabled: Bool {
        didSet {
            UserDefaults.standard.set(autoCheckEnabled, forKey: OwlockDefaults.Key.autoCheckUpdates)
            if autoCheckEnabled {
                scheduleAutoCheckIfNeeded(initialDelay: 2.0)
            } else {
                autoCheckTimer?.invalidate()
                autoCheckTimer = nil
            }
        }
    }

    var appLanguageProvider: (() -> AppLanguage)?
    var onDiagnosticEvent: ((String, [String], Bool) -> Void)?
    var onPrepareForRestart: (() -> Void)?

    private var activeDownloadTask: URLSessionDownloadTask?
    private var downloadSession: URLSession?
    private var downloadContinuation: CheckedContinuation<URL, Error>?
    private var currentDownloadingRelease: ReleaseInfo?
    private var autoCheckTimer: Timer?
    private var upToDateDismissTimer: Timer?

    var currentVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0.0"
    }

    var releasesPageURL: URL {
        URL(string: "https://github.com/\(Self.githubRepo)/releases")!
    }

    var hasUnseenAvailableUpdate: Bool {
        guard case .available(let info) = state else { return false }
        return dismissedBannerVersion != info.version
    }

    init(appLanguageProvider: (() -> AppLanguage)? = nil) {
        self.appLanguageProvider = appLanguageProvider
        let defaults = UserDefaults.standard
        self.autoCheckEnabled = OwlockDefaults.bool(
            OwlockDefaults.Key.autoCheckUpdates,
            default: OwlockDefaults.autoCheckUpdates,
            in: defaults
        )
        let ts = defaults.double(forKey: OwlockDefaults.Key.lastUpdateCheckTs)
        if ts > 0 {
            self.lastCheckedAt = Date(timeIntervalSince1970: ts)
        }
        super.init()
        if autoCheckEnabled {
            scheduleAutoCheckIfNeeded(initialDelay: 15.0)
        }
    }

    func stop() {
        autoCheckTimer?.invalidate()
        autoCheckTimer = nil
        upToDateDismissTimer?.invalidate()
        upToDateDismissTimer = nil
        cancelDownload()
    }

    /// 切换页面或关闭面板时，清理“已是最新版本”等临时提示，避免下次进来一直停留
    func clearTransientStatus() {
        upToDateDismissTimer?.invalidate()
        upToDateDismissTimer = nil
        if case .upToDate = state {
            state = .idle
        }
    }

    private func resolvedAppLanguage() -> AppLanguage {
        if let provided = appLanguageProvider?() {
            return provided
        }
        let raw = UserDefaults.standard.string(forKey: OwlockDefaults.Key.appLanguage) ?? ""
        return AppLanguage(rawValue: raw) ?? OwlockDefaults.appLanguage
    }

    private func showUpToDateTemporarily(version: String) {
        upToDateDismissTimer?.invalidate()
        state = .upToDate(latestVersion: version)
        upToDateDismissTimer = Timer.scheduledTimer(withTimeInterval: 4.0, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.upToDateDismissTimer = nil
                if case .upToDate = self.state {
                    self.state = .idle
                }
            }
        }
    }

    deinit {
        autoCheckTimer?.invalidate()
        upToDateDismissTimer?.invalidate()
        downloadSession?.invalidateAndCancel()
    }

    // MARK: - Auto Check Scheduling

    func scheduleAutoCheckIfNeeded(initialDelay: TimeInterval = 15.0) {
        autoCheckTimer?.invalidate()
        guard autoCheckEnabled else { return }

        let now = Date()
        let nextInterval: TimeInterval
        if let last = lastCheckedAt {
            let elapsed = now.timeIntervalSince(last)
            nextInterval = elapsed >= Self.autoCheckInterval ? initialDelay : max(60, Self.autoCheckInterval - elapsed)
        } else {
            nextInterval = initialDelay
        }

        autoCheckTimer = Timer.scheduledTimer(withTimeInterval: nextInterval, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.autoCheckEnabled else { return }
                await self.checkForUpdates(silent: true, language: self.resolvedAppLanguage())
                self.scheduleAutoCheckIfNeeded(initialDelay: Self.autoCheckInterval)
            }
        }
    }

    // MARK: - Check for Updates (GitHub Releases API)

    func checkForUpdates(silent: Bool = false, language: AppLanguage) async {
        guard !isChecking, !state.isBusy else { return }
        isChecking = true
        defer { isChecking = false }
        if !silent, case .idle = state {
            state = .checking
        }

        guard let baseURL = Self.resolveLatestReleaseURL() else {
            if !silent {
                state = .failed(language.s("update.invalid_update_url"))
            }
            return
        }

        // GitHub API 返回 `cache-control: public, max-age=60, s-maxage=60`；
        // 手动点「检查更新」时附加时间戳查询参数 + ephemeral 会话 + no-cache 请求头，穿透本机与中间代理/CDN 缓存，保证第一次点击即拿到最新版本。
        let url: URL
        if !silent, var comps = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) {
            var items = comps.queryItems ?? []
            items.append(URLQueryItem(name: "_t", value: String(Int(Date().timeIntervalSince1970))))
            comps.queryItems = items
            url = comps.url ?? baseURL
        } else {
            url = baseURL
        }

        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 15)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("Owlock/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        request.setValue("no-cache, no-store, max-age=0", forHTTPHeaderField: "Cache-Control")
        request.setValue("no-cache", forHTTPHeaderField: "Pragma")

        let checkSession = Self.makeNoCacheSession()
        defer { checkSession.invalidateAndCancel() }

        do {
            let (data, response) = try await checkSession.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw UpdateError.invalidServerResponse
            }

            let now = Date()
            lastCheckedAt = now
            UserDefaults.standard.set(now.timeIntervalSince1970, forKey: OwlockDefaults.Key.lastUpdateCheckTs)

            if http.statusCode == 404 {
                if !silent {
                    showUpToDateTemporarily(version: currentVersion)
                }
                onDiagnosticEvent?("log.update.no_release", [currentVersion], false)
                return
            }

            if http.statusCode == 403 {
                throw UpdateError.githubRateLimited
            }

            guard (200...299).contains(http.statusCode) else {
                throw UpdateError.checkFailedHTTP(http.statusCode)
            }

            let dto = try JSONDecoder().decode(GitHubReleaseDTO.self, from: data)
            let release = Self.buildReleaseInfo(from: dto)

            if Self.compareVersions(release.version, currentVersion) == .orderedDescending {
                upToDateDismissTimer?.invalidate()
                upToDateDismissTimer = nil
                if dismissedBannerVersion != release.version {
                    dismissedBannerVersion = nil
                }
                state = .available(release)
                onDiagnosticEvent?("log.update.found", [release.version, currentVersion], false)
            } else {
                if !silent {
                    showUpToDateTemporarily(version: release.version)
                }
                onDiagnosticEvent?("log.update.up_to_date", [currentVersion, release.version], false)
            }
        } catch {
            let message: String
            if let updateErr = error as? UpdateError {
                message = updateErr.localizedDescription(in: language)
            } else {
                message = language.f("update.network_error", error.localizedDescription)
            }
            if !silent {
                state = .failed(message)
            }
            onDiagnosticEvent?("log.update.check_failed", [message], true)
        }
    }

    // MARK: - Download, Verify, Re-sign, Atomic Replace & Relaunch

    func installAvailableUpdate(language: AppLanguage) async {
        guard let release = state.availableRelease else { return }
        guard let asset = release.packageAsset else {
            NSWorkspace.shared.open(release.htmlURL)
            return
        }
        guard !isChecking, !state.isBusy else { return }

        let workDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("OwlockUpdate-\(UUID().uuidString)", isDirectory: true)
        var keepWorkDirForSwapScript = false
        defer {
            if !keepWorkDirForSwapScript {
                try? FileManager.default.removeItem(at: workDir)
            }
        }

        do {
            try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)

            // 1. 下载更新包（带进度）
            state = .downloading(progress: 0, release: release)
            onDiagnosticEvent?("log.update.downloading", [asset.name], false)
            let downloadedTempURL = try await downloadAsset(asset, release: release)
            let localPackageURL = workDir.appendingPathComponent(asset.name)
            try FileManager.default.moveItem(at: downloadedTempURL, to: localPackageURL)

            // 2. 校验完整性（严格 fail-closed：缺少 SHA-256 摘要或校验不匹配均中止更新，再解压校验 Bundle ID）
            state = .verifying(release)
            guard let expectedSHA = try await resolveExpectedSHA256(for: asset, checksumAsset: release.checksumAsset) else {
                throw UpdateError.checksumUnavailable(filename: asset.name)
            }
            let actualSHA = try await Task.detached(priority: .userInitiated) {
                try Self.sha256Hex(of: localPackageURL)
            }.value
            guard actualSHA.lowercased() == expectedSHA.lowercased() else {
                throw UpdateError.checksumMismatch
            }
            onDiagnosticEvent?("log.update.sha_ok", [], false)

            let extractDir = workDir.appendingPathComponent("extracted", isDirectory: true)
            let extractedAppURL = try await Task.detached(priority: .userInitiated) {
                try AppBundleInstaller.extractAppBundle(from: localPackageURL, into: extractDir)
            }.value

            guard let bundle = Bundle(url: extractedAppURL),
                  bundle.bundleIdentifier == Self.expectedBundleIdentifier else {
                throw UpdateError.invalidBundleIdentifier
            }
            let bundledVersion = Self.normalizeVersion(
                (bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? ""
            )
            let expectedVersion = Self.normalizeVersion(release.version)
            guard !bundledVersion.isEmpty,
                  Self.compareVersions(bundledVersion, expectedVersion) != .orderedAscending else {
                throw UpdateError.versionDowngradeRejected(
                    bundled: bundledVersion.isEmpty ? "?" : bundledVersion,
                    expected: expectedVersion
                )
            }

            // 3. 确保本机 20 年自签名证书已就绪（优先使用独立签名钥匙串，免 codesign 密码弹窗），并重签新版 App
            state = .signing(release)
            try await Task.detached(priority: .userInitiated) {
                _ = try LocalCodeSigner.ensureIdentityAndResignAppBundle(at: extractedAppURL)
            }.value
            onDiagnosticEvent?("log.update.signed", [LocalCodeSigner.localSignerName], false)

            // 4. 原子替换目标 Owlock.app 并重启
            state = .installing(release)
            let targetAppURL = AppBundleInstaller.resolveInstallTargetURL()
            try AppBundleInstaller.launchAtomicSwapAndRestart(
                stagedAppURL: extractedAppURL,
                targetAppURL: targetAppURL,
                workDir: workDir
            )
            keepWorkDirForSwapScript = true
            onDiagnosticEvent?("log.update.restarting", [release.version], false)

            onPrepareForRestart?()
            // 稍作缓冲确保日志落盘与子进程独立运行，随后优雅退出让替换脚本接管重启
            try? await Task.sleep(nanoseconds: 250_000_000)
            NSApplication.shared.terminate(nil)
        } catch is CancellationError {
            state = .available(release)
            onDiagnosticEvent?("log.update.cancelled", [], false)
        } catch {
            let msg: String
            if let updateErr = error as? UpdateError {
                msg = updateErr.localizedDescription(in: language)
            } else {
                msg = error.localizedDescription
            }
            state = .failed(msg)
            onDiagnosticEvent?("log.update.failed", [msg], true)
        }
    }

    func cancelDownload() {
        activeDownloadTask?.cancel()
        activeDownloadTask = nil
        downloadSession?.invalidateAndCancel()
        downloadSession = nil
        if let cont = downloadContinuation {
            downloadContinuation = nil
            cont.resume(throwing: CancellationError())
        }
        if let release = currentDownloadingRelease {
            currentDownloadingRelease = nil
            state = .available(release)
        }
    }

    private func downloadAsset(_ asset: ReleaseAsset, release: ReleaseInfo) async throws -> URL {
        currentDownloadingRelease = release
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 600
        let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        downloadSession = session

        return try await withCheckedThrowingContinuation { continuation in
            self.downloadContinuation = continuation
            var req = URLRequest(url: asset.downloadURL, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData)
            req.setValue("Owlock/\(self.currentVersion)", forHTTPHeaderField: "User-Agent")
            let task = session.downloadTask(with: req)
            self.activeDownloadTask = task
            task.resume()
        }
    }

    /// 解析预期 SHA-256：若 Release 提供了 `checksumAsset`，获取失败（非 2xx）或无法解析时严格 fail-closed 中止更新，绝不静默跳过校验。
    private func resolveExpectedSHA256(for asset: ReleaseAsset, checksumAsset: ReleaseAsset?) async throws -> String? {
        if let digest = asset.sha256Digest, !digest.isEmpty {
            return digest
        }
        guard let checksumAsset else { return nil }

        var req = URLRequest(
            url: checksumAsset.downloadURL,
            cachePolicy: .reloadIgnoringLocalAndRemoteCacheData,
            timeoutInterval: 15
        )
        req.setValue("Owlock/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        req.setValue("no-cache, no-store, max-age=0", forHTTPHeaderField: "Cache-Control")
        req.setValue("no-cache", forHTTPHeaderField: "Pragma")

        let session = Self.makeNoCacheSession()
        defer { session.invalidateAndCancel() }

        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw UpdateError.checksumFetchFailed(statusCode: nil)
        }
        guard (200...299).contains(http.statusCode) else {
            throw UpdateError.checksumFetchFailed(statusCode: http.statusCode)
        }
        guard let text = String(data: data, encoding: .utf8),
              let parsed = Self.parseSHA256(from: text, matchingFilename: asset.name) else {
            throw UpdateError.checksumParseFailed(filename: asset.name)
        }
        return parsed
    }

    private nonisolated static func makeNoCacheSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        return URLSession(configuration: config)
    }
}

// MARK: - URLSessionDownloadDelegate

extension MacUpdateManager: URLSessionDownloadDelegate {
    nonisolated func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        let fraction: Double
        if totalBytesExpectedToWrite > 0 {
            fraction = min(1.0, max(0.0, Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)))
        } else {
            fraction = 0
        }
        Task { @MainActor [weak self] in
            guard let self, let release = self.currentDownloadingRelease else { return }
            self.state = .downloading(progress: fraction, release: release)
        }
    }

    nonisolated func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        let moveResult: Result<URL, Error>
        if let http = downloadTask.response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            moveResult = .failure(UpdateError.downloadFailedHTTP(http.statusCode))
        } else {
            // 必须同步把系统临时文件移走，否则代理返回后 URLSession 会立刻删除它
            let safeCopy = FileManager.default.temporaryDirectory
                .appendingPathComponent("OwlockPkg-\(UUID().uuidString).tmp")
            do {
                try FileManager.default.moveItem(at: location, to: safeCopy)
                moveResult = .success(safeCopy)
            } catch {
                moveResult = .failure(error)
            }
        }

        Task { @MainActor [weak self] in
            guard let self else {
                if case .success(let url) = moveResult {
                    try? FileManager.default.removeItem(at: url)
                }
                return
            }
            self.activeDownloadTask = nil
            self.currentDownloadingRelease = nil
            self.downloadSession?.finishTasksAndInvalidate()
            self.downloadSession = nil
            guard let cont = self.downloadContinuation else {
                if case .success(let url) = moveResult {
                    try? FileManager.default.removeItem(at: url)
                }
                return
            }
            self.downloadContinuation = nil
            switch moveResult {
            case .success(let url):
                cont.resume(returning: url)
            case .failure(let err):
                cont.resume(throwing: err)
            }
        }
    }

    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.activeDownloadTask = nil
            self.currentDownloadingRelease = nil
            self.downloadSession?.finishTasksAndInvalidate()
            self.downloadSession = nil
            guard let cont = self.downloadContinuation else { return }
            self.downloadContinuation = nil
            let nsErr = error as NSError
            if nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorCancelled {
                cont.resume(throwing: CancellationError())
            } else {
                cont.resume(throwing: error)
            }
        }
    }
}

// MARK: - Nonisolated Helpers (SemVer, Release Parsing & SHA-256)

extension MacUpdateManager {
    private struct GitHubReleaseDTO: Decodable {
        struct AssetDTO: Decodable {
            let name: String
            let browserDownloadURL: String
            let size: Int64
            let digest: String?

            enum CodingKeys: String, CodingKey {
                case name
                case browserDownloadURL = "browser_download_url"
                case size
                case digest
            }
        }

        let tagName: String
        let name: String?
        let body: String?
        let htmlURL: String
        let publishedAt: String?
        let assets: [AssetDTO]

        enum CodingKeys: String, CodingKey {
            case tagName = "tag_name"
            case name
            case body
            case htmlURL = "html_url"
            case publishedAt = "published_at"
            case assets
        }
    }

    private nonisolated static func buildReleaseInfo(from dto: GitHubReleaseDTO) -> ReleaseInfo {
        let normalizedVersion = normalizeVersion(dto.tagName)
        let htmlURL = URL(string: dto.htmlURL) ?? URL(string: "https://github.com/\(githubRepo)/releases")!

        let mappedAssets: [ReleaseAsset] = dto.assets.compactMap { item in
            guard let url = URL(string: item.browserDownloadURL) else { return nil }
            let sha: String?
            if let digest = item.digest, digest.lowercased().hasPrefix("sha256:") {
                sha = String(digest.dropFirst("sha256:".count))
            } else {
                sha = nil
            }
            return ReleaseAsset(name: item.name, downloadURL: url, size: item.size, sha256Digest: sha)
        }

        // 优先选择 .zip（可直接 ditto 解压），其次支持 .dmg
        let zipAsset = mappedAssets.first {
            let lower = $0.name.lowercased()
            return lower.hasSuffix(".zip") && lower.contains("owlock")
        } ?? mappedAssets.first {
            $0.name.lowercased().hasSuffix(".zip")
        }

        let dmgAsset = mappedAssets.first {
            let lower = $0.name.lowercased()
            return lower.hasSuffix(".dmg") && lower.contains("owlock")
        } ?? mappedAssets.first {
            $0.name.lowercased().hasSuffix(".dmg")
        }

        let packageAsset = zipAsset ?? dmgAsset
        let checksumAsset = mappedAssets.first {
            let lower = $0.name.lowercased()
            return lower.hasSuffix(".sha256") || lower.hasSuffix(".sha256sum") || lower.contains("checksum")
        }

        return ReleaseInfo(
            version: normalizedVersion,
            tagName: dto.tagName,
            title: (dto.name?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false) ? dto.name! : dto.tagName,
            notes: dto.body?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "",
            htmlURL: htmlURL,
            publishedAt: dto.publishedAt,
            packageAsset: packageAsset,
            checksumAsset: checksumAsset
        )
    }

    nonisolated static func resolveLatestReleaseURL() -> URL? {
        #if DEBUG
        if let override = ProcessInfo.processInfo.environment["OWLOCK_UPDATE_FEED_URL"],
           let url = URL(string: override),
           let host = url.host?.lowercased(),
           host == "127.0.0.1" || host == "localhost" {
            return url
        }
        #endif
        return URL(string: "https://api.github.com/repos/\(githubRepo)/releases/latest")
    }

    nonisolated static func normalizeVersion(_ raw: String) -> String {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("v") || trimmed.hasPrefix("V") {
            trimmed.removeFirst()
        }
        return trimmed
    }

    nonisolated static func compareVersions(_ lhs: String, _ rhs: String) -> ComparisonResult {
        let lParts = splitVersion(lhs)
        let rParts = splitVersion(rhs)
        let count = max(lParts.numbers.count, rParts.numbers.count)
        for idx in 0..<count {
            let lVal = idx < lParts.numbers.count ? lParts.numbers[idx] : 0
            let rVal = idx < rParts.numbers.count ? rParts.numbers[idx] : 0
            if lVal != rVal {
                return lVal < rVal ? .orderedAscending : .orderedDescending
            }
        }
        // 正式版 > 预发布版（如 1.6.0 > 1.6.0-beta.1）
        switch (lParts.prerelease, rParts.prerelease) {
        case (nil, nil):
            return .orderedSame
        case (nil, .some):
            return .orderedDescending
        case (.some, nil):
            return .orderedAscending
        case (.some(let lPre), .some(let rPre)):
            return lPre.compare(rPre, options: .numeric)
        }
    }

    private nonisolated static func splitVersion(_ raw: String) -> (numbers: [Int], prerelease: String?) {
        let normalized = normalizeVersion(raw)
        let segments = normalized.split(separator: "-", maxSplits: 1)
        let core = String(segments.first ?? "")
        let pre = segments.count > 1 ? String(segments[1]) : nil
        let nums = core.split(separator: ".").map { Int($0) ?? 0 }
        return (nums, pre)
    }

    nonisolated static func sha256Hex(of fileURL: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk = try handle.read(upToCount: 1024 * 1024) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private nonisolated static func isValidSHA256Hex(_ s: Substring) -> Bool {
        guard s.count == 64 else { return false }
        return s.unicodeScalars.allSatisfy { scalar in
            (0x30...0x39).contains(scalar.value)
                || (0x41...0x46).contains(scalar.value)
                || (0x61...0x66).contains(scalar.value)
        }
    }

    nonisolated static func parseSHA256(from text: String, matchingFilename filename: String) -> String? {
        let nonEmptyLines = text
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        guard !nonEmptyLines.isEmpty else { return nil }

        var bareSingleHash: String?
        var validLineCount = 0

        for line in nonEmptyLines {
            // 1. BSD / OpenSSL 格式：`SHA256 (<path-or-name>) = <64-hex>`
            if line.uppercased().hasPrefix("SHA256"),
               let openParen = line.firstIndex(of: "("),
               let closeParen = line.lastIndex(of: ")"),
               openParen < closeParen {
                let prefixBetween = line[line.index(line.startIndex, offsetBy: 6)..<openParen]
                let afterParen = line[line.index(after: closeParen)...].trimmingCharacters(in: .whitespaces)
                if prefixBetween.allSatisfy({ $0 == " " || $0 == "\t" }),
                   afterParen.hasPrefix("=") {
                    let hashPart = afterParen.dropFirst().trimmingCharacters(in: .whitespaces)
                    if isValidSHA256Hex(hashPart[...]) {
                        validLineCount += 1
                        let rawTarget = String(line[line.index(after: openParen)..<closeParen])
                            .trimmingCharacters(in: .whitespaces)
                        let candidateName = (rawTarget as NSString).lastPathComponent
                        if rawTarget == filename || candidateName == filename {
                            return String(hashPart)
                        }
                        continue
                    }
                }
            }

            // 2. 标准 GNU / shasum 格式：`<64-hex>  [*]<path-or-name>` 或单行纯 `<64-hex>`
            let parts = line.split(maxSplits: 1, omittingEmptySubsequences: true, whereSeparator: { $0 == " " || $0 == "\t" })
            guard let first = parts.first, isValidSHA256Hex(first) else { continue }
            validLineCount += 1
            if parts.count == 1 {
                bareSingleHash = String(first)
                continue
            }
            let rest = parts[1].trimmingCharacters(in: .whitespaces)
            let cleanedTarget = rest.hasPrefix("*") ? String(rest.dropFirst()) : rest
            let candidateName = (cleanedTarget as NSString).lastPathComponent
            if candidateName == filename || cleanedTarget == filename {
                return String(first)
            }
        }

        if nonEmptyLines.count == 1, validLineCount == 1, let bareSingleHash {
            return bareSingleHash
        }
        return nil
    }
}
