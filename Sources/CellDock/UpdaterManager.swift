import AppKit
import Combine
import Foundation

enum UpdateChannel: String, CaseIterable, Identifiable {
    case stable
    case beta

    static let defaultsKey = "CellDockUpdateChannel"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .stable: return L10n.tr("稳定版")
        case .beta: return L10n.tr("测试版")
        }
    }

    var includesPrereleases: Bool { self == .beta }
}

extension Notification.Name {
    /// Posted by `UpdaterManager.checkForUpdates()` so the app can bring the
    /// settings window forward while an update check runs.
    static let cellDockOpenSoftwareUpdateSettings = Notification.Name(
        "CellDock.OpenSoftwareUpdateSettings"
    )
}

/// Redirect-safe downloader for GitHub Release assets. Private-repository
/// assets must be requested through the `api.github.com` asset URL with
/// `Accept: application/octet-stream`; when GitHub redirects that request to
/// the pre-signed CDN host the `Authorization` header has to be stripped or
/// the CDN rejects the request with 400.
private final class GitHubAssetDownloadDelegate: NSObject, URLSessionDownloadDelegate {
    private let targetName: String
    private let onProgress: (Double) -> Void
    private let continuation: CheckedContinuation<URL, Error>
    private var session: URLSession?
    private var resumed = false

    init(
        targetName: String,
        onProgress: @escaping (Double) -> Void,
        continuation: CheckedContinuation<URL, Error>
    ) {
        self.targetName = targetName
        self.onProgress = onProgress
        self.continuation = continuation
    }

    func start(_ request: URLRequest) {
        let session = URLSession(configuration: .ephemeral, delegate: self, delegateQueue: nil)
        self.session = session
        session.downloadTask(with: request).resume()
    }

    private func resume(with result: Result<URL, Error>) {
        guard !resumed else { return }
        resumed = true
        switch result {
        case .success(let url):
            continuation.resume(returning: url)
        case .failure(let error):
            continuation.resume(throwing: error)
        }
        session?.finishTasksAndInvalidate()
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        guard totalBytesExpectedToWrite > 0 else { return }
        onProgress(Double(totalBytesWritten) / Double(totalBytesExpectedToWrite))
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        var mutableRequest = request
        // Strip the bearer token when the redirect leaves GitHub's API host
        // (e.g. objects.githubusercontent.com): the pre-signed CDN URL rejects
        // requests carrying an Authorization header.
        if request.url?.host?.lowercased() != "api.github.com" {
            mutableRequest.setValue(nil, forHTTPHeaderField: "Authorization")
        }
        completionHandler(mutableRequest)
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        let statusCode = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? -1
        guard (200..<300).contains(statusCode) else {
            resume(with: .failure(URLError(.badServerResponse)))
            return
        }
        let destination = FileManager.default.temporaryDirectory
            .appendingPathComponent("celldock-update-asset-\(UUID().uuidString)")
        do {
            // `location` is deleted as soon as this callback returns.
            try FileManager.default.moveItem(at: location, to: destination)
            resume(with: .success(destination))
        } catch {
            resume(with: .failure(error))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error else { return }
        resume(with: .failure(error))
    }
}

private enum UpdaterToolError: Error {
    case toolFailed(path: String, status: Int32)
}

@MainActor
final class UpdaterManager: NSObject, ObservableObject {
    static let shared = UpdaterManager()

    enum AuthSource: Equatable {
        case none
        case keychain
        case environment
        case ghCLI
    }

    struct AvailableUpdate: Equatable {
        let release: CellDockGitHubRelease
        let manifest: CellDockReleaseManifest?
        let resolvedVersion: String
        let resolvedBuild: Int?
    }

    enum Phase: Equatable {
        case idle
        case checking
        case upToDate(version: String)
        case updateAvailable(AvailableUpdate)
        case downloading(progress: Double, target: String)
        case verifying
        case installing
        case downloadedDMG(URL)
        case error(String)
    }

    private static let autoCheckDefaultsKey = "CellDockAutomaticallyChecksForUpdates.v1"
    private static let ghCLIPaths = [
        "/opt/homebrew/bin/gh",
        "/usr/local/bin/gh",
        "/usr/bin/gh"
    ]

