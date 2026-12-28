import CryptoKit
import Foundation
import Testing
@testable import ResignKit

/// Opt-in macOS signing tests using disposable self-signed fixtures only.
///
/// `SIDELOADING_RUN_NATIVE_TESTS=1` enables real `security` and `codesign` calls.
/// The fixture certificate is never trusted and never added to the trust store,
/// which is why identity selection is supplied rather than discovered: the
/// production selector asks for *valid* identities and would reject it.
@Suite("原生簽署", .serialized,
       .enabled(if: ProcessInfo.processInfo.environment["SIDELOADING_RUN_NATIVE_TESTS"] == "1"))
struct NativeSigningTests {
    let scratch: Scratch
    let folder: URL
    let p12: URL
    let certificatePEM: URL
    let keyPEM: URL
    let secret = "fixture password with spaces"
    let certificateDER: Data
    let identity: String

    init() throws {
        scratch = try Scratch()
        folder = scratch.url
        p12 = folder.appendingPathComponent("fixture.p12")
        certificatePEM = folder.appendingPathComponent("certificate.pem")
        keyPEM = folder.appendingPathComponent("key.pem")

        let configuration = folder.appendingPathComponent("certificate.cnf")
        try """
        [req]
        distinguished_name = subject
        x509_extensions = extensions
        prompt = no
        [subject]
        CN = ResignKit disposable signing fixture
        [extensions]
        basicConstraints = critical,CA:false
        keyUsage = critical,digitalSignature
        extendedKeyUsage = codeSigning
        """.write(to: configuration, atomically: true, encoding: .utf8)

        try Subprocess.runChecked(["/usr/bin/openssl", "req", "-x509", "-newkey", "rsa:2048",
                                   "-nodes", "-days", "1", "-config", configuration.path,
                                   "-keyout", keyPEM.path, "-out", certificatePEM.path])
        try Subprocess.runChecked(["/usr/bin/openssl", "pkcs12", "-export",
                                   "-inkey", keyPEM.path, "-in", certificatePEM.path,
                                   "-out", p12.path, "-passout", "stdin"],
                                  input: Data((secret + "\n").utf8))
        certificateDER = try Subprocess.runChecked(
            ["/usr/bin/openssl", "x509", "-in", certificatePEM.path, "-outform", "DER"]).standardOutput
        identity = Insecure.SHA1.hash(data: certificateDER)
            .map { String(format: "%02X", $0) }.joined()
    }

    // MARK: - Fixtures

    /// Compiles a real arm64 iOS binary; a synthetic header is not enough for codesign.
    func compiledBinary() throws -> URL {
        let source = folder.appendingPathComponent("main.c")
        let binary = folder.appendingPathComponent("Main")
        try "int main(void) { return 0; }\n".write(to: source, atomically: true, encoding: .utf8)
        let sdk = try Subprocess.runChecked(["/usr/bin/xcrun", "--sdk", "iphoneos", "--show-sdk-path"])
            .standardOutputText.trimmingCharacters(in: .whitespacesAndNewlines)
        try Subprocess.runChecked(["/usr/bin/xcrun", "clang", "-target", "arm64-apple-ios17.0",
                                   "-isysroot", sdk, source.path, "-o", binary.path])
        return binary
    }

    func makeArchiveAndProfile() throws -> (ipa: URL, profile: URL) {
        let binary = try compiledBinary()
        let staging = folder.appendingPathComponent("staging/Payload/Test.app")
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: binary, to: staging.appendingPathComponent("Main"))
        let info: [String: PlistValue] = [
            "CFBundleIdentifier": .string("example.original"),
            "CFBundleExecutable": .string("Main"),
            "CFBundlePackageType": .string("APPL"),
        ]
        try info.write(to: staging.appendingPathComponent("Info.plist"))
        let ipa = folder.appendingPathComponent("Original.ipa")
        try IPAArchive.pack(folder.appendingPathComponent("staging"), to: ipa)

