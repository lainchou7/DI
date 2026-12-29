import Foundation

/// Runtime product boundaries supplied by the generated Info.plist.
///
/// Development mode uses the same signed App identity as the user mode while keeping its
/// preferences, menu-bar position and diagnostic files in a separate suite.
enum DIAppEnvironment {
    static let bundleIdentifier = "com.lainchou.di"

    static var isDevelopment: Bool {
        (Bundle.main.object(forInfoDictionaryKey: "DIAppFlavor") as? String) == "development"
            || CommandLine.arguments.contains("--dev")
    }

    static var displayName: String {
        isDevelopment ? "DI Dev" : (Bundle.main.object(
            forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "DI")
    }

    static var defaults: UserDefaults {
        if isDevelopment, let suite = UserDefaults(suiteName: "com.lainchou.di.development") {
            return suite
        }
        return .standard
    }

    static var updatesEnabled: Bool {
        guard !isDevelopment else { return false }
        return flag("DIUpdatesEnabled", default: false)
    }

    static var usageTelemetryEnabled: Bool {
        guard !isDevelopment else { return false }
        return flag("DIUsageTelemetryEnabled", default: false)
    }

    static var launchAtLoginEnabled: Bool {
        guard !isDevelopment else { return false }
        return flag("DILaunchAtLoginEnabled", default: false)
    }

    static var statusItemAutosaveName: String {
        isDevelopment ? "DIDevStatusItem" : "DIStatusItem"
    }

    private static var diagnosticDirectory: URL {
        FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Logs/DI", isDirectory: true)
    }

    static func diagnosticURL(_ component: String) -> URL {
        let prefix = isDevelopment ? "di-dev" : "di"
        return diagnosticDirectory.appendingPathComponent("\(prefix)-\(component).log")
    }

    /// Opens a development-only diagnostic file with user-private permissions.
    /// Ordinary user builds never create diagnostic files through this path.
    static func openDiagnosticLog(_ component: String) -> FileHandle? {
        guard isDevelopment else { return nil }
        let directory = diagnosticDirectory
        let url = diagnosticURL(component)
        do {
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true)
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o700], ofItemAtPath: directory.path)
            if !FileManager.default.fileExists(atPath: url.path) {
                FileManager.default.createFile(
                    atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
            }
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o600], ofItemAtPath: url.path)
            let handle = try FileHandle(forWritingTo: url)
            handle.seekToEndOfFile()
            return handle
        } catch {
            return nil
        }
    }

    private static func flag(_ key: String, default defaultValue: Bool) -> Bool {
        guard let value = Bundle.main.object(forInfoDictionaryKey: key) else {
            return defaultValue
        }
        if let bool = value as? Bool { return bool }
        if let number = value as? NSNumber { return number.boolValue }
        return defaultValue
    }
}
