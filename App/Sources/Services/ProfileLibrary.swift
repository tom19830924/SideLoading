import Foundation
import ResignKit

struct ProfileSummary: Sendable, Equatable {
    let url: URL
    let name: String
    let team: String
    let prefix: String
    let pattern: String
    let expiry: Date
    let creationDate: Date
    let appGroups: [String]
    let provisionsAllDevices: Bool
    let devices: Set<String>
    let certificateFingerprints: Set<String>
    let grants: [String: PlistValue]

    func remainingDays(from now: Date = Date()) -> Int {
        Int(floor(expiry.timeIntervalSince(now) / 86_400))
    }

    func isExpired(at now: Date = Date()) -> Bool {
        expiry <= now
    }
}

struct ProfileMatchResult: Sendable, Equatable {
    let mainProfile: ProfileSummary?
    let extensionProfiles: [String: ProfileSummary]
    let resolvedRootBundleID: String?
    let sharedAppGroups: [String]
    let missingExtensions: [String]
    let certificateMismatch: Bool
    let teamID: String?
}

enum ProfileLibrary {
    static var defaultDirectories: [URL] {
        let library = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library")
        return [
            library.appendingPathComponent("Developer/Xcode/UserData/Provisioning Profiles"),
            library.appendingPathComponent("MobileDevice/Provisioning Profiles"),
        ]
    }

