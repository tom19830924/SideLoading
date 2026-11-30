import Foundation
import Security

/// Owns an imported signing identity for one operation, including failure cleanup.
///
/// The identity goes into a throwaway keychain that is deleted when the operation
/// ends. Nothing touches the login keychain, and nothing changes the default one.
///
/// The keychain APIs used here are the deprecated file-based ones. They remain the
/// only way to create a private keychain that `codesign` can be pointed at, so this
/// type is itself marked deprecated: that silences the per-call warnings while
/// keeping the reason visible at the one place it matters.
@available(macOS, deprecated: 10.10, message: "Uses the file-based keychain API that codesign still requires.")
public final class SigningKeychain {
    public let url: URL
    private var keychain: SecKeychain?
    private let temporaryPassword: String

    /// Creates and unlocks a throwaway keychain, then imports `certificate` into it.
    ///
    /// - Parameter password: the PKCS#12 password. It is used here and not retained.
    public init(at url: URL, certificate: URL, password: String) throws {
        self.url = url
        self.temporaryPassword = Self.randomPassword()
        do {
            try create()
            let access = try codesignOnlyAccess()
            try importIdentity(certificate: certificate, password: password, access: access)
            try allowNoninteractiveSigning()
            try joinSearchList()
        } catch {
            destroy()
            throw error
        }
    }

    deinit {
        destroy()
    }

    /// Removes the keychain. Safe to call more than once.
    public func destroy() {
        guard let keychain else { return }
        self.keychain = nil
        SecKeychainDelete(keychain)
    }

    // MARK: - Setup

    private func create() throws {
        var created: SecKeychain?
        let password = Array(temporaryPassword.utf8)
        try check(url.path.withCString { path in
            SecKeychainCreate(path, UInt32(password.count), password, false, nil, &created)
        }, "無法建立暫存鑰匙圈")
        keychain = created
        try check(SecKeychainUnlock(created, UInt32(password.count), password, true),
                  "無法解鎖暫存鑰匙圈")
        // Without this the keychain re-locks on a timer and signing stalls.
        try Subprocess.runChecked(["/usr/bin/security", "set-keychain-settings", url.path])
    }

    /// An access policy that lets only `codesign` use the imported private key.
    private func codesignOnlyAccess() throws -> SecAccess {
        var trusted: SecTrustedApplication?
        try check(SecTrustedApplicationCreateFromPath("/usr/bin/codesign", &trusted),
                  "無法設定簽署工具存取權")
        var access: SecAccess?
        try check(SecAccessCreate("SideLoading temporary signing key" as CFString,
                                  [trusted!] as CFArray, &access),
                  "無法設定私鑰存取權")
        guard let access else { throw ResignError("無法配置簽署所需的系統資源。") }
        return access
    }

    private func importIdentity(certificate: URL, password: String, access: SecAccess) throws {
        guard let keychain else { throw ResignError("無法配置簽署所需的系統資源。") }
        guard let data = try? Data(contentsOf: certificate) else {
            throw ResignError("無法讀取 .p12／.pfx 檔案。")
        }
        func attempt(_ payload: Data, _ passphrase: String) -> OSStatus {
            let options: [CFString: Any] = [
                kSecImportExportPassphrase: passphrase as CFString,
                kSecImportExportKeychain: keychain,
                kSecImportExportAccess: access,
            ]
            var items: CFArray?
            return SecPKCS12Import(payload as CFData, options as CFDictionary, &items)
        }
        let status = attempt(data, password)
        guard status != errSecSuccess else { return }
        // macOS rejects some legacy password encodings that OpenSSL still reads.
        // Only an authentication failure is retried, with the same password.
        guard status == errSecAuthFailed else {
            throw ResignError("無法匯入 .p12／.pfx，請確認密碼、檔案內容及私鑰。（macOS 狀態碼 \(status)）")
        }
        let (normalized, passphrase) = try LegacyPKCS12.reencode(
            certificate, password: password, workingDirectory: url.deletingLastPathComponent())
        try check(attempt(normalized, passphrase),
                  "無法匯入 .p12／.pfx，請確認密碼、檔案內容及私鑰")
    }

