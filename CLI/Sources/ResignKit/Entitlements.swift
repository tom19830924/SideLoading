import Foundation

/// A capability the signer can drop when the person's profile does not grant it.
public struct OptionalCapability: Sendable, Identifiable, Equatable {
    public let id: String
    /// The entitlement key this capability lives under.
    let key: String
    /// When set, the capability is one element of an array rather than the whole value.
    let member: String?
    public let title: String
    public let impact: String
}

/// An optional capability an IPA asks for, and which bundles ask for it.
public struct CapabilityRequest: Sendable, Identifiable, Equatable, Codable {
    public let id: String
    public let title: String
    public let impact: String
    public let bundles: [String]
}

public enum Entitlements {
    public static let appGroups = "com.apple.security.application-groups"
    public static let keychainGroups = "keychain-access-groups"
    public static let applicationIdentifier = "application-identifier"
    public static let teamIdentifier = "com.apple.developer.team-identifier"

    /// Only capabilities whose removal has a known, independent scope are offered.
    ///
    /// Shared containers, keychains, signing identities and unrecognised grants stay
    /// under the normal provisioning policy rather than a generic delete switch.
    public static let optional: [OptionalCapability] = [
        OptionalCapability(id: "health-records",
                           key: "com.apple.developer.healthkit.access", member: "health-records",
                           title: "臨床健康紀錄",
                           impact: "無法讀取臨床健康紀錄；基本 HealthKit 仍保留。"),
        OptionalCapability(id: "healthkit-background",
                           key: "com.apple.developer.healthkit.background-delivery", member: nil,
                           title: "HealthKit 背景傳遞",
                           impact: "無法使用 HealthKit 在背景傳遞的資料更新通知。"),
        OptionalCapability(id: "increased-memory",
                           key: "com.apple.developer.kernel.increased-memory-limit", member: nil,
                           title: "記憶體增額",
                           impact: "不再申請較高記憶體額度；使用大量記憶體的 App 可能被系統終止。"),
    ]

    // MARK: - Reading

    /// Reads the entitlements the publisher signed a bundle with.
    ///
    /// An unsigned bundle is not an error: it simply asks for nothing.
    public static func read(from bundle: URL) throws -> [String: PlistValue] {
        let result = try Subprocess.run(["/usr/bin/codesign", "-d", "--entitlements", ":-", bundle.path])
        guard result.succeeded else {
            let message = String(decoding: result.standardError, as: UTF8.self)
            guard message.contains("not signed at all") else {
                throw ResignError("無法讀取原始 App 的簽署權限。" + message)
            }
            return [:]
        }
        let output = result.standardOutput
        guard output.contains(where: { !(0x09...0x0D).contains($0) && $0 != 0x20 }) else {
            return [:]
        }
        do {
            return try PlistValue.dictionary(fromPlistData: output)
        } catch {
            throw ResignError("原始 App 的簽署權限格式無效。")
        }
    }

    // MARK: - Optional capabilities

    static func isRequested(_ capability: OptionalCapability, in values: [String: PlistValue]) -> Bool {
        guard let value = values[capability.key] else { return false }
        guard let member = capability.member else { return value.isTruthy }
        return value.array?.contains(.string(member)) ?? false
    }

    /// The optional capabilities any of `requests` asks for, with the bundles that ask.
    public static func optionalCapabilities(
        in requests: [(bundle: String, values: [String: PlistValue])]
    ) -> [CapabilityRequest] {
        optional.compactMap { capability in
            let bundles = requests.filter { isRequested(capability, in: $0.values) }.map(\.bundle)
            guard !bundles.isEmpty else { return nil }
            return CapabilityRequest(id: capability.id, title: capability.title,
                                     impact: capability.impact, bundles: bundles)
        }
    }

    /// Checks that every requested omission names a capability this tool can drop.
    @discardableResult
    public static func validatedOmissions(_ requested: Set<String>) throws -> Set<String> {
        let unknown = requested.subtracting(optional.map(\.id))
        guard unknown.isEmpty else {
            throw ResignError("不支援略過此權限：" + unknown.sorted().joined(separator: "、"))
        }
        return requested
    }

    // MARK: - Rewriting

    /// Rewrites a publisher's entitlements for a new identity.
    ///
    /// Signing-policy keys are removed rather than carried over; the caller reinstates
    /// them from the provisioning profile it validated.
    public static func rewritten(
        _ original: [String: PlistValue],
        oldIdentifier: String,
        newIdentifier: String,
        team: String,
        groupMap: [String: String]? = nil,
        keychainMap: [String: String]? = nil,
        omitting omissions: Set<String> = []
    ) throws -> [String: PlistValue] {
        var result = original
        let oldPrefix = original[applicationIdentifier]?.string?.components(separatedBy: ".").first ?? ""
        for key in [applicationIdentifier, teamIdentifier, "get-task-allow", "beta-reports-active"] {
            result.removeValue(forKey: key)
        }
        if let groups = result[keychainGroups]?.strings, !groups.isEmpty {
            result[keychainGroups] = .array(groups.map { group in
                if let keychainMap {
                    return .string(keychainMap[group] ?? group)
                }
                return .string(group == "\(oldPrefix).\(oldIdentifier)"
                               ? "\(team).\(newIdentifier)" : group)
            })
        }
        if let groupMap, let groups = result[appGroups]?.strings {
            result[appGroups] = .array(groups.map { .string(groupMap[$0] ?? $0) })
        }
        for identifier in try validatedOmissions(omissions) {
            guard let capability = optional.first(where: { $0.id == identifier }),
                  isRequested(capability, in: result) else { continue }
            guard let member = capability.member else {
                result.removeValue(forKey: capability.key)
                continue
            }
            let remaining = (result[capability.key]?.array ?? []).filter { $0 != .string(member) }
            if remaining.isEmpty {
                result.removeValue(forKey: capability.key)
            } else {
                result[capability.key] = .array(remaining)
            }
        }
        return result
    }

    // MARK: - Permission matching

    /// Whether a profile's grant covers what a bundle asks for.
    ///
    /// A grant may use `*` as a wildcard, and types must agree exactly: a boolean
    /// request is not satisfied by a numeric grant.
    public static func permits(_ allowed: PlistValue?, _ requested: PlistValue) -> Bool {
        guard let allowed else { return false }
        switch (allowed, requested) {
        case (.array(let allowedValues), .array(let requestedValues)):
            return requestedValues.allSatisfy { request in
                allowedValues.contains { permits($0, request) }
            }
        case (_, .array):
            return false
        case (.dictionary(let allowedValues), .dictionary(let requestedValues)):
            return requestedValues.allSatisfy { key, value in
                allowedValues[key].map { permits($0, value) } ?? false
            }
        case (_, .dictionary):
            return false
        case (.string(let pattern), .string(let value)):
            return matches(pattern: pattern, value)
        default:
            return allowed == requested
        }
    }

    private static func matches(pattern: String, _ value: String) -> Bool {
        let escaped = NSRegularExpression.escapedPattern(for: pattern)
            .replacingOccurrences(of: "\\*", with: ".*")
        guard let expression = try? NSRegularExpression(pattern: escaped) else { return false }
        let range = NSRange(value.startIndex..., in: value)
        guard let match = expression.firstMatch(in: value, options: [.anchored], range: range) else {
            return false
        }
        return match.range == range
    }
}
