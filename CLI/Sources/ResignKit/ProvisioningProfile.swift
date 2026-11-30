import CryptoKit
import Foundation

/// A decoded `.mobileprovision`, with the fields signing depends on pulled out.
public struct ProvisioningProfile: Sendable {
    public let url: URL
    public let values: [String: PlistValue]
    /// The App ID prefix, which is not necessarily the team identifier.
    public let prefix: String
    public let team: String
    /// The application-identifier pattern the profile grants, without its prefix.
    public let pattern: String

    public var grants: [String: PlistValue] {
        values["Entitlements"]?.dictionary ?? [:]
    }

    public var expiry: Date? {
        if case .date(let value)? = values["ExpirationDate"] { value } else { nil }
    }

    /// Decodes the CMS envelope with the system tool and checks the fields are well formed.
    public static func read(_ url: URL) throws -> ProvisioningProfile {
        let malformed = ResignError("描述檔的 App ID、團隊或權限格式無效：\(url.path)")
        let result = try Subprocess.runChecked(["/usr/bin/security", "cms", "-D", "-i", url.path])
        guard let values = try? PlistValue.dictionary(fromPlistData: result.standardOutput),
              let grants = values["Entitlements"]?.dictionary,
              let identifier = grants[Entitlements.applicationIdentifier]?.string,
              let separator = identifier.firstIndex(of: "."),
              let prefixes = values["ApplicationIdentifierPrefix"]?.strings,
              let teams = values["TeamIdentifier"]?.strings, teams.count == 1 else {
            throw malformed
        }
        let prefix = String(identifier[identifier.startIndex..<separator])
        let pattern = String(identifier[identifier.index(after: separator)...])
        guard prefixes.contains(prefix),
              pattern.wholeMatch(of: /[A-Za-z0-9.*\-]+/) != nil,
              teams[0].wholeMatch(of: /[A-Z0-9]{10}/) != nil else {
            throw malformed
        }
        return ProvisioningProfile(url: url, values: values, prefix: prefix,
                                   team: teams[0], pattern: pattern)
    }

    /// Confirms this profile can sign `identifier` for `device` with `desired` entitlements.
    ///
    /// Returns the expiry so the caller can report the earliest one across all bundles.
    @discardableResult
    public func validate(
        identifier: String,
        device: String? = nil,
        desired: [String: PlistValue],
        certificate: String? = nil
    ) throws -> Date {
        guard let expiry, expiry > Date() else {
            throw ResignError("簽署描述檔已過期，請重新簽署。")
        }
        if let device, values["ProvisionsAllDevices"]?.isTruthy != true,
           values["ProvisionedDevices"]?.strings?.contains(device) != true {
            throw ResignError("簽署描述檔未包含所選手機，請提供允許此裝置的描述檔。")
        }
        guard Entitlements.permits(grants[Entitlements.applicationIdentifier],
                                   .string("\(prefix).\(identifier)")) else {
            throw ResignError("描述檔與 App 的 Bundle ID 不符。")
        }
        for (key, value) in desired {
            if key == Entitlements.teamIdentifier {
                guard let team = value.string,
                      values["TeamIdentifier"]?.strings?.contains(team) == true else {
                    throw ResignError("App 的 Team ID 與描述檔不符。")
                }
            } else if !Entitlements.permits(grants[key], value) {
                throw ResignError("你的 Apple 帳號／描述檔不支援此 App 需要的權限：\(key)。")
            }
        }
        if let certificate, !certificateFingerprints.contains(certificate.uppercased()) {
            throw ResignError("描述檔不包含所選簽署憑證，請提供對應憑證或更新描述檔。")
        }
        return expiry
    }

    /// SHA-1 fingerprints of the certificates this profile was issued for.
    ///
    /// SHA-1 is what the profile and `security find-identity` both use to name a
    /// certificate; it identifies one here rather than attesting to anything.
    public var certificateFingerprints: Set<String> {
        guard case .array(let certificates)? = values["DeveloperCertificates"] else { return [] }
        return Set(certificates.compactMap { entry in
            guard case .data(let bytes) = entry else { return nil }
            return Insecure.SHA1.hash(data: bytes).map { String(format: "%02X", $0) }.joined()
        })
    }
}