    private var isOperationInProgress = false
    private var automaticCheckTimer: Timer?

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var canCheckForUpdates = true
    @Published private(set) var lastCheckedAt: Date?
    @Published private(set) var authSource: AuthSource = .none
    @Published private(set) var hasKeychainToken = false
    @Published var pendingOpenSoftwareUpdateSettings = false
    @Published var channel: UpdateChannel {
        didSet {
            UserDefaults.standard.set(channel.rawValue, forKey: UpdateChannel.defaultsKey)
        }
    }

    var automaticallyChecksForUpdates: Bool {
        get {
            if UserDefaults.standard.object(forKey: Self.autoCheckDefaultsKey) == nil {
                return true
            }
            return UserDefaults.standard.bool(forKey: Self.autoCheckDefaultsKey)
        }
        set {
            objectWillChange.send()
            UserDefaults.standard.set(newValue, forKey: Self.autoCheckDefaultsKey)
        }
    }

    var repositorySlug: String {
        let stored = Bundle.main.infoDictionary?["CellDockGitHubRepository"] as? String ?? ""
        return stored.isEmpty ? "ymqy/celldock-u60" : stored
    }

    var publicEd25519Key: String? {
        Bundle.main.infoDictionary?["SUPublicEDKey"] as? String
    }

    var currentVersion: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString")
            as? String ?? "—"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion")
            as? String ?? "—"
        return L10n.tr("版本 %@（构建 %@）", version, build)
    }

    private var terminationCancelledObserver: NSObjectProtocol?

