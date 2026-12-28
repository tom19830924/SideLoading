import Foundation

struct SigningIdentityOption: Sendable, Identifiable, Equatable, Hashable {
    var id: String { sha1 }
    let sha1: String
    let name: String
    let teamID: String?

    var displayLabel: String {
        if let teamID {
            return "\(name)（Team \(teamID)）"
        }
        return name
    }
}

enum XcodeIdentityDiscovery {
    private static let allowedPrefixes = [
        "Apple Development:",
        "iPhone Developer:",
        "Apple Distribution:",
        "iPhone Distribution:",
    ]

    /// Returns true only when a full Xcode.app toolchain (not CommandLineTools) is active.
    static func isFullXcodeAvailable() -> Bool {
        guard let output = runReadOnly(["/usr/bin/xcode-select", "-p"]) else { return false }
        let path = output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard path.contains(".app/Contents/Developer") else { return false }
        let xcodebuild = URL(filePath: path).appendingPathComponent("usr/bin/xcodebuild").path
        return FileManager.default.isExecutableFile(atPath: xcodebuild)
    }

    /// Reads valid iOS signing identities from the user's login keychain without modifying it.
    static func discoverDevelopmentIdentities() -> [SigningIdentityOption] {
        guard let listing = runReadOnly(["/usr/bin/security", "find-identity", "-v", "-p", "codesigning"]) else {
            return []
        }
        let parsed = parseIdentityListing(listing)
        return parsed.map { item in
            let teamID = lookupTeamID(sha1: item.sha1, commonName: item.name)
            return SigningIdentityOption(sha1: item.sha1, name: item.name, teamID: teamID)
        }
    }

    static func parseIdentityListing(_ output: String) -> [(sha1: String, name: String)] {
        var results: [(sha1: String, name: String)] = []
        var seen = Set<String>()
        for line in output.split(whereSeparator: \.isNewline) {
            let text = String(line)
            guard let match = text.firstMatch(of: /([A-Fa-f0-9]{40})\s+"([^"]+)"/) else { continue }
            let sha1 = String(match.output.1).uppercased()
            let name = String(match.output.2)
            guard allowedPrefixes.contains(where: { name.hasPrefix($0) }),
                  seen.insert(sha1).inserted else { continue }
            results.append((sha1: sha1, name: name))
        }
        return results
    }

    static func extractTeamID(fromSubject subject: String) -> String? {
        guard let match = subject.firstMatch(of: /(?:^|[\/,\s])OU\s*=\s*([A-Z0-9]{10})(?:$|[\/,\s])/) else {
            return nil
        }
        return String(match.output.1)
    }

    // MARK: - Private helpers

    private static func lookupTeamID(sha1: String, commonName: String) -> String? {
        guard let pemBundle = runReadOnly(["/usr/bin/security", "find-certificate", "-c", commonName, "-a", "-p"]) else {
            return nil
        }
        let certs = pemBundle.matches(of: /-----BEGIN CERTIFICATE-----[\s\S]*?-----END CERTIFICATE-----/)
            .map { String($0.output) }
        for pem in certs {
            guard let details = runReadOnly(
                ["/usr/bin/openssl", "x509", "-noout", "-fingerprint", "-sha1", "-subject"],
                input: Data(pem.utf8)
            ) else { continue }
            guard let fpMatch = details.firstMatch(of: /Fingerprint=([A-Fa-f0-9:]+)/) else { continue }
            let fp = String(fpMatch.output.1).replacingOccurrences(of: ":", with: "").uppercased()
            if fp == sha1 {
                return extractTeamID(fromSubject: details)
            }
        }
        return nil
    }

    private static func runReadOnly(_ arguments: [String], input: Data? = nil) -> String? {
        let process = Process()
        process.executableURL = URL(filePath: arguments[0])
        process.arguments = Array(arguments.dropFirst())
        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr
        if let input {
            let stdin = Pipe()
            process.standardInput = stdin
            guard (try? process.run()) != nil else { return nil }
            try? stdin.fileHandleForWriting.write(contentsOf: input)
            try? stdin.fileHandleForWriting.close()
        } else {
            guard (try? process.run()) != nil else { return nil }
        }
        let data = stdout.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        return String(decoding: data, as: UTF8.self)
    }
}
