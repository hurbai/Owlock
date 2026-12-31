import Foundation
import AppKit
import CryptoKit
import Security

/// Owlock 原生轻量更新管理器：
/// - 零第三方依赖，直接通过 GitHub Releases API (`hurbai/Owlock`) 检查与下载更新；
/// - 使用本机 20 年有效期自签名代码签名证书 (`Owlock Local Signer`) 重签新版本，
///   确保无付费 Apple 开发者账号时更新后辅助功能、蓝牙与钥匙串开机密码 100% 保留。
@MainActor
final class MacUpdateManager: NSObject, ObservableObject {
    nonisolated static let githubRepo = "hurbai/Owlock"
    nonisolated static let localSignerName = "Owlock Local Signer"
    nonisolated static let expectedBundleIdentifier = "com.hurbai.owlock.mac"
    nonisolated static let openPanelAfterBootstrapKey = "owlock_open_panel_after_bootstrap"
    private static let bootstrapSkippedVersionKey = "owlock_bootstrap_sign_skipped_version"
    private static let autoCheckInterval: TimeInterval = 24 * 60 * 60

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
            UserDefaults.standard.set(autoCheckEnabled, forKey: "owlock_auto_check_updates")
            if autoCheckEnabled {
                scheduleAutoCheckIfNeeded(initialDelay: 2.0)
            } else {
                autoCheckTimer?.invalidate()
                autoCheckTimer = nil
            }
        }
    }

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

    override init() {
        let defaults = UserDefaults.standard
        self.autoCheckEnabled = defaults.object(forKey: "owlock_auto_check_updates") as? Bool ?? true
        if let ts = defaults.object(forKey: "owlock_last_update_check_ts") as? TimeInterval, ts > 0 {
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

    private func showUpToDateTemporarily(version: String) {
        upToDateDismissTimer?.invalidate()
        state = .upToDate(latestVersion: version)
        upToDateDismissTimer = Timer.scheduledTimer(withTimeInterval: 4.0, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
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
                await self.checkForUpdates(silent: true, language: .system)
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

        let checkConfig = URLSessionConfiguration.ephemeral
        checkConfig.urlCache = nil
        checkConfig.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        let checkSession = URLSession(configuration: checkConfig)
        defer { checkSession.invalidateAndCancel() }

        do {
            let (data, response) = try await checkSession.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw UpdateError.network(language.s("update.invalid_server_response"))
            }

            let now = Date()
            lastCheckedAt = now
            UserDefaults.standard.set(now.timeIntervalSince1970, forKey: "owlock_last_update_check_ts")

            if http.statusCode == 404 {
                if !silent {
                    showUpToDateTemporarily(version: currentVersion)
                }
                onDiagnosticEvent?("log.update.no_release", [currentVersion], false)
                return
            }

            if http.statusCode == 403 {
                throw UpdateError.network(language.s("update.github_api_rate_limit_reached"))
            }

            guard (200...299).contains(http.statusCode) else {
                throw UpdateError.network(language.f("update.update_check_failed_http", String(describing: http.statusCode)))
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
            if !silent {
                let message: String
                if let updateErr = error as? UpdateError {
                    message = updateErr.localizedDescription
                } else {
                    message = language.f("update.network_error", String(describing: error.localizedDescription))
                }
                state = .failed(message)
            }
            onDiagnosticEvent?("log.update.check_failed", [error.localizedDescription], true)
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

            // 2. 校验完整性（SHA-256 + 解压并校验 Bundle ID）
            state = .verifying(release)
            let expectedSHA = try await resolveExpectedSHA256(for: asset, checksumAsset: release.checksumAsset)
            if let expectedSHA {
                let actualSHA = try await Task.detached(priority: .userInitiated) {
                    try Self.sha256Hex(of: localPackageURL)
                }.value
                guard actualSHA.lowercased() == expectedSHA.lowercased() else {
                    throw UpdateError.verificationFailed(language.s("update.package_sha_256_checksum_mismatch"))
                }
                onDiagnosticEvent?("log.update.sha_ok", [], false)
            }

            let extractDir = workDir.appendingPathComponent("extracted", isDirectory: true)
            let extractedAppURL = try await Task.detached(priority: .userInitiated) {
                try Self.extractAppBundle(from: localPackageURL, into: extractDir)
            }.value

            guard let bundle = Bundle(url: extractedAppURL),
                  bundle.bundleIdentifier == Self.expectedBundleIdentifier else {
                throw UpdateError.verificationFailed(language.s("update.invalid_app_bundle_identifier_in"))
            }

            // 3. 确保本机 20 年自签名证书已就绪（优先使用独立签名钥匙串，免 codesign 密码弹窗），并重签新版 App
            state = .signing(release)
            try await Task.detached(priority: .userInitiated) {
                let signer = try Self.ensureLocalSignerIdentity()
                do {
                    try Self.resignAppBundle(at: extractedAppURL, identity: signer.sha1, keychainPath: signer.keychainPath)
                } catch {
                    // 若旧版/Intel macOS 上钥匙串条目丢失或损坏，自动重建本机签名钥匙串并重试一次
                    let desc = error.localizedDescription.lowercased()
                    if desc.contains("could not be found in the keychain") || desc.contains("errsecitemnotfound") {
                        let rebuilt = try Self.ensureLocalSignerIdentity(forceRecreate: true)
                        try Self.resignAppBundle(at: extractedAppURL, identity: rebuilt.sha1, keychainPath: rebuilt.keychainPath)
                    } else {
                        throw error
                    }
                }
            }.value
            onDiagnosticEvent?("log.update.signed", [Self.localSignerName], false)

            // 4. 原子替换目标 Owlock.app 并重启
            state = .installing(release)
            let targetAppURL = Self.resolveInstallTargetURL()
            try Self.launchAtomicSwapAndRestart(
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
            let msg = error.localizedDescription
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
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 600
        let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        downloadSession = session

        return try await withCheckedThrowingContinuation { continuation in
            self.downloadContinuation = continuation
            var req = URLRequest(url: asset.downloadURL)
            req.setValue("Owlock/\(self.currentVersion)", forHTTPHeaderField: "User-Agent")
            let task = session.downloadTask(with: req)
            self.activeDownloadTask = task
            task.resume()
        }
    }

    private func resolveExpectedSHA256(for asset: ReleaseAsset, checksumAsset: ReleaseAsset?) async throws -> String? {
        if let digest = asset.sha256Digest, !digest.isEmpty {
            return digest
        }
        guard let checksumAsset else { return nil }
        var req = URLRequest(url: checksumAsset.downloadURL, timeoutInterval: 15)
        req.setValue("Owlock/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: req)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
              let text = String(data: data, encoding: .utf8) else {
            return nil
        }
        return Self.parseSHA256(from: text, matchingFilename: asset.name)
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
            moveResult = .failure(UpdateError.network("下载更新包失败（HTTP \(http.statusCode)）"))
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

// MARK: - Nonisolated Helpers (SemVer, Extraction, Local Self-Signing & Atomic Swap)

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

    private enum UpdateError: LocalizedError {
        case network(String)
        case verificationFailed(String)
        case signingFailed(String)
        case installFailed(String)

        var errorDescription: String? {
            switch self {
            case .network(let msg),
                 .verificationFailed(let msg),
                 .signingFailed(let msg),
                 .installFailed(let msg):
                return msg
            }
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
        if let override = ProcessInfo.processInfo.environment["OWLOCK_UPDATE_FEED_URL"],
           let url = URL(string: override),
           let host = url.host?.lowercased(),
           host == "127.0.0.1" || host == "localhost" {
            return url
        }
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

    private nonisolated static func sha256Hex(of fileURL: URL) throws -> String {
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

    private nonisolated static func parseSHA256(from text: String, matchingFilename filename: String) -> String? {
        let lines = text.components(separatedBy: .newlines)
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let parts = trimmed.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard let first = parts.first, first.count == 64, first.allSatisfy({ $0.isHexDigit }) else { continue }
            if parts.count == 1 || trimmed.contains(filename) {
                return String(first)
            }
        }
        return nil
    }

    private nonisolated static func extractAppBundle(from packageURL: URL, into extractDir: URL) throws -> URL {
        try FileManager.default.createDirectory(at: extractDir, withIntermediateDirectories: true)
        let lowerName = packageURL.lastPathComponent.lowercased()

        if lowerName.hasSuffix(".zip") {
            let result = try runProcess("/usr/bin/ditto", ["-xk", packageURL.path, extractDir.path])
            guard result.status == 0 else {
                throw UpdateError.installFailed("解压更新包失败：\(result.stderr)")
            }
            return try findAppBundle(in: extractDir)
        }

        if lowerName.hasSuffix(".dmg") {
            let mountPoint = extractDir.appendingPathComponent("mnt", isDirectory: true)
            try FileManager.default.createDirectory(at: mountPoint, withIntermediateDirectories: true)
            let attach = try runProcess("/usr/bin/hdiutil", [
                "attach", "-nobrowse", "-readonly", "-mountpoint", mountPoint.path, packageURL.path
            ])
            guard attach.status == 0 else {
                throw UpdateError.installFailed("挂载 DMG 失败：\(attach.stderr)")
            }
            defer {
                _ = try? runProcess("/usr/bin/hdiutil", ["detach", mountPoint.path, "-force"])
            }
            let mountedApp = try findAppBundle(in: mountPoint)
            let copiedApp = extractDir.appendingPathComponent("Owlock.app", isDirectory: true)
            let copyRes = try runProcess("/usr/bin/ditto", [mountedApp.path, copiedApp.path])
            guard copyRes.status == 0 else {
                throw UpdateError.installFailed("复制 DMG 内应用失败：\(copyRes.stderr)")
            }
            return copiedApp
        }

        throw UpdateError.installFailed("不支持的更新包格式：\(packageURL.lastPathComponent)")
    }

    private nonisolated static func findAppBundle(in directory: URL) throws -> URL {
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
            throw UpdateError.installFailed("未能在更新包中找到 Owlock.app")
        }
        for case let url as URL in enumerator {
            if url.pathExtension == "app" {
                enumerator.skipDescendants()
                return url
            }
        }
        throw UpdateError.installFailed("未能在更新包中找到 Owlock.app")
    }

    struct LocalSignerIdentity: Sendable {
        let sha1: String
        /// 非 nil 表示位于 Owlock 独立签名钥匙串（已配置 codesign 分区免弹窗）；nil 表示兼容旧版登录钥匙串
        let keychainPath: String?
    }

    private nonisolated static var dedicatedSignerDirURL: URL {
        URL(fileURLWithPath: (NSHomeDirectory() as NSString).appendingPathComponent("Library/Application Support/Owlock"), isDirectory: true)
    }

    private nonisolated static var dedicatedKeychainPath: String {
        dedicatedSignerDirURL.appendingPathComponent("signer.keychain-db").path
    }

    private nonisolated static var dedicatedKeychainPassPath: String {
        dedicatedSignerDirURL.appendingPathComponent(".signer_kc_pass").path
    }

    /// 解锁 Owlock 专属签名钥匙串（若存在），成功返回钥匙串路径
    private nonisolated static func unlockDedicatedKeychainIfPresent() -> String? {
        let fm = FileManager.default
        let kcPath = dedicatedKeychainPath
        let passPath = dedicatedKeychainPassPath
        guard fm.fileExists(atPath: kcPath),
              let rawPass = try? String(contentsOfFile: passPath, encoding: .utf8) else {
            return nil
        }
        let pass = rawPass.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !pass.isEmpty else { return nil }
        guard let res = try? runProcess("/usr/bin/security", ["unlock-keychain", "-p", pass, kcPath]),
              res.status == 0 else {
            return nil
        }
        return kcPath
    }

    /// 返回已受系统信任的本机签名身份（优先独立签名钥匙串，其次兼容旧版登录钥匙串）
    nonisolated static func findTrustedLocalSignerIdentity() -> LocalSignerIdentity? {
        if let kcPath = unlockDedicatedKeychainIfPresent(),
           let sha1 = findSignerSHA1(validOnly: true, keychainPath: kcPath) {
            return LocalSignerIdentity(sha1: sha1, keychainPath: kcPath)
        }
        if let sha1 = findSignerSHA1(validOnly: true, keychainPath: nil) {
            return LocalSignerIdentity(sha1: sha1, keychainPath: nil)
        }
        return nil
    }

    /// 返回已受系统信任的本机签名证书 SHA-1 指纹（必须带 -v 校验 anchor trusted，确保 tccd 辅助功能/蓝牙与钥匙串在历次更新后持久保留）
    nonisolated static func findTrustedLocalSignerSHA1() -> String? {
        findTrustedLocalSignerIdentity()?.sha1
    }

    private nonisolated static func findSignerSHA1(validOnly: Bool, keychainPath: String? = nil) -> String? {
        var args = validOnly
            ? ["find-identity", "-v", "-p", "codesigning"]
            : ["find-identity", "-p", "codesigning"]
        if let keychainPath {
            args.append(keychainPath)
        }
        guard let result = try? runProcess("/usr/bin/security", args),
              result.status == 0 else {
            return nil
        }
        for line in result.stdout.components(separatedBy: .newlines) {
            guard line.contains("\"\(localSignerName)\"") else { continue }
            let tokens = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            if tokens.count >= 2 {
                let candidate = String(tokens[1])
                if candidate.count == 40, candidate.allSatisfy({ $0.isHexDigit }) {
                    return candidate
                }
            }
        }
        return nil
    }

    /// 直接在当前图形界面进程调用 Security.framework 原生 API 写入系统管理员代码签名信任（/Library/Security/Trust Settings/Admin.plist），
    /// 彻底规避 osascript 非交互子进程触发 `no user interaction was possible` 报错，且仅需首次授权一次（原生 Touch ID / 管理员密码框）。
    private nonisolated static func trustCertificateForCodeSigning(_ cert: SecCertificate) throws {
        guard let policy = SecPolicyCreateWithProperties(kSecPolicyAppleCodeSigning, nil) else {
            throw UpdateError.signingFailed("无法创建代码签名信任策略")
        }
        let trustSettings: [[String: Any]] = [[
            kSecTrustSettingsPolicy as String: policy,
            kSecTrustSettingsResult as String: NSNumber(value: SecTrustSettingsResult.trustRoot.rawValue)
        ]]
        let status = SecTrustSettingsSetTrustSettings(cert, .admin, trustSettings as CFTypeRef)
        guard status == errSecSuccess else {
            if status == errSecUserCanceled || status == -60006 {
                throw UpdateError.signingFailed("已取消管理员证书信任授权（可随时重试）")
            }
            let detail = (SecCopyErrorMessageString(status, nil) as String?) ?? "OSStatus \(status)"
            throw UpdateError.signingFailed("未能完成本地证书信任授权：\(detail)")
        }
    }

    /// 自动创建并信任本机 20 年有效期代码签名证书（若尚未存在），存入 Owlock 专属签名钥匙串并自动配置
    /// `set-key-partition-list -S apple-tool:,apple:,codesign:`，彻底免除后续 `codesign` 访问私钥时的钥匙串密码弹窗；
    /// 同时通过原生 `SecTrustSettingsSetTrustSettings(..., .admin, ...)` 设为系统信任（`anchor trusted = 0`），
    /// 确保 root `tccd`（辅助功能）、蓝牙权限与钥匙串开机密码在后续历次更新中 100% 持久保留。
    @discardableResult
    nonisolated static func ensureLocalSignerIdentity(forceRecreate: Bool = false) throws -> LocalSignerIdentity {
        if !forceRecreate, let existing = findTrustedLocalSignerIdentity() {
            return existing
        }

        let fm = FileManager.default
        let dirURL = dedicatedSignerDirURL
        try fm.createDirectory(at: dirURL, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])

        let kcPath = dedicatedKeychainPath
        let passPath = dedicatedKeychainPassPath
        try? fm.removeItem(atPath: kcPath)
        try? fm.removeItem(atPath: passPath)

        let kcPass = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        try kcPass.write(toFile: passPath, atomically: true, encoding: .utf8)
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: passPath)

        let cleanupDedicatedKeychain = {
            try? fm.removeItem(atPath: kcPath)
            try? fm.removeItem(atPath: passPath)
        }

        let createKC = try runProcess("/usr/bin/security", ["create-keychain", "-p", kcPass, kcPath])
        guard createKC.status == 0 else {
            cleanupDedicatedKeychain()
            throw UpdateError.signingFailed("创建本地签名钥匙串失败：\(createKC.stderr)")
        }
        _ = try? runProcess("/usr/bin/security", ["set-keychain-settings", kcPath])
        let unlockKC = try runProcess("/usr/bin/security", ["unlock-keychain", "-p", kcPass, kcPath])
        guard unlockKC.status == 0 else {
            cleanupDedicatedKeychain()
            throw UpdateError.signingFailed("解锁本地签名钥匙串失败：\(unlockKC.stderr)")
        }

        let tmpDir = fm.temporaryDirectory
            .appendingPathComponent("OwlockSigner-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmpDir) }

        let cfgURL = tmpDir.appendingPathComponent("openssl.cnf")
        let keyURL = tmpDir.appendingPathComponent("OwlockLocalSigner.key")
        let certURL = tmpDir.appendingPathComponent("OwlockLocalSigner.crt")
        let derURL = tmpDir.appendingPathComponent("OwlockLocalSigner.der")
        let p12URL = tmpDir.appendingPathComponent("OwlockLocalSigner.p12")

        let opensslConfig = """
        [ req ]
        default_bits       = 2048
        distinguished_name = req_dn
        x509_extensions    = v3_codesign
        prompt             = no

        [ req_dn ]
        CN = \(localSignerName)
        O  = Owlock Local Signing

        [ v3_codesign ]
        basicConstraints       = critical, CA:FALSE
        keyUsage               = critical, digitalSignature
        extendedKeyUsage       = critical, codeSigning
        subjectKeyIdentifier   = hash
        authorityKeyIdentifier = keyid:always
        """
        try opensslConfig.write(to: cfgURL, atomically: true, encoding: .utf8)

        let gen = try runProcess("/usr/bin/openssl", [
            "req", "-x509", "-newkey", "rsa:2048", "-nodes",
            "-keyout", keyURL.path,
            "-out", certURL.path,
            "-days", "7300",
            "-config", cfgURL.path
        ])
        guard gen.status == 0 else {
            cleanupDedicatedKeychain()
            throw UpdateError.signingFailed("生成本地签名证书失败：\(gen.stderr)")
        }

        let derConvert = try runProcess("/usr/bin/openssl", [
            "x509", "-in", certURL.path, "-outform", "der", "-out", derURL.path
        ])
        guard derConvert.status == 0,
              let derData = try? Data(contentsOf: derURL),
              let secCert = SecCertificateCreateWithData(nil, derData as CFData) else {
            cleanupDedicatedKeychain()
            throw UpdateError.signingFailed("解析本地签名证书数据失败")
        }

        let p12Pass = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        let exportP12 = try runProcess("/usr/bin/openssl", [
            "pkcs12", "-export",
            "-inkey", keyURL.path,
            "-in", certURL.path,
            "-out", p12URL.path,
            "-name", localSignerName,
            "-passout", "pass:\(p12Pass)"
        ])
        guard exportP12.status == 0 else {
            cleanupDedicatedKeychain()
            throw UpdateError.signingFailed("导出本地签名证书失败：\(exportP12.stderr)")
        }

        let importRes = try runProcess("/usr/bin/security", [
            "import", p12URL.path,
            "-k", kcPath,
            "-P", p12Pass,
            "-T", "/usr/bin/codesign",
            "-T", "/usr/bin/security"
        ])
        guard importRes.status == 0 else {
            cleanupDedicatedKeychain()
            throw UpdateError.signingFailed("导入本地证书到独立签名钥匙串失败：\(importRes.stderr)")
        }

        // 核心：设置私钥分区列表，彻底消除 codesign 访问私钥时的登录钥匙串密码弹窗
        let partRes = try runProcess("/usr/bin/security", [
            "set-key-partition-list",
            "-S", "apple-tool:,apple:,codesign:",
            "-s",
            "-k", kcPass,
            kcPath
        ])
        guard partRes.status == 0 else {
            cleanupDedicatedKeychain()
            throw UpdateError.signingFailed("配置本地签名钥匙串免弹窗权限失败：\(partRes.stderr)")
        }

        do {
            try trustCertificateForCodeSigning(secCert)
        } catch {
            cleanupDedicatedKeychain()
            throw error
        }

        guard let newIdentity = findTrustedLocalSignerIdentity() else {
            cleanupDedicatedKeychain()
            throw UpdateError.signingFailed("本地证书已信任但尚未在独立钥匙串生效，请重试")
        }
        return newIdentity
    }

    @discardableResult
    nonisolated static func ensureLocalSignerCertificate() throws -> String {
        try ensureLocalSignerIdentity().sha1
    }

    /// 临时将独立签名钥匙串加入用户钥匙串搜索列表并在结束时还原：
    /// 修复 macOS 14/15（尤其是 Intel 机型）上 `codesign --keychain <customPath>` 报错
    /// `The specified item could not be found in the keychain` 的系统缺陷，同时不污染用户「钥匙串访问」侧栏。
    private nonisolated static func withKeychainInUserSearchList<T>(_ keychainPath: String?, _ body: () throws -> T) throws -> T {
        guard let keychainPath, !keychainPath.isEmpty else {
            return try body()
        }
        let listRes = try? runProcess("/usr/bin/security", ["list-keychains", "-d", "user"])
        let existing: [String] = (listRes?.status == 0 ? listRes?.stdout : nil)?
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\""))) }
            .filter { !$0.isEmpty } ?? []

        let alreadyListed = existing.contains(keychainPath)
        if !alreadyListed && !existing.isEmpty {
            _ = try? runProcess("/usr/bin/security", ["list-keychains", "-d", "user", "-s"] + existing + [keychainPath])
        }
        defer {
            if !alreadyListed && !existing.isEmpty {
                _ = try? runProcess("/usr/bin/security", ["list-keychains", "-d", "user", "-s"] + existing)
            }
        }
        return try body()
    }

    nonisolated static func resignAppBundle(at appURL: URL, identity: String, keychainPath: String? = nil) throws {
        _ = try? runProcess("/usr/bin/xattr", ["-cr", appURL.path])

        // 若使用独立签名钥匙串，在签名瞬间再次确保其已解锁，避免休眠或系统自动锁定后 codesign 找不到私钥
        if let keychainPath, keychainPath == dedicatedKeychainPath {
            _ = unlockDedicatedKeychainIfPresent()
        }

        let tmpEnt = FileManager.default.temporaryDirectory
            .appendingPathComponent("owlock-ent-\(UUID().uuidString).plist")
        defer { try? FileManager.default.removeItem(at: tmpEnt) }

        let extracted = try? runProcess("/usr/bin/codesign", ["-d", "--entitlements", "-", "--xml", appURL.path])
        let entitlementsXML: String
        if let extracted, extracted.status == 0, extracted.stdout.contains("<plist") {
            entitlementsXML = extracted.stdout
        } else {
            entitlementsXML = """
            <?xml version="1.0" encoding="UTF-8"?>
            <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
            <plist version="1.0">
            <dict>
                <key>com.apple.security.app-sandbox</key>
                <false/>
            </dict>
            </plist>
            """
        }
        try entitlementsXML.write(to: tmpEnt, atomically: true, encoding: .utf8)

        let sign: (status: Int32, stdout: String, stderr: String) = try withKeychainInUserSearchList(keychainPath) {
            var signArgs = [
                "--force", "--deep",
                "--options", "runtime",
                "--timestamp=none",
                "--entitlements", tmpEnt.path
            ]
            if let keychainPath {
                signArgs += ["--keychain", keychainPath]
            }
            signArgs += ["--sign", identity, appURL.path]

            let primary = try runProcess("/usr/bin/codesign", signArgs)
            if primary.status == 0 {
                return primary
            }
            // 兼容部分 macOS 版本：若按 40 位 SHA-1 失败但位于独立签名钥匙串中，尝试按证书名称再签一次
            if let keychainPath,
               primary.stderr.lowercased().contains("could not be found in the keychain") {
                let retryArgs = [
                    "--force", "--deep",
                    "--options", "runtime",
                    "--timestamp=none",
                    "--entitlements", tmpEnt.path,
                    "--keychain", keychainPath,
                    "--sign", localSignerName,
                    appURL.path
                ]
                let retry = try runProcess("/usr/bin/codesign", retryArgs)
                if retry.status == 0 {
                    return retry
                }
            }
            return primary
        }
        guard sign.status == 0 else {
            throw UpdateError.signingFailed("使用本地证书签名失败：\(sign.stderr)")
        }

        let verify = try runProcess("/usr/bin/codesign", ["--verify", "--deep", "--strict", appURL.path])
        guard verify.status == 0 else {
            throw UpdateError.signingFailed("重签后校验失败：\(verify.stderr)")
        }
    }

    nonisolated static func resolveInstallTargetURL() -> URL {
        let currentPath = Bundle.main.bundleURL.path
        if currentPath.hasPrefix("/Applications/") || currentPath.hasPrefix("\(NSHomeDirectory())/Applications/") {
            return Bundle.main.bundleURL
        }
        return URL(fileURLWithPath: "/Applications/Owlock.app", isDirectory: true)
    }

    nonisolated static func isInstalledInApplicationsFolder(_ bundleURL: URL = Bundle.main.bundleURL) -> Bool {
        let path = bundleURL.path
        return path.hasPrefix("/Applications/") || path.hasPrefix("\(NSHomeDirectory())/Applications/")
    }

    /// 返回当前应用包的二进制 CDHash 十六进制指纹（用于检测版本更新/重签后的二进制变更，及时在桌面完成钥匙串预热授权，避免锁屏后首次读钥匙串被系统弹窗卡住）
    nonisolated static func currentBundleCDHash(_ bundleURL: URL = Bundle.main.bundleURL) -> String {
        var staticCode: SecStaticCode?
        if SecStaticCodeCreateWithPath(bundleURL as CFURL, [], &staticCode) == errSecSuccess,
           let code = staticCode {
            var infoRef: CFDictionary?
            if SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &infoRef) == errSecSuccess,
               let info = infoRef as? [String: Any],
               let uniqueData = info[kSecCodeInfoUnique as String] as? Data,
               !uniqueData.isEmpty {
                return uniqueData.map { String(format: "%02x", $0) }.joined()
            }
        }
        let ver = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "1.0.0"
        let build = (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String) ?? "1"
        return "\(ver)_\(build)"
    }

    /// 检测指定应用包是否为临时 Ad-hoc 签名（例如刚从 .dmg 拖入 Applications 尚未用本机证书转正）
    nonisolated static func isBundleAdHocSigned(_ bundleURL: URL = Bundle.main.bundleURL) -> Bool {
        var staticCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(bundleURL as CFURL, [], &staticCode) == errSecSuccess,
              let code = staticCode else {
            return false
        }
        var infoRef: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &infoRef) == errSecSuccess,
              let info = infoRef as? [String: Any] else {
            return false
        }
        if let flagsNum = info[kSecCodeInfoFlags as String] as? NSNumber {
            if (flagsNum.uint32Value & SecCodeSignatureFlags.adhoc.rawValue) != 0 {
                return true
            }
        }
        let certs = info[kSecCodeInfoCertificates as String] as? [SecCertificate]
        return (certs == nil || certs?.isEmpty == true)
    }

    /// `.dmg` 首次启动自签名转正：
    /// 在请求蓝牙、辅助功能权限与保存钥匙串密码之前，先将 `/Applications/Owlock.app` 从临时 Ad-hoc 签名切换为本机 20 年信任证书签名并自动重启，
    /// 使首次授予的全部系统权限从 v1.0.0 起直接绑定长期证书，后续任意版本升级均 100% 零密码弹窗、零重新授权。
    /// - Returns: `true` 表示已完成原地重签并触发重启（调用方应停止后续初始化）；`false` 表示无需处理或用户选择跳过，继续正常启动。
    static func bootstrapSelfSignatureOnFirstLaunchIfNeeded() async -> Bool {
        let appURL = Bundle.main.bundleURL
        guard isInstalledInApplicationsFolder(appURL), isBundleAdHocSigned(appURL) else {
            return false
        }

        let currentVer = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "1.0.0"
        if UserDefaults.standard.string(forKey: bootstrapSkippedVersionKey) == currentVer {
            return false
        }

        let hasExistingSigner = await Task.detached(priority: .userInitiated) {
            Self.findTrustedLocalSignerIdentity() != nil
        }.value

        // 若本机尚未创建过信任证书，先弹一次简洁说明框让用户知晓接下来的系统信任密码用途（若已有证书则全静默 0 弹窗直接转正）
        if !hasExistingSigner {
            let lang = AppLanguage(rawValue: UserDefaults.standard.string(forKey: "owlock_app_language") ?? "") ?? .system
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
                let signer = try Self.ensureLocalSignerIdentity()
                try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
                let stagedAppURL = workDir.appendingPathComponent("Owlock.app", isDirectory: true)
                let copyRes = try Self.runProcess("/usr/bin/ditto", [appURL.path, stagedAppURL.path])
                guard copyRes.status == 0 else {
                    throw UpdateError.installFailed("复制应用包失败：\(copyRes.stderr)")
                }
                try Self.resignAppBundle(at: stagedAppURL, identity: signer.sha1, keychainPath: signer.keychainPath)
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
            UserDefaults.standard.removeObject(forKey: openPanelAfterBootstrapKey)
            try? FileManager.default.removeItem(at: workDir)
            return false
        }
    }

    private nonisolated static func launchAtomicSwapAndRestart(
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

        let swapScriptURL = workDir.appendingPathComponent("swap_and_restart.sh")
        let backupPath = targetAppURL.path + ".owlock-backup"
        let launchCmd = writable
            ? "/usr/bin/open -n \"$TARGET\""
            : "/bin/launchctl asuser \(userUID) /usr/bin/open -n \"$TARGET\""
        let chownLine = writable
            ? ""
            : "chown -R \(userUID):\(userGID) \"$TARGET\" 2>/dev/null || true\n    "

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
                \(launchCmd) 2>/dev/null || true
                exit 1
            fi
        fi

        if mv "$STAGED" "$TARGET" || /usr/bin/ditto "$STAGED" "$TARGET"; then
            \(chownLine)rm -rf "$BACKUP" "$WORKDIR"
            \(launchCmd)
        else
            [ -e "$BACKUP" ] && mv "$BACKUP" "$TARGET"
            rm -rf "$WORKDIR"
            \(launchCmd) 2>/dev/null || true
            exit 1
        fi
        """
        try scriptBody.write(to: swapScriptURL, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: swapScriptURL.path)

        if writable {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/bin/sh")
            proc.arguments = ["-c", "nohup \(shellSingleQuoted(swapScriptURL.path)) >/dev/null 2>&1 &"]
            proc.standardInput = FileHandle.nullDevice
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice
            try proc.run()
        } else {
            // 若 /Applications/Owlock.app 属于 root，则走管理员授权完成替换
            let res = try runAppleScriptAdminShell("nohup \(shellSingleQuoted(swapScriptURL.path)) >/dev/null 2>&1 &")
            guard res.status == 0 else {
                throw UpdateError.installFailed("替换应用需要管理员权限：\(res.stderr)")
            }
        }
    }

    private nonisolated static func shellSingleQuoted(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private nonisolated static func runAppleScriptAdminShell(_ shellCommand: String) throws -> (status: Int32, stdout: String, stderr: String) {
        let escaped = shellCommand
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let script = "do shell script \"\(escaped)\" with administrator privileges"
        return try runProcess("/usr/bin/osascript", ["-e", script])
    }

    private nonisolated static func runProcess(_ executable: String, _ arguments: [String]) throws -> (status: Int32, stdout: String, stderr: String) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = arguments
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        try proc.run()
        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        let stdout = String(data: outData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let stderr = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return (proc.terminationStatus, stdout, stderr)
    }
}
