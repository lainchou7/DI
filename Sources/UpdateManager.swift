import AppKit
import CryptoKit
import Foundation
import Sparkle

/// Owns DI's two update paths:
///
/// 1. Sparkle is the preferred path and performs the signed background download,
///    replacement, and relaunch.
/// 2. A verified DMG download is offered only for operational Sparkle failures.
///
/// DI owns all user-facing update windows. Sparkle is deliberately used through
/// its background API so its standard update window never competes with DI's UI.
@MainActor
final class UpdateManager: NSObject, SPUUpdaterDelegate {
    struct UpdateManifest: Codable, Equatable {
        let version: String
        let build: Int
        let downloadURL: URL
        let releaseNotes: String?
        let releaseHistory: [ReleaseNoteEntry]?
        let mandatory: Bool?
        let sha256: String?
        let fileSize: Int64?
        let architectures: [String]?
        let minimumSystemVersion: String?
        let releaseID: String?
    }

    struct ReleaseNoteEntry: Codable, Equatable {
        let version: String
        let build: Int
        let releaseNotes: String?
    }

    struct PostUpdateAnnouncement: Codable, Equatable {
        let title: String
        let notes: String
        let build: Int
    }

    private enum PersistedUpdateState: String, Codable {
        case downloading
        case ready
        case deferred
    }

    private struct PersistedUpdate: Codable {
        let manifest: UpdateManifest
        let state: PersistedUpdateState
    }

    private enum UpdateActivity: Equatable {
        case idle
        case checking
        case downloading
        case ready
        case retrying
        case deferred
        case failed
    }

    private static let manifestURL = URL(string: "https://di-6g5.pages.dev/update.json")!
    private static let acceptedDownloadHosts = Set([
        "di-6g5.pages.dev",
        "di.lainchou.com",
    ])
    // Keep this key stable so an existing preference survives the UI terminology change.
    private static let automaticUpdatesEnabledKey = "DI.automaticChecksForUpdates"
    private static let pendingUpdateKey = "DI.pendingUpdate"
    private static let automaticInstallPendingKey = "DI.automaticInstallPending"
    private static let postUpdateAnnouncementKey = "DI.postUpdateAnnouncement"
    private static let checkInterval: TimeInterval = 10 * 60
    private static let firstCheckDelay: TimeInterval = 12
    private static let maxSparkleRetries = 2
    private static let sparkleRetryDelays: [TimeInterval] = [5, 30]

    // Sparkle's public error constants are not all imported by the Swift module.
    private static let sparkleNoUpdateCode = 1001
    private static let sparkleRunningFromDiskImageCode = 1003
    private static let sparkleRunningTranslocatedCode = 1005
    private static let sparkleDownloadCode = 2001
    private static let sparkleSignatureCode = 3001
    private static let sparkleValidationCode = 3002
    private static let sparkleAuthenticationCode = 4001
    private static let sparkleDowngradeCode = 4006
    private static let sparkleInstallationCanceledCode = 4007
    private static let sparkleInstallationAuthorizeLaterCode = 4008
    private static let sparkleNotValidUpdateCode = 4009
    private static let sparkleWritePermissionCode = 4012

    private var checkTimer: Timer?
    private var manifestTask: URLSessionDataTask?
    private var retryWorkItem: DispatchWorkItem?
    private var isChecking = false
    private var isPromptVisible = false
    private var pendingUpdate: UpdateManifest?
    private var deferredUpdate: UpdateManifest?
    private var deferredInstallationBlock: (() -> Void)?
    private var deferredNeedsSparkleReattach = false
    private var restoreDownloadOnStart = false
    private var sparkleFallbackPending = false
    private var sparkleFallbackHandled = false
    private var sparkleUpdateUserInitiated = false
    private var automaticInstallConfirmationPending = false
    private var sparkleRetryCount = 0
    private var updateActivity: UpdateActivity = .idle
    private var hasStarted = false

    var automaticUpdatesEnabled: Bool {
        guard DIAppEnvironment.updatesEnabled else { return false }
        guard let value = DIAppEnvironment.defaults.object(
            forKey: Self.automaticUpdatesEnabledKey) as? Bool else {
            return true
        }
        return value
    }

