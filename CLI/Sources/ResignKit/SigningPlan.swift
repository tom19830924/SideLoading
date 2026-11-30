import CryptoKit
import Foundation

/// One bundle's share of a signing plan: what it becomes, and under which profile.
public struct BundleRecord: Sendable {
    public var bundle: AppBundle
    public let newIdentifier: String
    public let profile: ProvisioningProfile
    /// The entitlements to hand `codesign` for this bundle.
    public var entitlements: [String: PlistValue]
    /// The App Groups this bundle asked for, in the order they were rewritten.
    public let originalAppGroups: [String]
}

/// A validated decision about how every bundle in an IPA will be re-signed.
///
/// Records are ordered nested-first, so signing them in order always signs a
/// container after its contents. The application is therefore always last, and
/// ``application`` names it rather than leaving callers to index the array.
public struct SigningPlan: Sendable {
    public let records: [BundleRecord]
    /// The earliest expiry across every profile involved.
    public let expiry: Date

    public var application: BundleRecord { records[records.count - 1] }
    public var extensionCount: Int { records.count - 1 }

    // MARK: - Building

    public static func make(
        app: URL,
        profile profileURL: URL,
        extensionProfiles: [String: URL] = [:],
        bundleIdentifier: String? = nil,
        appGroups: [String: String] = [:],
        omitting omissions: Set<String> = [],
        device: String? = nil
    ) throws -> SigningPlan {
        let main = try ProvisioningProfile.read(profileURL)
        let bundles = try AppBundle.all(in: app)
        guard let application = bundles.last else {
            throw ResignError("IPA 的 Payload 必須包含一個主要 .app。")
        }
        let rootIdentifier = application.identifier
        let newRoot = bundleIdentifier ?? (main.pattern.contains("*") ? rootIdentifier : main.pattern)
        guard newRoot.wholeMatch(of: /[A-Za-z0-9\-]+(?:\.[A-Za-z0-9\-]+)+/) != nil else {
            throw ResignError("新的 Bundle ID 格式無效。")
        }

        var drafts: [Draft] = []
        var identifiers: [String: String] = [:]
        var profileCache: [String: ProvisioningProfile] = [:]
        for bundle in bundles {
            let oldIdentifier = bundle.identifier
            guard identifiers[oldIdentifier] == nil else {
                throw ResignError("IPA 的 App／Extension 使用了重複的 Bundle ID。")
            }
            let isApplication = bundle.url == application.url
            if !isApplication {
                guard oldIdentifier.hasPrefix(rootIdentifier + "."),
                      bundle.extensionPointIdentifier?.isEmpty == false else {
                    throw ResignError("Extension 的識別碼或 NSExtension 宣告無效：\(oldIdentifier)")
                }
            }
            let newIdentifier = newRoot + oldIdentifier.dropFirst(rootIdentifier.count)

            var profile = main
            if !isApplication, let override = extensionProfiles[oldIdentifier] {
                if let cached = profileCache[override.path] {
                    profile = cached
                } else {
                    profile = try ProvisioningProfile.read(override)
                    profileCache[override.path] = profile
                }
            }
            guard profile.team == main.team, profile.prefix == main.prefix else {
                throw ResignError("主 App 與 Extension 的描述檔必須使用相同團隊與 App ID Prefix。")
            }
            guard Entitlements.permits(profile.grants[Entitlements.applicationIdentifier],
                                       .string("\(profile.prefix).\(newIdentifier)")) else {
                throw ResignError("描述檔不允許 \(newIdentifier)；Extension 請使用 "
                                  + "--extension-profile \(oldIdentifier)=描述檔路徑，主 App 可使用 --bundle-id。")
            }

            var original = try Entitlements.read(from: bundle.url)
            for key in [Entitlements.applicationIdentifier, Entitlements.teamIdentifier] {
                if let value = original[key], value.string == nil {
                    throw ResignError("\(bundle.name) 的 \(key) 格式無效。")
                }
            }
            let declared = bundle.info["ALTAppGroups"]
            for value in [original[Entitlements.appGroups], original[Entitlements.keychainGroups], declared] {
                guard let value else { continue }
                guard value.strings != nil else {
                    throw ResignError("\(bundle.name) 的共享群組宣告格式無效。")
                }
            }
            // A SideStore-style host declares groups its extensions share; treat
            // those as requested alongside the ones the signature already carries.
            let combined = unique((original[Entitlements.appGroups]?.strings ?? [])
                                  + bundle.declaredAppGroups)
            if !combined.isEmpty {
                original[Entitlements.appGroups] = .array(combined.map { .string($0) })
            }

            drafts.append(Draft(bundle: bundle, newIdentifier: newIdentifier,
                                profile: profile, original: original))
            identifiers[oldIdentifier] = newIdentifier
        }

        let known = Set(identifiers.keys).subtracting([rootIdentifier])
        let unused = Set(extensionProfiles.keys).subtracting(known)
        guard unused.isEmpty else {
            throw ResignError("IPA 沒有這些 Extension：" + unused.sorted().joined(separator: "、"))
        }

        let (groupMap, keychainMap) = try mapSharedGroups(drafts, identifiers: identifiers,
                                                          explicit: appGroups)
        var records: [BundleRecord] = []
        var expiries: [Date] = []
        for draft in drafts {
            let profile = draft.profile
            var desired = try Entitlements.rewritten(
                draft.original,
                oldIdentifier: draft.bundle.identifier,
                newIdentifier: draft.newIdentifier,
                team: profile.team,
                groupMap: groupMap,
                keychainMap: keychainMap,
                omitting: omissions)
            desired[Entitlements.applicationIdentifier] = .string("\(profile.prefix).\(draft.newIdentifier)")
            desired[Entitlements.teamIdentifier] = .string(profile.team)
            // These are signing policy, not capabilities to inherit from the
            // publisher's development or distribution signature.
            if let grant = profile.grants["get-task-allow"] {
                desired["get-task-allow"] = grant
            }
            if let grant = profile.grants["aps-environment"], desired["aps-environment"] != nil {
                desired["aps-environment"] = grant
            }
            let defaultKeychain = "\(profile.prefix).\(draft.newIdentifier)"
            if desired[Entitlements.keychainGroups] == nil,
               Entitlements.permits(profile.grants[Entitlements.keychainGroups],
                                    .array([.string(defaultKeychain)])) {
                desired[Entitlements.keychainGroups] = .array([.string(defaultKeychain)])
            }
            do {
                expiries.append(try profile.validate(identifier: draft.newIdentifier,
                                                     device: device, desired: desired))
            } catch let error as ResignError {
                throw ResignError("\(draft.bundle.name)：\(error.message)")
            }
            records.append(BundleRecord(
                bundle: draft.bundle, newIdentifier: draft.newIdentifier, profile: profile,
                entitlements: desired,
                originalAppGroups: draft.original[Entitlements.appGroups]?.strings ?? []))
        }
        guard let expiry = expiries.min() else {
            throw ResignError("IPA 的 Payload 必須包含一個主要 .app。")
        }
        return SigningPlan(records: records, expiry: expiry)
    }