    /// Lets Apple's own tools use the key without presenting a UI prompt.
    private func allowNoninteractiveSigning() throws {
        // This is the disposable random keychain password, never the P12 password.
        try Subprocess.runChecked(["/usr/bin/security", "set-key-partition-list",
                                   "-S", "apple-tool:,apple:", "-s",
                                   "-k", temporaryPassword, url.path])
    }

    /// `codesign` resolves certificate chains through the search list even when
    /// given `--keychain`, so the throwaway keychain has to be listed.
    private func joinSearchList() throws {
        guard let keychain else { return }
        var existing: CFArray?
        try check(SecKeychainCopySearchList(&existing), "無法讀取鑰匙圈搜尋清單")
        var list = (existing as? [Any]) ?? []
        list.append(keychain)
        try check(SecKeychainSetSearchList(list as CFArray), "無法登記暫存鑰匙圈")
    }

    // MARK: - Helpers

    private func check(_ status: OSStatus, _ message: String) throws {
        guard status != errSecSuccess else { return }
        throw ResignError("\(message)（macOS 狀態碼 \(status)）。")
    }

    private static func randomPassword() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return Data(bytes).base64EncodedString()
    }
}

/// Re-encodes a PKCS#12 whose password encoding macOS refuses.
///
/// The private key is never written to disk: only the public certificates reach a
/// temporary file, and the key travels through the tool's standard input. Neither
/// password is ever placed in process arguments, where `ps` would expose it.
enum LegacyPKCS12 {
    private static let failure = ResignError("無法匯入 .p12／.pfx，請確認密碼、檔案內容及私鑰。")

    static func reencode(
        _ certificate: URL, password: String, workingDirectory: URL
    ) throws -> (data: Data, password: String) {
        guard !password.contains("\n"), !password.contains("\r") else { throw failure }

        // These calls must not use runChecked: stdout carries a private key, so a
        // failure must never fold captured output into an error message.
        let decoded = try Subprocess.run(
            ["/usr/bin/openssl", "pkcs12", "-in", certificate.path, "-passin", "stdin", "-nodes"],
            input: Data((password + "\n").utf8))
        let pem = decoded.standardOutput
        guard decoded.succeeded, let text = String(data: pem, encoding: .utf8),
              text.contains("PRIVATE KEY") else {
            throw failure
        }
        let certificates = text.matches(of: /-----BEGIN CERTIFICATE-----[\s\S]*?-----END CERTIFICATE-----/)
            .map { String($0.output) }
        let keys = text.matches(of: /-----BEGIN (?:[A-Z]+ )?PRIVATE KEY-----/).count
        guard !certificates.isEmpty, keys == 1 else { throw failure }

        let replacement = randomPassword()
        let publicFile = workingDirectory
            .appendingPathComponent("public-certificates-\(UUID().uuidString).pem")
        defer { try? FileManager.default.removeItem(at: publicFile) }
        try Data(certificates.joined(separator: "\n").utf8).write(to: publicFile)

        // OpenSSL needs separate certificate and key inputs when stdin is not seekable.
        let exported = try Subprocess.run(
            ["/usr/bin/openssl", "pkcs12", "-export", "-in", publicFile.path,
             "-inkey", "/dev/stdin", "-passout", "env:RESIGN_LEGACY_P12"],
            input: pem,
            extraEnvironment: ["RESIGN_LEGACY_P12": replacement])
        guard exported.succeeded, !exported.standardOutput.isEmpty else { throw failure }
        return (exported.standardOutput, replacement)
    }

    private static func randomPassword() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return Data(bytes).base64EncodedString().replacingOccurrences(of: "=", with: "")
    }
}