        let profilePlist = folder.appendingPathComponent("profile.plist")
        let profile = folder.appendingPathComponent("fixture.mobileprovision")
        let values: [String: PlistValue] = [
            "ExpirationDate": .date(Date().addingTimeInterval(24 * 3600)),
            "ApplicationIdentifierPrefix": .array([.string("ABCDEFGHIJ")]),
            "TeamIdentifier": .array([.string("ABCDEFGHIJ")]),
            "ProvisionedDevices": .array([.string("FIXTURE")]),
            "DeveloperCertificates": .array([.data(certificateDER)]),
            "Entitlements": .dictionary([
                "application-identifier": .string("ABCDEFGHIJ.example.resigned"),
                "com.apple.developer.team-identifier": .string("ABCDEFGHIJ"),
                "get-task-allow": .boolean(false),
                "keychain-access-groups": .array([.string("ABCDEFGHIJ.*")]),
            ]),
        ]
        try values.write(to: profilePlist)
        try Subprocess.runChecked(["/usr/bin/openssl", "smime", "-sign", "-binary", "-nodetach",
                                   "-in", profilePlist.path, "-signer", certificatePEM.path,
                                   "-inkey", keyPEM.path, "-outform", "DER", "-out", profile.path])
        return (ipa, profile)
    }

    /// Checks our keychain is gone, rather than snapshotting the whole search
    /// list: that list is machine-wide, so anything else running can change it.
    func assertKeychainCleaned(_ keychain: URL) throws {
        #expect(!FileManager.default.fileExists(atPath: keychain.path))
        let after = try Subprocess.runChecked(["/usr/bin/security", "list-keychains"]).standardOutputText
        #expect(!after.contains(keychain.lastPathComponent), "暫存鑰匙圈未從搜尋清單移除")
        #expect(!after.contains(folder.path), "暫存鑰匙圈未從搜尋清單移除")
    }

    // MARK: - Tests

    @Test("匯入私鑰、簽署，然後清除乾淨")
    func importsSignsAndCleansUp() throws {
        let binary = try compiledBinary()
        let keychain = folder.appendingPathComponent("fixture.keychain-db")
        do {
            let signing = try SigningKeychain(at: keychain, certificate: p12, password: secret)
            let identities = try Subprocess.runChecked(
                ["/usr/bin/security", "find-identity", "-p", "codesigning", keychain.path])
                .standardOutputText
            #expect(identities.contains(identity))
            try Subprocess.runChecked(["/usr/bin/codesign", "--force", "--sign", identity,
                                       "--keychain", keychain.path, "--timestamp=none", binary.path])
            try Subprocess.runChecked(["/usr/bin/codesign", "--verify", "--strict", binary.path])
            signing.destroy()
        }
        try assertKeychainCleaned(keychain)
    }

    @Test("密碼錯誤時不留下任何東西")
    func wrongPasswordCleansUp() throws {
        let keychain = folder.appendingPathComponent("fixture.keychain-db")
        expectFailure("無法匯入") {
            _ = try SigningKeychain(at: keychain, certificate: p12, password: "wrong password")
        }
        try assertKeychainCleaned(keychain)
    }

    @Test("支援空白的 P12 密碼")
    func supportsEmptyPassword() throws {
        try Subprocess.runChecked(["/usr/bin/openssl", "pkcs12", "-export",
                                   "-inkey", keyPEM.path, "-in", certificatePEM.path,
                                   "-out", p12.path, "-passout", "stdin"],
                                  input: Data("\n".utf8))
        let keychain = folder.appendingPathComponent("empty.keychain-db")
        let signing = try SigningKeychain(at: keychain, certificate: p12, password: "")
        let identities = try Subprocess.runChecked(
            ["/usr/bin/security", "find-identity", "-p", "codesigning", keychain.path]).standardOutputText
        #expect(identities.contains(identity))
        signing.destroy()
        try assertKeychainCleaned(keychain)
    }

    @Test("支援非 ASCII 的 P12 密碼")
    func supportsUnicodePassword() throws {
        let password = "fixture password 測試"
        try Subprocess.runChecked(["/usr/bin/openssl", "pkcs12", "-export",
                                   "-inkey", keyPEM.path, "-in", certificatePEM.path,
                                   "-out", p12.path, "-passout", "stdin"],
                                  input: Data((password + "\n").utf8))
        let keychain = folder.appendingPathComponent("unicode.keychain-db")
        let signing = try SigningKeychain(at: keychain, certificate: p12, password: password)
        let identities = try Subprocess.runChecked(
            ["/usr/bin/security", "find-identity", "-p", "codesigning", keychain.path]).standardOutputText
        #expect(identities.contains(identity))
        signing.destroy()
        try assertKeychainCleaned(keychain)
    }

    @Test("完整離線重簽，使用自製的 CMS 描述檔")
    func completeOfflineResign() throws {
        let (ipa, profile) = try makeArchiveAndProfile()
        let output = folder.appendingPathComponent("Signed.ipa")
        let originalBytes = try Data(contentsOf: ipa)

        // Capture the value: the callback is @Sendable and cannot hold self.
        let fixtureIdentity = identity
        let result = try Resigner.resign(
            source: ipa, certificate: p12, profile: profile, output: output, password: secret,
            selectIdentity: { keychain, _ in
                let listing = try Subprocess.runChecked(
                    ["/usr/bin/security", "find-identity", "-p", "codesigning", keychain.path])
                    .standardOutputText
                #expect(listing.contains(fixtureIdentity))
                return fixtureIdentity
            })

        #expect(result.bundleID == "example.resigned")
        #expect(result.requiresDeveloperMode == false)

        let extracted = try scratch.directory("extracted")
        let app = try IPAArchive.extract(output, into: extracted)
        try Subprocess.runChecked(["/usr/bin/codesign", "--verify", "--deep", "--strict", app.path])

        let applied = try Entitlements.read(from: app)
        #expect(applied["application-identifier"]?.string == "ABCDEFGHIJ.example.resigned")
        #expect(applied["com.apple.developer.team-identifier"]?.string == "ABCDEFGHIJ")

        let embedded = try Data(contentsOf: app.appendingPathComponent("embedded.mobileprovision"))
        #expect(embedded == (try Data(contentsOf: profile)))
        // The source must be left exactly as it was.
        #expect(try Data(contentsOf: ipa) == originalBytes)
        let after = try Subprocess.runChecked(["/usr/bin/security", "list-keychains"]).standardOutputText
        #expect(!after.contains(folder.path), "暫存鑰匙圈未從搜尋清單移除")
    }

    @Test("預設輸出檔名會自動編號")
    func defaultOutputNumbering() throws {
        let (ipa, profile) = try makeArchiveAndProfile()
        let fixtureIdentity = identity
        for expected in ["Original-signed.ipa", "Original-signed-2.ipa"] {
            let result = try Resigner.resign(source: ipa, certificate: p12, profile: profile,
                                             password: secret,
                                             selectIdentity: { _, _ in fixtureIdentity })
            #expect(URL(fileURLWithPath: result.output).lastPathComponent == expected)
        }
    }

    @Test("未受信任的憑證會被正式的挑選器拒絕")
    func untrustedCertificateIsRejected() throws {
        let (ipa, profile) = try makeArchiveAndProfile()
        // The production selector asks for valid identities only.
        expectFailure("憑證") {
            _ = try Resigner.resign(source: ipa, certificate: p12, profile: profile,
                                    output: folder.appendingPathComponent("Rejected.ipa"),
                                    password: secret)
        }
        #expect(!FileManager.default.fileExists(
            atPath: folder.appendingPathComponent("Rejected.ipa").path))
    }

    @Test("使用指定鑰匙圈身份直接重簽並通過嚴格驗證")
    func resignUsingIdentitySignsAndVerifies() throws {
        let (ipa, profile) = try makeArchiveAndProfile()
        let output = folder.appendingPathComponent("KeychainSigned.ipa")
        let originalBytes = try Data(contentsOf: ipa)
        let keychainURL = folder.appendingPathComponent("existing.keychain-db")
        let signing = try SigningKeychain(at: keychainURL, certificate: p12, password: secret)
        defer { signing.destroy() }

        let result = try Resigner.resignUsingIdentity(
            source: ipa,
            identity: identity,
            keychain: signing.url,
            profile: profile,
            output: output
        )

        #expect(result.bundleID == "example.resigned")
        let extracted = try scratch.directory("extracted-keychain")
        let app = try IPAArchive.extract(output, into: extracted)
        try Subprocess.runChecked(["/usr/bin/codesign", "--verify", "--deep", "--strict", app.path])
        #expect(try Data(contentsOf: ipa) == originalBytes)
    }

    @Test("使用鑰匙圈身份重簽時拒絕不在描述檔內的憑證指紋")
    func resignUsingIdentityRejectsMismatchedCertificate() throws {
        let (ipa, profile) = try makeArchiveAndProfile()
        let output = folder.appendingPathComponent("Mismatch.ipa")
        let wrongIdentity = String(repeating: "F", count: 40)

        expectFailure("憑證") {
            _ = try Resigner.resignUsingIdentity(
                source: ipa,
                identity: wrongIdentity,
                keychain: nil,
                profile: profile,
                output: output
            )
        }
        #expect(!FileManager.default.fileExists(atPath: output.path))
    }

    @Test("使用鑰匙圈身份重簽時拒絕格式無效的身份字串")
    func resignUsingIdentityRejectsInvalidIdentityFormat() throws {
        let (ipa, profile) = try makeArchiveAndProfile()
        let output = folder.appendingPathComponent("InvalidID.ipa")

        expectFailure("憑證") {
            _ = try Resigner.resignUsingIdentity(
                source: ipa,
                identity: "not-a-sha1",
                keychain: nil,
                profile: profile,
                output: output
            )
        }
        #expect(!FileManager.default.fileExists(atPath: output.path))
    }
}

extension Subprocess.Result {
    var standardOutputText: String { String(decoding: standardOutput, as: UTF8.self) }
}
