import CryptoKit
import Foundation
import Testing
@testable import ResignKit

@Suite("Mach-O 解析")
struct MachOTests {
    @Test("拒絕不是 Mach-O 的檔案")
    func rejectsInvalidBinary() throws {
        let scratch = try Scratch()
        let path = scratch.url.appendingPathComponent("invalid")
        try Data("not an executable".utf8).write(to: path)
        expectFailure("Mach-O") { _ = try MachO.isEncrypted(path) }
    }

    @Test("未加密的執行檔回報未加密")
    func detectsPlainBinary() throws {
        let scratch = try Scratch()
        let path = scratch.url.appendingPathComponent("plain")
        try Fixture.executable().write(to: path)
        #expect(try MachO.isEncrypted(path) == false)
    }

    @Test("偵測到加密的執行檔")
    func detectsEncryptedBinary() throws {
        let scratch = try Scratch()
        let path = scratch.url.appendingPathComponent("encrypted")
        try Fixture.executable(encrypted: true).write(to: path)
        #expect(try MachO.isEncrypted(path))
    }

    /// Only the second architecture is encrypted; scanning must not stop at the first.
    @Test("偵測到 fat binary 第二個 slice 的加密")
    func detectsEncryptedSecondSlice() throws {
        let scratch = try Scratch()
        let path = scratch.url.appendingPathComponent("fat")
        try Fixture.fatExecutable().write(to: path)
        #expect(try MachO.isEncrypted(path))
    }
}

@Suite("版本比較")
struct VersionTests {
    @Test("忽略結尾的零")
    func ignoresTrailingZero() {
        #expect(versionComponents("26.6") == versionComponents("26.6.0"))
        #expect(!versionIsOlder("26.6", than: "26.6.0"))
        #expect(versionIsOlder("17.0", than: "18.0"))
        #expect(versionIsOlder("17.1", than: "17.2"))
    }

    @Test("無法解析的版本不會造成誤判")
    func handlesUnparsableVersion() {
        #expect(versionComponents("unknown").isEmpty)
    }
}

@Suite("權限改寫")
struct EntitlementRewriteTests {
    /// Only the bundle's own keychain group is renamed; a shared group another
    /// team owns must survive untouched.
    @Test("只改寫自己的鑰匙圈群組")
    func rewritesOnlyOwnKeychainGroup() throws {
        let original: [String: PlistValue] = [
            "application-identifier": .string("OLDTEAM.example.test"),
            "keychain-access-groups": .array([.string("OLDTEAM.example.test"),
                                              .string("OLDTEAM.shared")]),
        ]
        let result = try Entitlements.rewritten(original, oldIdentifier: "example.test",
                                                newIdentifier: "local.mine", team: "NEWTEAM")
        #expect(result["keychain-access-groups"]?.strings == ["NEWTEAM.local.mine", "OLDTEAM.shared"])
        #expect(result["application-identifier"] == nil)
        // The caller's dictionary must not be mutated.
        #expect(original["application-identifier"] != nil)
    }

    @Test("略過可選權限")
    func omitsOptionalCapability() throws {
        let original: [String: PlistValue] = [
            "com.apple.developer.healthkit.access": .array([.string("health-records")]),
            "com.apple.developer.kernel.increased-memory-limit": .boolean(true),
        ]
        let result = try Entitlements.rewritten(original, oldIdentifier: "a.b", newIdentifier: "c.d",
                                                team: "TEAM",
                                                omitting: ["health-records", "increased-memory"])
        #expect(result["com.apple.developer.healthkit.access"] == nil)
        #expect(result["com.apple.developer.kernel.increased-memory-limit"] == nil)
    }

    @Test("拒絕不認識的略過項目")
    func rejectsUnknownOmission() {
        expectFailure("不支援略過此權限") {
            try Entitlements.validatedOmissions(["no-such-capability"])
        }
    }
}

@Suite("權限授權比對")
struct PermitsTests {
    @Test("萬用字元比對")
    func matchesWildcards() {
        #expect(Entitlements.permits(.string("ABCDEFGHIJ.*"), .string("ABCDEFGHIJ.example.test")))
        #expect(!Entitlements.permits(.string("ABCDEFGHIJ.*"), .string("OTHERTEAM.example.test")))
        #expect(Entitlements.permits(.string("exact"), .string("exact")))
        #expect(!Entitlements.permits(.string("exact"), .string("exactly")))
    }

    /// A numeric grant must not satisfy a boolean request; plist types carry meaning.
    @Test("型別必須完全相符")
    func requiresMatchingTypes() {
        #expect(!Entitlements.permits(.integer(1), .boolean(true)))
        #expect(Entitlements.permits(.boolean(true), .boolean(true)))
        #expect(!Entitlements.permits(.boolean(false), .boolean(true)))
    }

