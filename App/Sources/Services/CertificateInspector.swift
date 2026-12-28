import Foundation

struct CertificateMetadata: Sendable, Equatable {
    let teamID: String?
    let fingerprints: Set<String>
}

enum CertificateInspector {
    private static let failureMessage = "無法讀取 .p12／.pfx 憑證資訊，請確認檔案與密碼正確。"

    /// Reads the client certificate's Team ID (OU) and SHA-1 fingerprint without
    /// emitting private keys or passing the password in process arguments.
    static func inspect(p12 url: URL, password: String) throws -> CertificateMetadata {
        guard !password.contains("\n"), !password.contains("\r") else {
            throw InstallerError(message: failureMessage)
        }
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw InstallerError(message: "找不到憑證檔案：\(url.lastPathComponent)")
        }

        let pemOutput = try runOpenSSL(
            ["/usr/bin/openssl", "pkcs12", "-in", url.path, "-clcerts", "-nokeys", "-passin", "stdin"],
            input: Data((password + "\n").utf8)
        )
        let certificates = pemOutput
            .matches(of: /-----BEGIN CERTIFICATE-----[\s\S]*?-----END CERTIFICATE-----/)
            .map { String($0.output) }
        guard !certificates.isEmpty else {
            throw InstallerError(message: failureMessage)
        }

        var fingerprints = Set<String>()
        var teamID: String?
        for pem in certificates {
            let info = try runOpenSSL(
                ["/usr/bin/openssl", "x509", "-noout", "-fingerprint", "-sha1", "-subject"],
                input: Data(pem.utf8)
            )
            if let fpMatch = info.firstMatch(of: /Fingerprint=([A-Fa-f0-9:]+)/) {
                let fp = String(fpMatch.output.1).replacingOccurrences(of: ":", with: "").uppercased()
                if fp.count == 40 {
                    fingerprints.insert(fp)
                }
            }
            if teamID == nil {
                teamID = XcodeIdentityDiscovery.extractTeamID(fromSubject: info)
            }
        }
        guard !fingerprints.isEmpty else {
            throw InstallerError(message: failureMessage)
        }
        return CertificateMetadata(teamID: teamID, fingerprints: fingerprints)
    }

    private static func runOpenSSL(_ arguments: [String], input: Data) throws -> String {
        let process = Process()
        process.executableURL = URL(filePath: arguments[0])
        process.arguments = Array(arguments.dropFirst())
        let stdin = Pipe()
        let stdout = Pipe()
        let stderr = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = stderr
        do {
            try process.run()
        } catch {
            throw InstallerError(message: failureMessage)
        }
        try? stdin.fileHandleForWriting.write(contentsOf: input)
        try? stdin.fileHandleForWriting.close()
        let data = stdout.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw InstallerError(message: failureMessage)
        }
        return String(decoding: data, as: UTF8.self)
    }
}
