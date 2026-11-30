import CryptoKit
import Foundation

/// Applies a validated plan to the extracted application.
public enum CodeSign {
    /// Rewrites bundle metadata, then signs every binary from the inside out.
    public static func apply(
        _ plan: SigningPlan,
        app: URL,
        workingDirectory: URL,
        identity: String,
        keychain: URL?,
        onProgress: @Sendable (String) -> Void = { _ in }
    ) throws {
        var records = plan.records
        try rewriteSharedMetadata(&records, app: app)
        var entitlementsByPath: [String: [String: PlistValue]] = [:]
        var profileByPath: [String: URL] = [:]
        for record in records {
            try prepare(record)
            entitlementsByPath[record.bundle.url.path] = record.entitlements
            profileByPath[record.bundle.url.path] = record.profile.url
        }

        // Sign all native code inside out. Never use --deep to create signatures.
        var targets = AppBundle.nestedCode(in: app)
        targets.append(contentsOf: records.map(\.bundle.url))
        let ordered = unique(targets.map(\.path))
            .sorted { $0.split(separator: "/").count > $1.split(separator: "/").count }

        for path in ordered {
            var command = ["/usr/bin/codesign", "--force", "--sign", identity,
                           "--timestamp=none", "--generate-entitlement-der"]
            if let keychain {
                command += ["--keychain", keychain.path]
            }
            if let entitlements = entitlementsByPath[path] {
                let digest = SHA256.hash(data: Data(path.utf8))
                    .map { String(format: "%02x", $0) }.joined()
                let file = workingDirectory.appendingPathComponent("\(digest).plist")
                try entitlements.write(to: file)
                command += ["--entitlements", file.path]
            }
            onProgress("簽署 \(URL(fileURLWithPath: path).lastPathComponent)…")
            try Subprocess.runChecked(command + [path], timeout: 120)
        }
        try Subprocess.runChecked(["/usr/bin/codesign", "--verify", "--deep", "--strict", app.path],
                                  timeout: 120)
    }

    /// Writes the new identity into a bundle and clears the publisher's signature.
    private static func prepare(_ record: BundleRecord) throws {
        var info = record.bundle.info
        guard record.bundle.watchHostIdentifier == nil else {
            throw ResignError("此版本尚不支援 Watch 擴充功能。")
        }
        info["CFBundleIdentifier"] = .string(record.newIdentifier)
        try info.write(to: record.bundle.url.appendingPathComponent("Info.plist"))

        let executable = record.bundle.url.appendingPathComponent(record.bundle.executableName)
        try? FileManager.default.setAttributes([.posixPermissions: 0o755],
                                               ofItemAtPath: executable.path)
        let signature = record.bundle.url.appendingPathComponent("_CodeSignature")
        try? FileManager.default.removeItem(at: signature)

        let embedded = record.bundle.url.appendingPathComponent("embedded.mobileprovision")
        try? FileManager.default.removeItem(at: embedded)
        do {
            try FileManager.default.copyItem(at: record.profile.url, to: embedded)
        } catch {
            throw ResignError("無法寫入描述檔到 \(record.bundle.name)。")
        }
    }

    /// Updates declared group references, including an embedded SideStore framework.
    ///
    /// A host can declare `ALTAppGroups` for its extensions to share; those names
    /// appear in nested `Info.plist` files that are not themselves signed targets,
    /// so they must be rewritten with the same mapping the entitlements used.
    private static func rewriteSharedMetadata(_ records: inout [BundleRecord], app: URL) throws {
        var mapping: [String: String] = [:]
        for record in records {
            let rewritten = record.entitlements[Entitlements.appGroups]?.strings ?? []
            for (original, updated) in zip(record.originalAppGroups, rewritten) {
                mapping[original] = updated
            }
        }
        let containers = ["app", "appex", "framework", "bundle"]
        for path in AppBundle.descendants(of: app) where path.lastPathComponent == "Info.plist" {
            let parent = path.deletingLastPathComponent()
            guard containers.contains(parent.pathExtension),
                  var info = try? [String: PlistValue].read(contentsOf: path),
                  let groups = info["ALTAppGroups"]?.strings else { continue }
            guard groups.allSatisfy({ mapping[$0] != nil }) else {
                throw ResignError("\(parent.lastPathComponent) 宣告了未取得許可的共享群組。")
            }
            info["ALTAppGroups"] = .array(groups.map { .string(mapping[$0]!) })
            try info.write(to: path)
        }
        // The plan's own Info dictionaries are written out below; keep them in step.
        for index in records.indices {
            guard let groups = records[index].bundle.info["ALTAppGroups"]?.strings else { continue }
            records[index].bundle.info["ALTAppGroups"] = .array(groups.map { .string(mapping[$0] ?? $0) })
        }
    }
}