    // MARK: - Shared groups

    private struct Draft {
        let bundle: AppBundle
        let newIdentifier: String
        let profile: ProvisioningProfile
        var original: [String: PlistValue]
    }

    /// Resolves one mapping for groups shared between the host and its extensions.
    ///
    /// A shared group only works if *every* bundle that declares it ends up with the
    /// same new identifier, and every profile involved grants that identifier.
    private static func mapSharedGroups(
        _ drafts: [Draft], identifiers: [String: String], explicit: [String: String]
    ) throws -> (groups: [String: String], keychain: [String: String]) {
        var groupOwners: [(group: String, profiles: [ProvisioningProfile])] = []
        var keychainOwners: [(group: String, profiles: [ProvisioningProfile])] = []
        var oldTeams = Set<String>()

        func record(_ group: String, _ profile: ProvisioningProfile,
                    into owners: inout [(group: String, profiles: [ProvisioningProfile])]) {
            if let index = owners.firstIndex(where: { $0.group == group }) {
                owners[index].profiles.append(profile)
            } else {
                owners.append((group, [profile]))
            }
        }
        for draft in drafts {
            for key in [Entitlements.applicationIdentifier, Entitlements.teamIdentifier] {
                if let value = draft.original[key]?.string, !value.isEmpty,
                   let team = value.components(separatedBy: ".").first {
                    oldTeams.insert(team)
                }
            }
            for group in draft.original[Entitlements.appGroups]?.strings ?? [] {
                record(group, draft.profile, into: &groupOwners)
            }
            for group in draft.original[Entitlements.keychainGroups]?.strings ?? [] {
                record(group, draft.profile, into: &keychainOwners)
            }
        }

        let declared = Set(groupOwners.map(\.group))
        let unused = Set(explicit.keys).subtracting(declared)
        guard unused.isEmpty else {
            throw ResignError("IPA 未宣告這些 App Groups：" + unused.sorted().joined(separator: "、"))
        }
        let groupPattern = /group\.[A-Za-z0-9.\-]+/
        guard explicit.values.allSatisfy({ $0.wholeMatch(of: groupPattern) != nil }) else {
            throw ResignError("新的 App Group 識別碼格式無效。")
        }

        var groupMap: [String: String] = [:]
        for (group, owners) in groupOwners {
            guard group.wholeMatch(of: groupPattern) != nil else {
                throw ResignError("IPA 的 App Group 識別碼無效。")
            }
            // A group often ends in the publisher's team; strip it so the new team
            // can be appended in its place.
            var base = group
            for team in oldTeams.sorted() where base.hasSuffix("." + team) {
                base = String(base.dropLast(team.count + 1))
                break
            }
            let candidates = explicit[group].map { [$0] } ?? [group, base + "." + owners[0].team]
            guard let chosen = candidates.first(where: { candidate in
                owners.allSatisfy {
                    Entitlements.permits($0.grants[Entitlements.appGroups], .array([.string(candidate)]))
                }
            }) else {
                throw ResignError("描述檔未共同授權 App Group：\(group)。"
                                  + "請提供相符描述檔，或使用 --app-group 原群組=新群組。")
            }
            groupMap[group] = chosen
        }

        var keychainMap: [String: String] = [:]
        for (group, owners) in keychainOwners {
            guard !group.isEmpty, !group.contains("*") else {
                throw ResignError("IPA 的共享鑰匙圈群組格式無效。")
            }
            var mapped = group
            if let separator = group.firstIndex(of: "."),
               String(group[group.startIndex..<separator]).wholeMatch(of: /[A-Z0-9]{10}/) != nil {
                let suffix = String(group[group.index(after: separator)...])
                mapped = owners[0].prefix + "." + (identifiers[suffix] ?? suffix)
            }
            guard owners.allSatisfy({
                Entitlements.permits($0.grants[Entitlements.keychainGroups], .array([.string(mapped)]))
            }) else {
                throw ResignError("描述檔未共同授權共享鑰匙圈群組：\(mapped)。")
            }
            keychainMap[group] = mapped
        }
        return (groupMap, keychainMap)
    }
}

/// Removes duplicates while keeping first-seen order.
func unique(_ values: [String]) -> [String] {
    var seen = Set<String>()
    return values.filter { seen.insert($0).inserted }
}

extension SigningPlan {
    /// The one certificate present in the keychain and in every profile involved.
    public static func selectIdentity(_ keychain: URL, _ profiles: [ProvisioningProfile]) throws -> String {
        let result = try Subprocess.run(["/usr/bin/security", "find-identity",
                                         "-v", "-p", "codesigning", keychain.path])
        let listing = String(decoding: result.standardOutput, as: UTF8.self).uppercased()
        var candidates = Set(listing.matches(of: /([A-F0-9]{40})\s+"/).map { String($0.output.1) })
        for profile in profiles {
            candidates.formIntersection(profile.certificateFingerprints)
        }
        guard candidates.count == 1, let identity = candidates.first else {
            throw ResignError(".p12／.pfx 必須包含一組有效、含私鑰且符合所有描述檔的簽署憑證。")
        }
        return identity
    }
}
