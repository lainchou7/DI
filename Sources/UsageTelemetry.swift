import Foundation

/// Sends one privacy-preserving activity ping per UTC day.
///
/// The identifier is random and app-scoped. It is not derived from the Mac, Apple ID,
/// hardware, music activity, files, or any other user data. The server stores only a
/// SHA-256 digest of it.
@MainActor
final class UsageTelemetry {
    static let shared = UsageTelemetry()

    private struct Payload: Encodable {
        let installationID: String
        let appVersion: String
        let appBuild: String
        let macOSMajor: Int
        let architecture: String
    }

    private static let endpoint = URL(string: "https://di-6g5.pages.dev/api/usage")!
    private static let enabledKey = "DI.anonymousUsageEnabled"
    private static let installationIDKey = "DI.anonymousInstallationID"
    private static let lastReportedDayKey = "DI.anonymousUsageLastReportedDay"
    private static let launchDelayNanoseconds: UInt64 = 15 * 1_000_000_000

    private let defaults: UserDefaults
    private let session: URLSession
    private var reportTask: Task<Void, Never>?

    private init(defaults: UserDefaults = DIAppEnvironment.defaults) {
        self.defaults = defaults
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 12
        configuration.timeoutIntervalForResource = 15
        session = URLSession(configuration: configuration)
    }

    var isEnabled: Bool {
        guard DIAppEnvironment.usageTelemetryEnabled else { return false }
        guard let value = defaults.object(forKey: Self.enabledKey) as? Bool else {
            return true
        }
        return value
    }

    func start() {
        guard DIAppEnvironment.usageTelemetryEnabled else { return }
        scheduleReport(after: Self.launchDelayNanoseconds)
    }

    func stop() {
        reportTask?.cancel()
        reportTask = nil
    }

    func setEnabled(_ enabled: Bool) {
        guard DIAppEnvironment.usageTelemetryEnabled else {
            stop()
            return
        }
        defaults.set(enabled, forKey: Self.enabledKey)
        if enabled {
            scheduleReport(after: 0)
        } else {
            stop()
        }
    }

    private func scheduleReport(after delay: UInt64) {
        guard isEnabled else { return }
        reportTask?.cancel()
        reportTask = Task { [weak self] in
            if delay > 0 {
                try? await Task.sleep(nanoseconds: delay)
            }
            guard !Task.isCancelled, let self else { return }
            await self.reportIfNeeded()
        }
    }

    private func reportIfNeeded() async {
        guard isEnabled else { return }
        let day = Self.utcDay(for: Date())
        guard defaults.string(forKey: Self.lastReportedDayKey) != day else { return }

        let payload = Payload(
            installationID: installationID(),
            appVersion: Bundle.main.object(
                forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown",
            appBuild: Bundle.main.object(
                forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown",
            macOSMajor: ProcessInfo.processInfo.operatingSystemVersion.majorVersion,
            architecture: Self.architecture)

        do {
            var request = URLRequest(url: Self.endpoint)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.setValue("no-store", forHTTPHeaderField: "Cache-Control")
            let encoder = JSONEncoder()
            encoder.keyEncodingStrategy = .convertToSnakeCase
            request.httpBody = try encoder.encode(payload)

            let (_, response) = try await session.data(for: request)
            guard let httpResponse = response as? HTTPURLResponse,
                  (200..<300).contains(httpResponse.statusCode) else {
                return
            }
            defaults.set(day, forKey: Self.lastReportedDayKey)
        } catch {
            // Usage analytics must never interrupt DI or show a user-facing error.
        }
    }

    private func installationID() -> String {
        if let stored = defaults.string(forKey: Self.installationIDKey),
           UUID(uuidString: stored) != nil {
            return stored
        }

        let identifier = UUID().uuidString.lowercased()
        defaults.set(identifier, forKey: Self.installationIDKey)
        return identifier
    }

    private static func utcDay(for date: Date) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }

    private static var architecture: String {
        #if arch(arm64)
        return "arm64"
        #elseif arch(x86_64)
        return "x86_64"
        #else
        return "unknown"
        #endif
    }
}
