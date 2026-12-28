import Foundation

enum SigningMode: String, Sendable, CaseIterable, Identifiable {
    case manualP12
    case xcodeAutomatic

    var id: String { rawValue }
}

/// Persists non-secret user convenience settings only. Passwords are never stored.
struct PreferencesStore: Sendable {
    let suiteName: String?

    init(suiteName: String? = nil) {
        self.suiteName = suiteName
    }

    private var defaults: UserDefaults {
        suiteName.flatMap(UserDefaults.init(suiteName:)) ?? .standard
    }

    private enum Key {
        static let signingMode = "sideloading.signingMode"
        static let selectedIdentitySHA1 = "sideloading.selectedIdentitySHA1"
        static let certificatePath = "sideloading.certificatePath"
        static let bundleIdentifier = "sideloading.bundleIdentifier"
        static let teamID = "sideloading.teamID"
        static let appGroupMappings = "sideloading.appGroupMappings"
        static let omittedCapabilities = "sideloading.omittedCapabilities"
    }

    func loadSigningMode() -> SigningMode? {
        defaults.string(forKey: Key.signingMode).flatMap(SigningMode.init(rawValue:))
    }

    func saveSigningMode(_ mode: SigningMode) {
        defaults.set(mode.rawValue, forKey: Key.signingMode)
    }

    func loadSelectedIdentitySHA1() -> String {
        defaults.string(forKey: Key.selectedIdentitySHA1) ?? ""
    }

    func saveSelectedIdentitySHA1(_ value: String) {
        defaults.set(value, forKey: Key.selectedIdentitySHA1)
    }

    func loadCertificatePath() -> String? {
        defaults.string(forKey: Key.certificatePath)
    }

    func saveCertificatePath(_ path: String?) {
        if let path, !path.isEmpty {
            defaults.set(path, forKey: Key.certificatePath)
        } else {
            defaults.removeObject(forKey: Key.certificatePath)
        }
    }

    func loadBundleIdentifier() -> String {
        defaults.string(forKey: Key.bundleIdentifier) ?? ""
    }

    func saveBundleIdentifier(_ value: String) {
        defaults.set(value, forKey: Key.bundleIdentifier)
    }

    func loadTeamID() -> String {
        defaults.string(forKey: Key.teamID) ?? ""
    }

    func saveTeamID(_ value: String) {
        defaults.set(value, forKey: Key.teamID)
    }

    func loadAppGroupMappings(for ipaBundleID: String) -> [String: String] {
        guard !ipaBundleID.isEmpty,
              let all = defaults.dictionary(forKey: Key.appGroupMappings) as? [String: [String: String]] else {
            return [:]
        }
        return all[ipaBundleID] ?? [:]
    }

    func saveAppGroupMappings(_ mappings: [String: String], for ipaBundleID: String) {
        guard !ipaBundleID.isEmpty else { return }
        var all = (defaults.dictionary(forKey: Key.appGroupMappings) as? [String: [String: String]]) ?? [:]
        let cleaned = mappings.filter { !$0.key.isEmpty && !$0.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        if cleaned.isEmpty {
            all.removeValue(forKey: ipaBundleID)
        } else {
            all[ipaBundleID] = cleaned
        }
        defaults.set(all, forKey: Key.appGroupMappings)
    }

    func loadOmittedCapabilities(for ipaBundleID: String) -> Set<String> {
        guard !ipaBundleID.isEmpty,
              let all = defaults.dictionary(forKey: Key.omittedCapabilities) as? [String: [String]] else {
            return []
        }
        return Set(all[ipaBundleID] ?? [])
    }

    func saveOmittedCapabilities(_ omissions: Set<String>, for ipaBundleID: String) {
        guard !ipaBundleID.isEmpty else { return }
        var all = (defaults.dictionary(forKey: Key.omittedCapabilities) as? [String: [String]]) ?? [:]
        if omissions.isEmpty {
            all.removeValue(forKey: ipaBundleID)
        } else {
            all[ipaBundleID] = omissions.sorted()
        }
        defaults.set(all, forKey: Key.omittedCapabilities)
    }
}