    private override init() {
        let storedChannel = UserDefaults.standard.string(forKey: UpdateChannel.defaultsKey)
        channel = UpdateChannel(rawValue: storedChannel ?? "") ?? .stable
        super.init()
        terminationCancelledObserver = NotificationCenter.default.addObserver(
            forName: .cellDockTerminationCancelled,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.phase == .installing else { return }
                self.phase = .error(L10n.tr("无法自动退出以完成更新，请先结束通话或手动退出后重试。"))
            }
        }
    }

    // MARK: - Lifecycle

    func start() {
        refreshAuthSourceIndicator()
        // Automatic background checks only make sense from a real .app
        // bundle; keep `swift run` / test launches free of network traffic.
        guard Bundle.main.bundlePath.hasSuffix(".app") else { return }
        guard automaticallyChecksForUpdates else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in
            guard let self, self.automaticallyChecksForUpdates else { return }
            Task { await self.checkForUpdates(userInitiated: false) }
        }
        automaticCheckTimer?.invalidate()
        automaticCheckTimer = Timer.scheduledTimer(withTimeInterval: 6 * 60 * 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.automaticallyChecksForUpdates else { return }
                Task { await self.checkForUpdates(userInitiated: false) }
            }
        }
    }

    /// Synchronous entry point for SwiftUI buttons and menu commands. Brings
    /// the software-update settings forward and starts a check in the
    /// background.
    func checkForUpdates() {
        pendingOpenSoftwareUpdateSettings = true
        AppActivationPolicyCoordinator.setRegularIfNeeded()
        NSApp.activate(ignoringOtherApps: true)
        NotificationCenter.default.post(name: .cellDockOpenSoftwareUpdateSettings, object: nil)
        Task { await checkForUpdates(userInitiated: true) }
    }

    // MARK: - Keychain token management

    func saveKeychainToken(_ token: String) {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        CellDockUpdateKeychain.saveToken(trimmed)
        refreshAuthSourceIndicator()
    }

    func clearKeychainToken() {
        CellDockUpdateKeychain.deleteToken()
        refreshAuthSourceIndicator()
    }

    func refreshAuthSourceIndicator() {
        hasKeychainToken = CellDockUpdateKeychain.loadToken() != nil
        Task { [weak self] in
            guard let self else { return }
            let (_, source) = await self.resolveAuthToken()
            self.authSource = source
        }
    }

    // MARK: - Auth resolution

    private func resolveAuthToken() async -> (token: String?, source: AuthSource) {
        if let token = CellDockUpdateKeychain.loadToken(), !token.isEmpty {
            return (token, .keychain)
        }
        if let token = ProcessInfo.processInfo.environment["CELLDOCK_GITHUB_TOKEN"]?
            .trimmingCharacters(in: .whitespacesAndNewlines), !token.isEmpty {
            return (token, .environment)
        }
        if let token = await Self.ghCLIAuthToken() {
            return (token, .ghCLI)
        }
        return (nil, .none)
    }

    private static func ghCLIAuthToken() async -> String? {
        let fileManager = FileManager.default
        for path in ghCLIPaths where fileManager.isExecutableFile(atPath: path) {
            let token = await Task.detached(priority: .utility) { () -> String? in
                let process = Process()
                process.executableURL = URL(fileURLWithPath: path)
                process.arguments = ["auth", "token"]
                let output = Pipe()
                process.standardOutput = output
                process.standardError = Pipe()
                do {
                    try process.run()
                } catch {
                    return nil
                }
                let data = output.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                guard process.terminationStatus == 0 else { return nil }
                let token = String(data: data, encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                return token.isEmpty ? nil : token
            }.value
            if let token { return token }
        }
        return nil
    }

    // MARK: - Update check

    private func checkForUpdates(userInitiated: Bool) async {
        guard !isOperationInProgress else { return }
        isOperationInProgress = true
        canCheckForUpdates = false
        defer {
            isOperationInProgress = false
            canCheckForUpdates = true
        }
        phase = .checking
        refreshAuthSourceIndicator()

        let (token, source) = await resolveAuthToken()
        authSource = source

        let repository = repositorySlug
        let endpoint: String
        switch channel {
        case .stable:
            endpoint = "https://api.github.com/repos/\(repository)/releases/latest"
        case .beta:
            endpoint = "https://api.github.com/repos/\(repository)/releases?per_page=10"
        }
        guard let url = URL(string: endpoint) else {
            phase = .error(L10n.tr("检查更新失败，请稍后重试。"))
            return
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpMethod = "GET"
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        request.setValue("CellDock-Updater/1.0 (macOS)", forHTTPHeaderField: "User-Agent")
        if let token {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw URLError(.badServerResponse)
            }
            if [401, 403, 404].contains(http.statusCode), token == nil {
                // A private repository is indistinguishable from a missing
                // one for anonymous callers; ask for a token or gh CLI.
                if userInitiated {
                    phase = .error(L10n.tr("私有仓库需要配置 GitHub 访问令牌或在本机登录 gh CLI。"))
                    lastCheckedAt = Date()
                } else {
                    phase = .idle
                }
                return
            }
            guard (200..<300).contains(http.statusCode) else {
                throw URLError(.badServerResponse)
            }

            let release: CellDockGitHubRelease
            if channel == .stable {
                release = try JSONDecoder().decode(CellDockGitHubRelease.self, from: data)
            } else {
                let releases = try JSONDecoder().decode([CellDockGitHubRelease].self, from: data)
                guard let candidate = releases.first(where: { !$0.draft }) else {
                    let localVersion = Bundle.main.object(
                        forInfoDictionaryKey: "CFBundleShortVersionString"
                    ) as? String ?? ""
                    phase = .upToDate(version: localVersion)
                    lastCheckedAt = Date()
                    return
                }
                release = candidate
            }

            var manifest: CellDockReleaseManifest?
            if let manifestAsset = release.assets.first(where: { $0.name == "release-manifest.json" }),
               let manifestURL = try? await downloadAsset(manifestAsset, token: token) {
                defer { try? FileManager.default.removeItem(at: manifestURL) }
                if let manifestData = try? Data(contentsOf: manifestURL) {
                    manifest = try? JSONDecoder().decode(CellDockReleaseManifest.self, from: manifestData)
                }
            }

            let localVersion = Bundle.main.object(
                forInfoDictionaryKey: "CFBundleShortVersionString"
            ) as? String ?? ""
            let localBuild = (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String)
                .flatMap { Int($0) }
            let resolvedVersion = release.tagName.hasPrefix("v") || release.tagName.hasPrefix("V")
                ? String(release.tagName.dropFirst())
                : release.tagName

            if CellDockReleaseComparison.isReleaseNewer(
                remoteVersion: release.tagName,
                remoteBuild: manifest?.build,
                localVersion: localVersion,
                localBuild: localBuild
            ) {
                phase = .updateAvailable(AvailableUpdate(
                    release: release,
                    manifest: manifest,
                    resolvedVersion: resolvedVersion,
                    resolvedBuild: manifest?.build
                ))
            } else {
                phase = .upToDate(version: localVersion)
            }
            lastCheckedAt = Date()
        } catch {
            if userInitiated {
                phase = .error(L10n.tr("检查更新失败，请稍后重试。"))
                lastCheckedAt = Date()
            } else {
                phase = .idle
            }
        }
    }

    // MARK: - Asset downloads

    private func makeAssetRequest(_ asset: CellDockGitHubAsset, token: String?) -> URLRequest? {
        // Private-repository assets need the API URL with an octet-stream
        // Accept header; public assets can use the browser download URL.
        let endpoint: String
        var request: URLRequest
        if let token {
            guard let url = URL(string: asset.url) else { return nil }
            endpoint = asset.url
            request = URLRequest(url: url)
            request.setValue("application/octet-stream", forHTTPHeaderField: "Accept")
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        } else {
            endpoint = asset.browserDownloadUrl
            guard let url = URL(string: endpoint) else { return nil }
            request = URLRequest(url: url)
        }
        request.setValue("CellDock-Updater/1.0 (macOS)", forHTTPHeaderField: "User-Agent")
        return request
    }

    private func downloadAsset(
        _ asset: CellDockGitHubAsset,
        token: String?,
        progress: ((Double) -> Void)? = nil
    ) async throws -> URL {
        guard let request = makeAssetRequest(asset, token: token) else {
            throw URLError(.unsupportedURL)
        }
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<URL, Error>) in
            let delegate = GitHubAssetDownloadDelegate(
                targetName: asset.name,
                onProgress: { value in progress?(value) },
                continuation: continuation
            )
            delegate.start(request)
        }
    }

    // MARK: - Download, verify, install

    func downloadAndInstallUpdate() async {
        guard !isOperationInProgress else { return }
        guard case .updateAvailable(let update) = phase else { return }
        guard Bundle.main.bundlePath.hasSuffix(".app") else {
            phase = .error(L10n.tr("请从 .app 应用包运行 CellDock 以安装更新。"))
            return
        }
        let targetApp = Bundle.main.bundleURL
        let parentDirectory = targetApp.deletingLastPathComponent()
        guard FileManager.default.isWritableFile(atPath: parentDirectory.path) else {
            phase = .error(L10n.tr("请从 .app 应用包运行 CellDock 以安装更新。"))
            return
        }

        let zipName = update.manifest?.zipAsset ?? "CellDock-macOS-universal.zip"
        guard let zipAsset = update.release.assets.first(where: { $0.name == zipName })
            ?? update.release.assets.first(where: { $0.name.lowercased().hasSuffix(".zip") }) else {
            phase = .error(L10n.tr("未找到可下载的更新资源。"))
            return
        }

        isOperationInProgress = true
        canCheckForUpdates = false
        defer {
            isOperationInProgress = false
            canCheckForUpdates = true
        }

        let (token, _) = await resolveAuthToken()
        let stagingDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("CellDock-Update-\(UUID().uuidString)")

        do {
            try FileManager.default.createDirectory(at: stagingDirectory, withIntermediateDirectories: true)
            phase = .downloading(progress: 0, target: zipAsset.name)
            let downloadedZIP = try await downloadAsset(zipAsset, token: token) { value in
                Task { @MainActor in
                    if case .downloading = self.phase {
                        self.phase = .downloading(progress: value, target: zipAsset.name)
                    }
                }
            }
            defer { try? FileManager.default.removeItem(at: downloadedZIP) }
            let safeZipName = URL(fileURLWithPath: zipAsset.name).lastPathComponent
            let zipURL = stagingDirectory.appendingPathComponent(
                safeZipName.isEmpty ? "CellDock-macOS-universal.zip" : safeZipName
            )
            try FileManager.default.moveItem(at: downloadedZIP, to: zipURL)

            phase = .verifying
            let zipData = try Data(contentsOf: zipURL)
            let configuredPublicKey = publicEd25519Key?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !configuredPublicKey.isEmpty {
                // SUPublicEDKey is configured: signed release-manifest.json is
                // mandatory; never silently downgrade to unsigned installation.
                guard let manifest = update.manifest else {
                    throw CellDockUpdateVerificationError.ed25519VerificationFailed
                }
                try CellDockReleaseComparison.verifySHA256(data: zipData, expectedHex: manifest.zipSHA256)
                try CellDockReleaseComparison.verifyEd25519(
                    data: zipData,
                    signatureBase64: manifest.zipEd25519Signature,
                    publicKeyBase64: configuredPublicKey
                )
            } else if update.manifest != nil {
                throw CellDockUpdateVerificationError.invalidPublicKey
            } else if let sumsAsset = update.release.assets.first(where: { $0.name == "SHA256SUMS.txt" }) {
                let sumsURL = try await downloadAsset(sumsAsset, token: token)
                defer { try? FileManager.default.removeItem(at: sumsURL) }
                let sumsText = String(data: try Data(contentsOf: sumsURL), encoding: .utf8) ?? ""
                guard let expected = CellDockReleaseComparison.parseSHA256(forAsset: safeZipName, in: sumsText) else {
                    throw CellDockUpdateVerificationError.invalidSHA256Format
                }
                try CellDockReleaseComparison.verifySHA256(data: zipData, expectedHex: expected)
            } else {
                throw CellDockUpdateVerificationError.invalidSHA256Format
            }

            let extractedDirectory = stagingDirectory.appendingPathComponent("extracted")
            try FileManager.default.createDirectory(at: extractedDirectory, withIntermediateDirectories: true)
            try await Self.runTool("/usr/bin/ditto", arguments: ["-x", "-k", zipURL.path, extractedDirectory.path])
            guard let extractedApp = Self.findAppBundle(named: "CellDock.app", in: extractedDirectory) else {
                phase = .error(L10n.tr("更新包校验失败，请重试或从 GitHub Releases 页面下载。"))
                return
            }
            try await Self.runTool("/usr/bin/xattr", arguments: ["-cr", extractedApp.path])
            try await Self.runTool(
                "/usr/bin/codesign",
                arguments: ["--verify", "--deep", "--strict", extractedApp.path]
            )
            guard Bundle(url: extractedApp)?.bundleIdentifier == "app.celldock.mac" else {
                phase = .error(L10n.tr("更新包校验失败，请重试或从 GitHub Releases 页面下载。"))
                return
            }

            phase = .installing
            let scriptURL = stagingDirectory.appendingPathComponent("swap-and-relaunch.zsh")
            let script = """
            #!/bin/zsh
            set -u
            OLD_PID="$1"
            TARGET_APP="$2"
            EXTRACTED_APP="$3"
            STAGING="$4"
            LOG_FILE="${TMPDIR:-/tmp}/celldock-updater.log"
            exec >> "$LOG_FILE" 2>&1
            echo "[$(date -u +%Y-%m-%dT%H:%M:%SZ)] waiting for pid $OLD_PID to exit (target=$TARGET_APP)"
            for _ in {1..600}; do
                kill -0 "$OLD_PID" 2>/dev/null || break
                sleep 0.1
            done
            if kill -0 "$OLD_PID" 2>/dev/null; then
                echo "[$(date -u +%Y-%m-%dT%H:%M:%SZ)] timed out waiting for pid $OLD_PID to exit"
                /bin/rm -rf -- "$STAGING"
                exit 1
            fi
            BACKUP="${TARGET_APP}.previous.$$"
            if ! /bin/mv -f "$TARGET_APP" "$BACKUP"; then
                echo "[$(date -u +%Y-%m-%dT%H:%M:%SZ)] failed to move $TARGET_APP to $BACKUP"
                /usr/bin/open -n "$TARGET_APP"
                /bin/rm -rf -- "$STAGING"
                exit 1
            fi
            if ! /bin/mv -f "$EXTRACTED_APP" "$TARGET_APP"; then
                echo "[$(date -u +%Y-%m-%dT%H:%M:%SZ)] failed to move $EXTRACTED_APP to $TARGET_APP"
                /bin/mv -f "$BACKUP" "$TARGET_APP"
                /usr/bin/open -n "$TARGET_APP"
                /bin/rm -rf -- "$STAGING"
                exit 1
            fi
            /bin/rm -rf -- "$BACKUP"
            /usr/bin/open -n "$TARGET_APP"
            /bin/rm -rf -- "$STAGING"
            echo "[$(date -u +%Y-%m-%dT%H:%M:%SZ)] update swapped and relaunched"
            """
            try script.write(to: scriptURL, atomically: true, encoding: .utf8)
            let swapProcess = Process()
            swapProcess.executableURL = URL(fileURLWithPath: "/bin/zsh")
            swapProcess.arguments = [
                scriptURL.path,
                String(ProcessInfo.processInfo.processIdentifier),
                targetApp.path,
                extractedApp.path,
                stagingDirectory.path
            ]
            swapProcess.standardOutput = FileHandle.nullDevice
            swapProcess.standardError = FileHandle.nullDevice
            try swapProcess.run()
            NSApp.terminate(nil)
        } catch let error as CellDockUpdateVerificationError {
            _ = error
            try? FileManager.default.removeItem(at: stagingDirectory)
            phase = .error(L10n.tr("更新包校验失败，请重试或从 GitHub Releases 页面下载。"))
        } catch {
            try? FileManager.default.removeItem(at: stagingDirectory)
            phase = .error(L10n.tr("下载更新失败，请稍后重试。"))
        }
    }

    func downloadDMGToDownloads() async {
        guard !isOperationInProgress else { return }
        guard case .updateAvailable(let update) = phase else { return }

        isOperationInProgress = true
        canCheckForUpdates = false
        defer {
            isOperationInProgress = false
            canCheckForUpdates = true
        }

        let (token, _) = await resolveAuthToken()
        let dmgName = update.manifest?.dmgAsset ?? "CellDock-macOS-universal.dmg"
        guard let dmgAsset = update.release.assets.first(where: { $0.name == dmgName })
            ?? update.release.assets.first(where: { $0.name.lowercased().hasSuffix(".dmg") }) else {
            phase = .error(L10n.tr("未找到可下载的更新资源。"))
            return
        }
        guard let downloadsDirectory = FileManager.default
            .urls(for: .downloadsDirectory, in: .userDomainMask).first else {
            phase = .error(L10n.tr("下载更新失败，请稍后重试。"))
            return
        }

        // Keep the DMG in ~/Downloads permanently; only pick a unique name
        // when a file with the same name already exists.
        let safeTag = update.release.tagName
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: "..", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let tagSegment = safeTag.isEmpty ? "latest" : safeTag
        var destination = downloadsDirectory
            .appendingPathComponent("CellDock-\(tagSegment)-universal.dmg")
        if FileManager.default.fileExists(atPath: destination.path) {
            let base = "CellDock-\(tagSegment)-universal"
            var counter = 2
            while FileManager.default.fileExists(atPath: destination.path) {
                destination = downloadsDirectory
                    .appendingPathComponent("\(base) \(counter).dmg")
                counter += 1
            }
        }

        do {
            phase = .downloading(progress: 0, target: dmgAsset.name)
            let downloaded = try await downloadAsset(dmgAsset, token: token) { value in
                Task { @MainActor in
                    if case .downloading = self.phase {
                        self.phase = .downloading(progress: value, target: dmgAsset.name)
                    }
                }
            }
            defer { try? FileManager.default.removeItem(at: downloaded) }
            if let sumsAsset = update.release.assets.first(where: { $0.name == "SHA256SUMS.txt" }) {
                let sumsURL = try await downloadAsset(sumsAsset, token: token)
                defer { try? FileManager.default.removeItem(at: sumsURL) }
                let sumsText = String(data: try Data(contentsOf: sumsURL), encoding: .utf8) ?? ""
                guard let expected = CellDockReleaseComparison.parseSHA256(forAsset: dmgAsset.name, in: sumsText) else {
                    throw CellDockUpdateVerificationError.invalidSHA256Format
                }
                try CellDockReleaseComparison.verifySHA256(
                    data: Data(contentsOf: downloaded),
                    expectedHex: expected
                )
            }
            try FileManager.default.moveItem(at: downloaded, to: destination)
            phase = .downloadedDMG(destination)
        } catch let error as CellDockUpdateVerificationError {
            _ = error
            phase = .error(L10n.tr("更新包校验失败，请重试或从 GitHub Releases 页面下载。"))
        } catch {
            phase = .error(L10n.tr("下载更新失败，请稍后重试。"))
        }
    }

    // MARK: - Helpers

    private static func runTool(_ path: String, arguments: [String]) async throws {
        try await Task.detached(priority: .userInitiated) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: path)
            process.arguments = arguments
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else {
                throw UpdaterToolError.toolFailed(path: path, status: process.terminationStatus)
            }
        }.value
    }

    private static func findAppBundle(named name: String, in directory: URL) -> URL? {
        let fileManager = FileManager.default
        guard let enumerator = fileManager.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return nil }
        for case let url as URL in enumerator where url.lastPathComponent == name {
            return url
        }
        return nil
    }
}