    /// Loads all readable `.mobileprovision` files from Xcode's provisioning profile directories.
    static func load(from directories: [URL] = defaultDirectories) -> [ProfileSummary] {
        var summaries: [ProfileSummary] = []
        var seenPaths = Set<String>()
        for directory in directories {
            guard let items = try? FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: nil
            ) else { continue }
            for url in items where url.pathExtension.lowercased() == "mobileprovision" {
                let resolved = url.resolvingSymlinksInPath().standardizedFileURL.path
                guard seenPaths.insert(resolved).inserted else { continue }
                guard let decoded = try? ProvisioningProfile.read(url),
                      let summary = summary(from: decoded) else { continue }
                summaries.append(summary)
            }
        }
        return summaries
    }

    static func summary(from profile: ProvisioningProfile) -> ProfileSummary? {
        guard let expiry = profile.expiry else { return nil }
        let creation: Date
        if case .date(let created)? = profile.values["CreationDate"] {
            creation = created
        } else {
            creation = .distantPast
        }
        let name = profile.values["Name"]?.string ?? profile.url.deletingPathExtension().lastPathComponent
        let groups = profile.grants[Entitlements.appGroups]?.strings ?? []
        let allDevices = profile.values["ProvisionsAllDevices"]?.isTruthy ?? false
        let devices = Set(profile.values["ProvisionedDevices"]?.strings ?? [])
        return ProfileSummary(
            url: profile.url,
            name: name,
            team: profile.team,
            prefix: profile.prefix,
            pattern: profile.pattern,
            expiry: expiry,
            creationDate: creation,
            appGroups: groups,
            provisionsAllDevices: allDevices,
            devices: devices,
            certificateFingerprints: profile.certificateFingerprints,
            grants: profile.grants
        )
    }

    static func match(
        profiles: [ProfileSummary],
        ipaRootBundleID: String,
        extensionBundleIDs: [String],
        preferredRootBundleID: String? = nil,
        teamID: String? = nil,
        certificateFingerprints: Set<String>? = nil,
        deviceUDID: String? = nil,
        now: Date = Date()
    ) -> ProfileMatchResult {
        let normalizedCerts = certificateFingerprints.map { Set($0.map { $0.uppercased() }) }
        let eligible = profiles.filter { profile in
            guard profile.expiry > now else { return false }
            if let teamID, !teamID.isEmpty, profile.team != teamID { return false }
            if let deviceUDID, !deviceUDID.isEmpty,
               !profile.provisionsAllDevices,
               !profile.devices.contains(deviceUDID) {
                return false
            }
            return true
        }

        let trimmedPreferred = preferredRootBundleID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !trimmedPreferred.isEmpty {
            return matchForRoot(
                trimmedPreferred,
                eligible: eligible,
                ipaRootBundleID: ipaRootBundleID,
                extensionBundleIDs: extensionBundleIDs,
                certificateFingerprints: normalizedCerts
            )
        }

        // Infer the best root bundle ID by trying every non-wildcard profile pattern
        // plus the original IPA root (for wildcard profiles).
        var candidateRoots: [String] = []
        var seenRoots = Set<String>()
        for profile in eligible where !profile.pattern.contains("*") {
            if seenRoots.insert(profile.pattern).inserted {
                candidateRoots.append(profile.pattern)
            }
        }
        if seenRoots.insert(ipaRootBundleID).inserted {
            candidateRoots.append(ipaRootBundleID)
        }

        var bestResult: ProfileMatchResult?
        var bestScore: (Int, Int, Int, TimeInterval, TimeInterval)?
        for root in candidateRoots {
            let result = matchForRoot(
                root,
                eligible: eligible,
                ipaRootBundleID: ipaRootBundleID,
                extensionBundleIDs: extensionBundleIDs,
                certificateFingerprints: normalizedCerts
            )
            guard let main = result.mainProfile else { continue }
            let score = (
                result.extensionProfiles.count,
                main.pattern.contains("*") ? 0 : 1,
                result.certificateMismatch ? 0 : 1,
                main.creationDate.timeIntervalSince1970,
                main.expiry.timeIntervalSince1970
            )
            if let current = bestScore {
                if score > current {
                    bestScore = score
                    bestResult = result
                }
            } else {
                bestScore = score
                bestResult = result
            }
        }

        return bestResult ?? ProfileMatchResult(
            mainProfile: nil,
            extensionProfiles: [:],
            resolvedRootBundleID: nil,
            sharedAppGroups: [],
            missingExtensions: extensionBundleIDs,
            certificateMismatch: false,
            teamID: teamID
        )
    }

    static func suggestedAppGroupMappings(
        declared: [String],
        available: [String],
        existing: [String: String] = [:]
    ) -> [String: String] {
        guard !declared.isEmpty else { return [:] }
        let availableSet = Set(available)
        var result: [String: String] = [:]
        var used = Set<String>()

        // Pass 1: preserve existing valid mappings and exact matches.
        for original in declared {
            if let kept = existing[original], !kept.isEmpty, availableSet.contains(kept) {
                result[original] = kept
                used.insert(kept)
            } else if availableSet.contains(original) {
                result[original] = original
                used.insert(original)
            }
        }

        // Pass 2: match remaining groups by last dot-separated component (case-insensitive).
        for original in declared where result[original] == nil {
            let suffix = lastSegment(of: original)
            guard !suffix.isEmpty else { continue }
            if let match = available.first(where: { !used.contains($0) && lastSegment(of: $0) == suffix })
                ?? available.first(where: { lastSegment(of: $0) == suffix }) {
                result[original] = match
                used.insert(match)
            }
        }

        return result
    }

    static func defaultAppGroupIdentifier(for original: String, rootBundleID: String) -> String {
        let raw = lastSegment(of: original)
        let sanitized = raw.filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
        let suffix = sanitized.isEmpty ? "shared" : sanitized
        return "group.\(rootBundleID).\(suffix)"
    }

    // MARK: - Private helpers

    private static func matchForRoot(
        _ rootBundleID: String,
        eligible: [ProfileSummary],
        ipaRootBundleID: String,
        extensionBundleIDs: [String],
        certificateFingerprints: Set<String>?
    ) -> ProfileMatchResult {
        guard let main = bestProfile(
            for: rootBundleID,
            in: eligible,
            certificateFingerprints: certificateFingerprints
        ) else {
            return ProfileMatchResult(
                mainProfile: nil,
                extensionProfiles: [:],
                resolvedRootBundleID: nil,
                sharedAppGroups: [],
                missingExtensions: extensionBundleIDs,
                certificateMismatch: false,
                teamID: nil
            )
        }

        let sameTeam = eligible.filter { $0.team == main.team && $0.prefix == main.prefix }
        var matchedExtensions: [String: ProfileSummary] = [:]
        var missing: [String] = []

        for extID in extensionBundleIDs {
            let suffix = extID.hasPrefix(ipaRootBundleID)
                ? String(extID.dropFirst(ipaRootBundleID.count))
                : ".\(extID.split(separator: ".").last.map(String.init) ?? extID)"
            let targetExtID = rootBundleID + suffix
            if let matched = bestProfile(
                for: targetExtID,
                in: sameTeam,
                certificateFingerprints: certificateFingerprints
            ) {
                matchedExtensions[extID] = matched
            } else {
                missing.append(extID)
            }
        }

        let allMatched = [main] + extensionBundleIDs.compactMap { matchedExtensions[$0] }
        let sharedGroups = main.appGroups.filter { group in
            allMatched.allSatisfy { profile in
                Entitlements.permits(profile.grants[Entitlements.appGroups], .array([.string(group)]))
            }
        }

        let certMismatch: Bool
        if let certs = certificateFingerprints, !certs.isEmpty {
            certMismatch = allMatched.contains { $0.certificateFingerprints.isDisjoint(with: certs) }
        } else {
            certMismatch = false
        }

        return ProfileMatchResult(
            mainProfile: main,
            extensionProfiles: matchedExtensions,
            resolvedRootBundleID: rootBundleID,
            sharedAppGroups: sharedGroups,
            missingExtensions: missing,
            certificateMismatch: certMismatch,
            teamID: main.team
        )
    }

    private static func bestProfile(
        for targetBundleID: String,
        in pool: [ProfileSummary],
        certificateFingerprints: Set<String>?
    ) -> ProfileSummary? {
        let matching = pool.filter { profile in
            Entitlements.permits(
                profile.grants[Entitlements.applicationIdentifier],
                .string("\(profile.prefix).\(targetBundleID)")
            )
        }
        return matching.max { lhs, rhs in
            rank(lhs, certs: certificateFingerprints) < rank(rhs, certs: certificateFingerprints)
        }
    }

    private static func rank(
        _ profile: ProfileSummary,
        certs: Set<String>?
    ) -> (Int, Int, TimeInterval, TimeInterval) {
        let exact = profile.pattern.contains("*") ? 0 : 1
        let certMatch: Int
        if let certs, !certs.isEmpty {
            certMatch = profile.certificateFingerprints.isDisjoint(with: certs) ? 0 : 1
        } else {
            certMatch = 1
        }
        return (exact, certMatch, profile.creationDate.timeIntervalSince1970, profile.expiry.timeIntervalSince1970)
    }

    private static func lastSegment(of identifier: String) -> String {
        identifier.split(separator: ".").last.map { String($0).lowercased() } ?? ""
    }
}