    @Test("陣列與字典遞迴比對")
    func matchesNestedValues() {
        #expect(Entitlements.permits(.array([.string("group.*")]),
                                     .array([.string("group.one"), .string("group.two")])))
        #expect(!Entitlements.permits(.array([.string("group.a.*")]),
                                      .array([.string("group.b.one")])))
        #expect(Entitlements.permits(.dictionary(["k": .string("v*")]),
                                     .dictionary(["k": .string("value")])))
        #expect(!Entitlements.permits(.dictionary(["k": .string("v*")]),
                                      .dictionary(["missing": .string("value")])))
    }

    @Test("沒有授權就是不允許")
    func missingGrantIsDenied() {
        #expect(!Entitlements.permits(nil, .boolean(true)))
    }
}

@Suite("描述檔驗證")
struct ProfileTests {
    static let certificate = Data("test cert".utf8)
    static var fingerprint: String {
        Insecure.SHA1.hash(data: certificate).map { String(format: "%02X", $0) }.joined()
    }

    static func profile(expired: Bool = false) -> ProvisioningProfile {
        let expiry = expired
            ? Date(timeIntervalSince1970: 946_684_800)
            : Date().addingTimeInterval(7 * 24 * 3600)
        let values: [String: PlistValue] = [
            "ExpirationDate": .date(expiry),
            "ProvisionedDevices": .array([.string("DEVICE")]),
            "ApplicationIdentifierPrefix": .array([.string("ABCDEFGHIJ")]),
            "TeamIdentifier": .array([.string("ABCDEFGHIJ")]),
            "DeveloperCertificates": .array([.data(certificate)]),
            "Entitlements": .dictionary([
                "application-identifier": .string("ABCDEFGHIJ.example.*"),
                "get-task-allow": .boolean(true),
                "keychain-access-groups": .array([.string("ABCDEFGHIJ.*")]),
            ]),
        ]
        return ProvisioningProfile(url: URL(fileURLWithPath: "/dev/null"), values: values,
                                   prefix: "ABCDEFGHIJ", team: "ABCDEFGHIJ", pattern: "example.*")
    }

    @Test("有效的描述檔與憑證")
    func acceptsValidProfile() throws {
        try ProfileTests.profile().validate(identifier: "example.test", device: "DEVICE",
                                            desired: ["get-task-allow": .boolean(true)],
                                            certificate: ProfileTests.fingerprint)
    }

    @Test("描述檔必須包含該裝置")
    func requiresDevice() {
        expectFailure("未包含") {
            try ProfileTests.profile().validate(identifier: "example.test", device: "OTHER", desired: [:])
        }
    }

    @Test("描述檔不得過期")
    func rejectsExpiredProfile() {
        expectFailure("過期") {
            try ProfileTests.profile(expired: true).validate(identifier: "example.test",
                                                             device: "DEVICE", desired: [:])
        }
    }

    @Test("描述檔必須授權所有要求的權限")
    func requiresGrantedEntitlements() {
        expectFailure("不支援") {
            try ProfileTests.profile().validate(
                identifier: "example.test", device: "DEVICE",
                desired: ["aps-environment": .string("development")])
        }
    }

    @Test("拒絕不在描述檔內的憑證")
    func rejectsWrongCertificate() {
        expectFailure("憑證") {
            try ProfileTests.profile().validate(identifier: "example.test", device: "DEVICE",
                                                desired: [:], certificate: String(repeating: "0", count: 40))
        }
    }

    @Test("描述檔必須符合 Bundle ID")
    func requiresMatchingBundleIdentifier() {
        expectFailure("Bundle ID") {
            try ProfileTests.profile().validate(identifier: "different.app", device: "DEVICE", desired: [:])
        }
    }

    @Test("不指定裝置時略過裝置檢查")
    func skipsDeviceCheckWhenUnspecified() throws {
        try ProfileTests.profile().validate(identifier: "example.test", device: nil, desired: [:])
    }

    @Test("無 P12 路徑檢查仍拒絕覆蓋原始 IPA")
    func checkPathsWithoutCertificateProtectsSourceIPA() throws {
        let scratch = try Scratch()
        let ipa = scratch.url.appendingPathComponent("App.ipa")
        let profile = scratch.url.appendingPathComponent("App.mobileprovision")
        try Data("ipa".utf8).write(to: ipa)
        try Data("profile".utf8).write(to: profile)

        expectFailure("不能覆蓋") {
            try Resigner.checkPaths(source: ipa, profile: profile, output: ipa, force: true)
        }
    }
}
