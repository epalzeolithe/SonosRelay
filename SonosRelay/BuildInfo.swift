import Foundation

/// Version et numéro de build lus dans l'Info.plist (écrits par Scripts/build-number.sh).
enum BuildInfo {
    private static let info = Bundle.main.infoDictionary ?? [:]

    static var version: String { info["CFBundleShortVersionString"] as? String ?? "?" }
    static var build: String { info["CFBundleVersion"] as? String ?? "?" }

    static var date: Date? {
        guard let s = info["SonosRelayBuildDate"] as? String else { return nil }
        return ISO8601DateFormatter().date(from: s)
    }

    static var summary: String { "Version \(version) · build \(build)" }
}