    /// The menu item remains available after a restart, while the Sparkle
    /// installation callback is reattached on demand from its cached update.
    var hasDeferredUpdate: Bool {
        deferredUpdate != nil
            && (deferredInstallationBlock != nil || deferredNeedsSparkleReattach)
    }

    var canStartManualCheck: Bool {
        !isChecking
            && retryWorkItem == nil
            && updateActivity != .downloading
    }

    var manualCheckMenuTitle: String {
        updateActivity == .checking ? "正在检查更新…" : "检查更新…"
    }

    var statusMenuTitle: String? {
        switch updateActivity {
        case .idle, .ready, .deferred:
            return nil
        case .checking:
            return nil
        case .downloading:
            return "正在后台下载更新…"
        case .retrying:
            return "正在重试更新…"
        case .failed:
            return "更新失败，请重新检查"
        }
    }

    /// Sparkle retains its delegates weakly, so this manager must retain the controller.
    /// The property is lazy because the controller's initializer needs `self` as its
    /// delegate after NSObject initialization has completed.
    private lazy var sparkleController = SPUStandardUpdaterController(
        startingUpdater: true,
        updaterDelegate: self,
        userDriverDelegate: nil)

    private var currentVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.1"
    }

    private var currentBuild: Int {
        if let value = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
           let build = Int(value) {
            return build
        }
        return 1
    }

    private var currentArchitecture: String {
        #if arch(arm64)
        return "arm64"
        #else
        return "x86_64"
        #endif
    }

    func start() {
        guard DIAppEnvironment.updatesEnabled else { return }
        guard !hasStarted else { return }
        hasStarted = true

        UsageTelemetry.shared.start()

        restorePendingUpdate()
        _ = sparkleController
        // DI owns the schedule, but Sparkle still owns the actual background download.
        sparkleController.updater.automaticallyDownloadsUpdates = automaticUpdatesEnabled

        if restoreDownloadOnStart {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                self?.resumeRestoredDownload()
            }
        }

        // The preference controls downloading/installing, not discovery. Every user gets
        // the same lightweight manifest check; only opted-in users continue into Sparkle.
        scheduleAutomaticChecks()
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.firstCheckDelay) {
            [weak self] in
            self?.performAutomaticCheck()
        }
    }

    func setAutomaticUpdatesEnabled(_ enabled: Bool) {
        guard DIAppEnvironment.updatesEnabled else { return }
        let wasEnabled = automaticUpdatesEnabled
        DIAppEnvironment.defaults.set(enabled, forKey: Self.automaticUpdatesEnabledKey)

        // This controls future automatic downloads. A ready/deferred update is not
        // discarded when the user turns the preference off.
        sparkleController.updater.automaticallyDownloadsUpdates = enabled

        // Use the same discovery schedule in both modes. The installer callback checks
        // the current preference before it offers or starts installation.
        scheduleAutomaticChecks()
        if hasStarted && !wasEnabled {
            performAutomaticCheck()
        }
    }

    func stop() {
        UsageTelemetry.shared.stop()
        checkTimer?.invalidate()
        checkTimer = nil
        manifestTask?.cancel()
        manifestTask = nil
        retryWorkItem?.cancel()
        retryWorkItem = nil
        hasStarted = false
    }

    func takePostUpdateAnnouncement() -> PostUpdateAnnouncement? {
        guard let data = DIAppEnvironment.defaults.data(
            forKey: Self.postUpdateAnnouncementKey) else {
            return nil
        }
        DIAppEnvironment.defaults.removeObject(forKey: Self.postUpdateAnnouncementKey)
        guard let announcement = try? JSONDecoder().decode(
            PostUpdateAnnouncement.self, from: data),
              announcement.build == currentBuild else {
            return nil
        }
        return announcement
    }

    func installDeferredUpdate() {
        guard let update = deferredUpdate, !isPromptVisible else { return }

        if let installationBlock = deferredInstallationBlock {
            if presentInstallationConfirmation(for: update) {
                clearDeferredState()
                installationBlock()
            }
            return
        }

        // The app was relaunched after Sparkle downloaded the update. The closure
        // cannot be persisted, so ask Sparkle to resume its cached update session;
        // willInstallUpdateOnQuit will provide a fresh installation block.
        deferredNeedsSparkleReattach = false
        beginSparkleSession(for: update, userInitiated: true)
    }

    func shouldAllowApplicationTermination() -> Bool {
        guard deferredUpdate != nil else { return true }

        // Complete this termination request first. The installer will ask AppKit to
        // quit again once it owns the handoff.
        DispatchQueue.main.async { [weak self] in self?.installDeferredUpdate() }
        return false
    }

    func checkForUpdates(userInitiated: Bool) {
        guard canStartManualCheck else { return }

        if hasDeferredUpdate {
            if userInitiated { installDeferredUpdate() }
            return
        }

        isChecking = true
        updateActivity = .checking

        var request = URLRequest(url: Self.manifestURL)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 20
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        request.setValue("no-cache", forHTTPHeaderField: "Pragma")

        manifestTask = URLSession.shared.dataTask(with: request) { [weak self] data, response, error in
            let result: Result<UpdateManifest?, Error>
            if let error {
                result = .failure(error)
            } else if let httpResponse = response as? HTTPURLResponse,
                      !(200..<300).contains(httpResponse.statusCode) {
                result = .failure(UpdateError.httpStatus(httpResponse.statusCode))
            } else if let data {
                do {
                    let manifest = try JSONDecoder().decode(UpdateManifest.self, from: data)
                    result = .success(manifest)
                } catch {
                    result = .failure(error)
                }
            } else {
                result = .failure(UpdateError.emptyResponse)
            }

            DispatchQueue.main.async {
                self?.manifestTask = nil
                self?.finishManifestCheck(result, userInitiated: userInitiated)
            }
        }
        manifestTask?.resume()
    }

    private func scheduleAutomaticChecks() {
        checkTimer?.invalidate()
        checkTimer = Timer.scheduledTimer(
            withTimeInterval: Self.checkInterval,
            repeats: true
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.performAutomaticCheck()
            }
        }
    }

    private func performAutomaticCheck() {
        checkForUpdates(userInitiated: false)
    }

    private func finishManifestCheck(
        _ result: Result<UpdateManifest?, Error>,
        userInitiated: Bool
    ) {
        isChecking = false

        switch result {
        case .failure(let error):
            updateActivity = .idle
            if userInitiated {
                showAlert(
                    title: "检查更新失败",
                    message: "暂时无法取得 DI 的版本信息。\n\(error.localizedDescription)")
            }
        case .success(let manifest):
            guard let manifest else {
                updateActivity = .idle
                if userInitiated {
                    showAlert(
                        title: "DI 已是最新版本",
                        message: "当前版本为 DI \(currentVersion)。")
                }
                return
            }

            guard isNewer(manifest) else {
                updateActivity = .idle
                if userInitiated {
                    showAlert(
                        title: "DI 已是最新版本",
                        message: "当前版本为 DI \(currentVersion)。")
                }
                return
            }

            guard isAllowedDownloadURL(manifest.downloadURL) else {
                updateActivity = .failed
                if userInitiated {
                    showAlert(
                        title: "更新信息无效",
                        message: "DI 收到了不受信任的下载地址，已停止更新。")
                }
                return
            }

            guard isCompatible(manifest) else {
                updateActivity = .failed
                if userInitiated {
                    showAlert(
                        title: "当前设备不支持此版本",
                        message: "DI 公开测试版仅支持 Apple 芯片与 macOS 15 或更高版本。")
                }
                return
            }

            pendingUpdate = manifest
            if userInitiated {
                presentUpdatePrompt(for: manifest)
            } else if automaticUpdatesEnabled {
                beginSparkleSession(for: manifest, userInitiated: false)
            } else {
                // Discovery still happens with automatic updates disabled, but no
                // Sparkle download or installation is started until the user manually
                // checks and confirms the update.
                updateActivity = .idle
            }
        }
    }

    private func isNewer(_ manifest: UpdateManifest) -> Bool {
        manifest.build > currentBuild
    }

    private func isCompatible(_ manifest: UpdateManifest) -> Bool {
        if let architectures = manifest.architectures,
           !architectures.isEmpty,
           !architectures.contains(currentArchitecture) {
            return false
        }
        if let minimumSystemVersion = manifest.minimumSystemVersion {
            return isCurrentSystemAtLeast(minimumSystemVersion)
        }
        return true
    }

    private func isCurrentSystemAtLeast(_ required: String) -> Bool {
        let requiredParts = required.split(separator: ".").compactMap { Int($0) }
        guard !requiredParts.isEmpty else { return false }

        let current = ProcessInfo.processInfo.operatingSystemVersion
        let currentParts = [current.majorVersion, current.minorVersion, current.patchVersion]
        for index in 0..<max(requiredParts.count, currentParts.count) {
            let requiredPart = index < requiredParts.count ? requiredParts[index] : 0
            let currentPart = index < currentParts.count ? currentParts[index] : 0
            if currentPart != requiredPart {
                return currentPart > requiredPart
            }
        }
        return true
    }

    private func isAllowedDownloadURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased() else {
            return false
        }
        return Self.acceptedDownloadHosts.contains(host)
    }

    private func presentUpdatePrompt(for update: UpdateManifest) {
        guard !isPromptVisible else { return }
        isPromptVisible = true
        defer { isPromptVisible = false }

        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "\(updateRangeLabel(for: update)) 有新版本"
        var message = versionTransitionMessage(for: update)
        let releaseNotes = releaseNotes(for: update)
        if !releaseNotes.isEmpty {
            message += "\n\n更新内容：\n\(releaseNotes)"
        }
        alert.informativeText = message
        alert.addButton(withTitle: "立即更新")
        alert.addButton(withTitle: update.mandatory == true ? "退出" : "稍后")

        NSApp.activate(ignoringOtherApps: true)
        let response = alert.runModal()
        switch response {
        case .alertFirstButtonReturn:
            beginSparkleSession(for: update, userInitiated: true)
        default:
            // The manifest request has already finished. Choosing "Later" must not
            // leave the menu presenting a network check that is no longer running.
            updateActivity = .idle
            if update.mandatory == true {
                NSApp.terminate(nil)
            } else {
                pendingUpdate = nil
            }
        }
    }

    private func beginSparkleSession(for update: UpdateManifest, userInitiated: Bool) {
        pendingUpdate = update
        deferredUpdate = nil
        deferredInstallationBlock = nil
        deferredNeedsSparkleReattach = false
        if userInitiated || !automaticUpdatesEnabled {
            DIAppEnvironment.defaults.removeObject(forKey: Self.automaticInstallPendingKey)
        } else {
            DIAppEnvironment.defaults.set(true, forKey: Self.automaticInstallPendingKey)
        }
        sparkleFallbackPending = true
        sparkleFallbackHandled = false
        sparkleUpdateUserInitiated = userInitiated
        automaticInstallConfirmationPending = true
        sparkleRetryCount = 0
        retryWorkItem?.cancel()
        retryWorkItem = nil
        updateActivity = .downloading
        persistPendingUpdate(update, state: .downloading)

        guard !sparkleController.updater.sessionInProgress else {
            // A background Sparkle session is already downloading this update. The
            // existing delegate callbacks will continue the same state machine.
            return
        }

        guard sparkleController.updater.canCheckForUpdates else {
            offerDMGFallback(for: update, reason: "Sparkle 当前不可用。")
            return
        }

        // Both automatic and manual actions use the same silent Sparkle path.
        sparkleController.updater.automaticallyDownloadsUpdates = true
        sparkleController.updater.checkForUpdatesInBackground()
    }

    private func resumeRestoredDownload() {
        guard restoreDownloadOnStart,
              let update = pendingUpdate,
              isNewer(update) else {
            restoreDownloadOnStart = false
            return
        }
        restoreDownloadOnStart = false
        let wasAutomatic = DIAppEnvironment.defaults.bool(forKey: Self.automaticInstallPendingKey)
        beginSparkleSession(for: update, userInitiated: !wasAutomatic)
    }

    private func offerDMGFallback(for update: UpdateManifest, reason: String) {
        guard !sparkleFallbackHandled else { return }
        sparkleFallbackHandled = true
        sparkleFallbackPending = false
        updateActivity = .failed

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "自动更新失败"
        alert.informativeText = "\(reason)可以下载经过 SHA-256 校验的 DMG；下载完成后打开它，把 DI 拖入“应用程序”替换旧版。"
        alert.addButton(withTitle: "下载更新")
        alert.addButton(withTitle: "稍后")
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn {
            downloadDMG(for: update)
        }
    }

    private func handleSparkleFailure(_ error: Error) {
        guard sparkleFallbackPending,
              let update = pendingUpdate else {
            return
        }

        if isSparkleCancellation(error) {
            restoreDeferredAfterSparkleCancellation(update)
            return
        }

        if isNoUpdate(error) {
            sparkleFallbackPending = false
            updateActivity = .idle
            if sparkleUpdateUserInitiated {
                showAlert(
                    title: "更新信息暂未同步",
                    message: "DI 已发现新版本，但 Sparkle 的签名更新源暂时没有对应安装包。请稍后再试。")
            }
            return
        }

        if isSecurityFailure(error) {
            sparkleFallbackPending = false
            updateActivity = .failed
            clearDeferredState()
            showAlert(
                title: "更新包校验失败",
                message: "为安全起见，DI 没有打开未经 Sparkle 校验的 DMG。请稍后重试或联系维护者。")
            return
        }

        if isRunningFromDiskImage(error) {
            sparkleFallbackPending = false
            updateActivity = .failed
            showAlert(
                title: "请先将 DI 移入应用程序",
                message: "当前 DI 正从 DMG 或临时位置运行。请先把 DI 拖入“应用程序”，再重新打开并更新。")
            return
        }

        if isTransientFailure(error), scheduleSparkleRetryIfPossible() {
            return
        }

        if isOperationalFallbackFailure(error) {
            offerDMGFallback(for: update, reason: error.localizedDescription)
        } else {
            sparkleFallbackPending = false
            updateActivity = .failed
            showAlert(title: "更新失败", message: error.localizedDescription)
        }
    }

    private func restoreDeferredAfterSparkleCancellation(_ update: UpdateManifest) {
        sparkleFallbackPending = false
        automaticInstallConfirmationPending = false
        updateActivity = .deferred
        deferredUpdate = update
        deferredInstallationBlock = nil
        deferredNeedsSparkleReattach = true
        persistPendingUpdate(update, state: .deferred)
    }

    private func scheduleSparkleRetryIfPossible() -> Bool {
        guard sparkleRetryCount < Self.maxSparkleRetries,
              retryWorkItem == nil else {
            return false
        }

        let delay = Self.sparkleRetryDelays[sparkleRetryCount]
        sparkleRetryCount += 1
        updateActivity = .retrying
        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.retryWorkItem = nil
            guard self.sparkleFallbackPending else { return }
            self.updateActivity = .downloading
            self.sparkleController.updater.automaticallyDownloadsUpdates = true
            self.sparkleController.updater.checkForUpdatesInBackground()
        }
        retryWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: workItem)
        return true
    }

    private func isNoUpdate(_ error: Error) -> Bool {
        (error as NSError).code == Self.sparkleNoUpdateCode
    }

    private func isSparkleCancellation(_ error: Error) -> Bool {
        let nsError = error as NSError
        if nsError.code == Self.sparkleInstallationCanceledCode
            || nsError.code == Self.sparkleInstallationAuthorizeLaterCode {
            return true
        }
        let description = nsError.localizedDescription.lowercased()
        return description.contains("cancel") || description.contains("取消")
    }

    private func isSecurityFailure(_ error: Error) -> Bool {
        let code = (error as NSError).code
        return code == Self.sparkleSignatureCode
            || code == Self.sparkleValidationCode
            || code == Self.sparkleDowngradeCode
            || code == Self.sparkleNotValidUpdateCode
    }

    private func isRunningFromDiskImage(_ error: Error) -> Bool {
        let code = (error as NSError).code
        return code == Self.sparkleRunningFromDiskImageCode
            || code == Self.sparkleRunningTranslocatedCode
    }

    private func isTransientFailure(_ error: Error) -> Bool {
        let nsError = error as NSError
        return nsError.domain == NSURLErrorDomain
            || nsError.code == Self.sparkleDownloadCode
    }

    private func isOperationalFallbackFailure(_ error: Error) -> Bool {
        let code = (error as NSError).code
        return code == Self.sparkleAuthenticationCode
            || code == Self.sparkleWritePermissionCode
            || (code >= 4000 && code < 4013)
    }

    private func downloadDMG(for update: UpdateManifest) {
        guard isAllowedDownloadURL(update.downloadURL) else {
            showAlert(title: "下载地址无效", message: "DI 没有接受这个更新地址。")
            return
        }

        guard let expectedHash = update.sha256?.lowercased(),
              expectedHash.count == 64,
              expectedHash.allSatisfy({ $0.isHexDigit }) else {
            showAlert(
                title: "无法校验更新包",
                message: "这个版本没有提供有效的 SHA-256 校验值，DI 不会打开它。")
            return
        }

        var request = URLRequest(url: update.downloadURL)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 120
        request.setValue("application/octet-stream", forHTTPHeaderField: "Accept")
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        updateActivity = .downloading

        URLSession.shared.downloadTask(with: request) { [weak self] temporaryURL, response, error in
            if let error {
                DispatchQueue.main.async {
                    self?.updateActivity = .failed
                    self?.showAlert(title: "下载更新失败", message: error.localizedDescription)
                }
                return
            }
            guard let temporaryURL,
                  let httpResponse = response as? HTTPURLResponse,
                  (200..<300).contains(httpResponse.statusCode) else {
                DispatchQueue.main.async {
                    self?.updateActivity = .failed
                    self?.showAlert(title: "下载更新失败", message: "服务器没有返回有效的 DMG 文件。")
                }
                return
            }

            do {
                let attributes = try FileManager.default.attributesOfItem(atPath: temporaryURL.path)
                let actualSize = (attributes[.size] as? NSNumber)?.int64Value
                if let expectedSize = update.fileSize, actualSize != expectedSize {
                    throw UpdateError.checksumMismatch
                }

                let data = try Data(contentsOf: temporaryURL, options: .mappedIfSafe)
                let actualHash = SHA256.hash(data: data)
                    .map { String(format: "%02x", $0) }
                    .joined()
                guard actualHash.caseInsensitiveCompare(expectedHash) == .orderedSame else {
                    throw UpdateError.checksumMismatch
                }

                let downloadsDirectory = FileManager.default.urls(
                    for: .downloadsDirectory,
                    in: .userDomainMask).first
                    ?? FileManager.default.temporaryDirectory
                try FileManager.default.createDirectory(
                    at: downloadsDirectory,
                    withIntermediateDirectories: true)
                let destination = makeUniqueDMGURL(
                    in: downloadsDirectory,
                    version: update.version,
                    build: update.build)
                try FileManager.default.moveItem(at: temporaryURL, to: destination)
                DispatchQueue.main.async {
                    self?.updateActivity = .idle
                    NSWorkspace.shared.open(destination)
                }
            } catch {
                try? FileManager.default.removeItem(at: temporaryURL)
                DispatchQueue.main.async {
                    self?.updateActivity = .failed
                    let message = error is UpdateError && (error as? UpdateError) == .checksumMismatch
                        ? "DMG 校验失败，文件可能不完整或已被替换。"
                        : error.localizedDescription
                    self?.showAlert(title: "更新包校验失败", message: message)
                }
            }
        }.resume()
    }

    private func showAlert(title: String, message: String) {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: "好")
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    private func presentInstallationConfirmation(
        for update: UpdateManifest,
        fallbackItem: SUAppcastItem? = nil
    ) -> Bool {
        guard !isPromptVisible else { return false }
        isPromptVisible = true
        defer { isPromptVisible = false }

        let range = updateRangeLabel(for: update)
        let notes = releaseNotes(for: update)

        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "\(range) 已准备好更新"
        alert.informativeText = "\(range) 已在后台下载完成。\n\n更新内容：\n\(notes)\n\n现在安装并重启 DI 吗？"
        alert.addButton(withTitle: "现在安装并重启")
        alert.addButton(withTitle: "稍后")

        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal() == .alertFirstButtonReturn
    }

    private func restorePendingUpdate() {
        guard let data = DIAppEnvironment.defaults.data(forKey: Self.pendingUpdateKey),
              let persisted = try? JSONDecoder().decode(PersistedUpdate.self, from: data),
              isNewer(persisted.manifest) else {
            DIAppEnvironment.defaults.removeObject(forKey: Self.pendingUpdateKey)
            DIAppEnvironment.defaults.removeObject(forKey: Self.automaticInstallPendingKey)
            return
        }

        pendingUpdate = persisted.manifest
        let wasAutomatic = DIAppEnvironment.defaults.bool(forKey: Self.automaticInstallPendingKey)
        let shouldInstallAutomatically = automaticUpdatesEnabled && wasAutomatic
        switch persisted.state {
        case .downloading where !wasAutomatic || shouldInstallAutomatically, .ready where shouldInstallAutomatically:
            updateActivity = .downloading
            restoreDownloadOnStart = true
        case .downloading, .ready, .deferred:
            deferredUpdate = persisted.manifest
            deferredNeedsSparkleReattach = true
            updateActivity = .deferred
        }
    }

    private func updateRangeLabel(for update: UpdateManifest) -> String {
        let fromVersion = currentVersion.trimmingCharacters(in: .whitespacesAndNewlines)
        let toVersion = update.version.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !toVersion.isEmpty else { return "DI" }
        guard !fromVersion.isEmpty, fromVersion != toVersion else {
            return "DI \(toVersion)"
        }
        return "DI \(fromVersion)-\(toVersion)"
    }

    private func versionTransitionMessage(for update: UpdateManifest) -> String {
        let fromVersion = currentVersion.trimmingCharacters(in: .whitespacesAndNewlines)
        let toVersion = update.version.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !toVersion.isEmpty else { return "将安装最新版本的 DI。" }
        guard !fromVersion.isEmpty, fromVersion != toVersion else {
            return "将更新到 DI \(toVersion)。"
        }
        return "将从 DI \(fromVersion) 更新到 DI \(toVersion)。"
    }

    private func releaseNotes(for update: UpdateManifest) -> String {
        var entriesByBuild: [Int: ReleaseNoteEntry] = [:]
        for entry in update.releaseHistory ?? [] {
            entriesByBuild[entry.build] = entry
        }

        let currentEntry = ReleaseNoteEntry(
            version: update.version,
            build: update.build,
            releaseNotes: update.releaseNotes)
        let existingNotes = entriesByBuild[update.build]?.releaseNotes?.trimmingCharacters(
            in: .whitespacesAndNewlines)
        if existingNotes?.isEmpty != false {
            entriesByBuild[update.build] = currentEntry
        }

        let notes = entriesByBuild.values
            .filter { $0.build > currentBuild && $0.build <= update.build }
            .sorted { $0.build < $1.build }
            .compactMap { entry -> String? in
                guard let notes = entry.releaseNotes?.trimmingCharacters(
                    in: .whitespacesAndNewlines),
                      !notes.isEmpty else {
                    return nil
                }
                let version = entry.version.trimmingCharacters(in: .whitespacesAndNewlines)
                return version.isEmpty ? notes : "\(version)\n\(notes)"
            }
            .joined(separator: "\n\n")

        return notes.nonEmpty ?? "本次更新包含稳定性改进。"
    }

    private func persistPendingUpdate(_ update: UpdateManifest, state: PersistedUpdateState) {
        let persisted = PersistedUpdate(manifest: update, state: state)
        guard let data = try? JSONEncoder().encode(persisted) else { return }
        DIAppEnvironment.defaults.set(data, forKey: Self.pendingUpdateKey)
    }

    private func persistPostUpdateAnnouncement(for update: UpdateManifest) {
        let announcement = PostUpdateAnnouncement(
            title: "\(updateRangeLabel(for: update)) 已更新",
            notes: releaseNotes(for: update),
            build: update.build)
        guard let data = try? JSONEncoder().encode(announcement) else { return }
        DIAppEnvironment.defaults.set(data, forKey: Self.postUpdateAnnouncementKey)
    }

    private func clearDeferredState() {
        deferredUpdate = nil
        deferredInstallationBlock = nil
        deferredNeedsSparkleReattach = false
        DIAppEnvironment.defaults.removeObject(forKey: Self.pendingUpdateKey)
        DIAppEnvironment.defaults.removeObject(forKey: Self.automaticInstallPendingKey)
    }

    // MARK: - SPUUpdaterDelegate

    func updater(_ updater: SPUUpdater, failedToDownloadUpdate item: SUAppcastItem, error: Error) {
        handleSparkleFailure(error)
    }

    func updaterDidNotFindUpdate(_ updater: SPUUpdater, error: Error) {
        handleSparkleFailure(error)
    }

    func updater(_ updater: SPUUpdater, didAbortWithError error: Error) {
        handleSparkleFailure(error)
    }

    func updater(
        _ updater: SPUUpdater,
        didFinishUpdateCycleFor updateCheck: SPUUpdateCheck,
        error: Error?
    ) {
        if let error {
            handleSparkleFailure(error)
        } else if deferredUpdate == nil {
            sparkleFallbackPending = false
            if updateActivity == .checking || updateActivity == .downloading {
                updateActivity = .idle
            }
        }
    }

    func updaterShouldRelaunchApplication(_ updater: SPUUpdater) -> Bool {
        true
    }

    func updater(
        _ updater: SPUUpdater,
        willInstallUpdateOnQuit item: SUAppcastItem,
        immediateInstallationBlock: @escaping () -> Void
    ) -> Bool {
        guard automaticInstallConfirmationPending else {
            return false
        }

        automaticInstallConfirmationPending = false
        let update = pendingUpdate ?? manifest(from: item)
        guard let update else { return false }
        pendingUpdate = update
        updateActivity = .ready
        persistPendingUpdate(update, state: .ready)

        if !sparkleUpdateUserInitiated && automaticUpdatesEnabled {
            // Sparkle has validated and staged the update. Start installation after
            // returning true so Sparkle can finish registering its install handler.
            persistPostUpdateAnnouncement(for: update)
            clearDeferredState()
            DispatchQueue.main.async { immediateInstallationBlock() }
            return true
        }

        if sparkleUpdateUserInitiated, presentInstallationConfirmation(for: update, fallbackItem: item) {
            clearDeferredState()
            DispatchQueue.main.async { immediateInstallationBlock() }
        } else {
            deferredUpdate = update
            deferredInstallationBlock = immediateInstallationBlock
            deferredNeedsSparkleReattach = false
            updateActivity = .deferred
            persistPendingUpdate(update, state: .deferred)
        }

        return true
    }

    private func manifest(from item: SUAppcastItem) -> UpdateManifest? {
        guard let fileURL = item.fileURL,
              let build = Int(item.versionString) else {
            return nil
        }

        let fileSize = item.contentLength > 0 ? Int64(item.contentLength) : nil
        let architectures = item.hardwareRequirements.contains("arm64") ? ["arm64"] : nil
        return UpdateManifest(
            version: item.displayVersionString,
            build: build,
            downloadURL: fileURL,
            releaseNotes: item.itemDescription,
            releaseHistory: nil,
            mandatory: item.isCriticalUpdate,
            sha256: nil,
            fileSize: fileSize,
            architectures: architectures,
            minimumSystemVersion: item.minimumSystemVersion,
            releaseID: nil)
    }
}

private extension String {
    var nonEmpty: String? {
        isEmpty ? nil : self
    }
}

private enum UpdateError: LocalizedError, Equatable {
    case emptyResponse
    case httpStatus(Int)
    case checksumMismatch

    var errorDescription: String? {
        switch self {
        case .emptyResponse:
            return "服务器返回了空响应。"
        case .httpStatus(let status):
            return "服务器返回 HTTP \(status)。"
        case .checksumMismatch:
            return "下载文件的 SHA-256 校验值不匹配。"
        }
    }
}

private func makeUniqueDMGURL(in directory: URL, version: String, build: Int) -> URL {
    let baseName = "DI-\(version)-b\(build)-macos"
    var candidate = directory.appendingPathComponent("\(baseName).dmg")
    var suffix = 2
    while FileManager.default.fileExists(atPath: candidate.path) {
        candidate = directory.appendingPathComponent("\(baseName)-\(suffix).dmg")
        suffix += 1
    }
    return candidate
}
