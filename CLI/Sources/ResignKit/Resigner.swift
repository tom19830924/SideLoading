import Foundation

/// What a completed re-signing produced.
public struct ResignResult: Codable, Sendable {
    public let output: String
    public let bundleID: String
    public let name: String
    public let minimumOS: String
    public let requiresDeveloperMode: Bool
    public let expires: String
    public let extensionCount: Int
}

/// One extension found inside an IPA.
public struct ExtensionSummary: Codable, Sendable {
    public let name: String
    public let bundleID: String
}

/// What an IPA declares, read without modifying it.
public struct IPAInspection: Codable, Sendable {
    public let name: String
    public let bundleID: String
    public let version: String
    public let minimumOS: String
    public let size: Int64
    public let extensionCount: Int
    public let extensions: [ExtensionSummary]
    public let healthRecordsRequested: Bool
    public let optionalCapabilities: [CapabilityRequest]
    public let encrypted: Bool
    public let fileName: String
}

public enum Resigner {
    /// Chooses a sibling output path without overwriting an earlier signed archive.
    public static func outputPath(for source: URL, requested: URL? = nil, force: Bool = false) -> URL {
        if let requested { return requested.absoluteURL }
        let source = source.absoluteURL
        let stem = source.deletingPathExtension().lastPathComponent
        var candidate = source.deletingLastPathComponent().appendingPathComponent("\(stem)-signed.ipa")
        var index = 2
        while !force, exists(candidate) {
            candidate = source.deletingLastPathComponent()
                .appendingPathComponent("\(stem)-signed-\(index).ipa")
            index += 1
        }
        return candidate
    }

    /// Checks the inputs and the output location before any work begins.
    public static func checkPaths(
        source: URL, certificate: URL, profile: URL, output: URL,
        extensionProfiles: [String: URL] = [:], force: Bool = false
    ) throws {
        try checkPaths(source: source, certificate: Optional(certificate), profile: profile,
                       output: output, extensionProfiles: extensionProfiles, force: force)
    }

    /// Checks inputs and output when signing with an existing keychain identity (no P12 file).
    public static func checkPaths(
        source: URL, profile: URL, output: URL,
        extensionProfiles: [String: URL] = [:], force: Bool = false
    ) throws {
        try checkPaths(source: source, certificate: nil, profile: profile,
                       output: output, extensionProfiles: extensionProfiles, force: force)
    }

    private static func checkPaths(
        source: URL, certificate: URL?, profile: URL, output: URL,
        extensionProfiles: [String: URL] = [:], force: Bool = false
    ) throws {
        var inputs = [source, profile] + extensionProfiles.values.sorted { $0.path < $1.path }
        if let certificate { inputs.insert(certificate, at: 1) }
        for path in inputs {
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: path.path, isDirectory: &isDirectory),
                  !isDirectory.boolValue else {
                throw ResignError("找不到輸入檔案：\(path.path)")
            }
        }
        guard source.pathExtension.lowercased() == "ipa" else {
            throw ResignError("輸入檔案必須是 .ipa。")
        }
        if let certificate {
            guard ["p12", "pfx"].contains(certificate.pathExtension.lowercased()) else {
                throw ResignError("請提供包含憑證與私鑰的 .p12 或 .pfx。")
            }
        }
        let target = output.absoluteURL
        guard target.pathExtension.lowercased() == "ipa" else {
            throw ResignError("輸出檔名必須以 .ipa 結尾。")
        }
        var parentIsDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: target.deletingLastPathComponent().path,
                                             isDirectory: &parentIsDirectory),
              parentIsDirectory.boolValue else {
            throw ResignError("輸出資料夾不存在：\(target.deletingLastPathComponent().path)")
        }
        guard !isSymbolicLink(target) else {
            throw ResignError("輸出路徑不能是符號連結。")
        }
        let resolved = target.resolvingSymlinksInPath().standardizedFileURL.path
        for path in inputs where path.resolvingSymlinksInPath().standardizedFileURL.path == resolved {
            throw ResignError("輸出路徑不能覆蓋 IPA、憑證或描述檔原始檔。")
        }
        if FileManager.default.fileExists(atPath: target.path) {
            var isDirectory: ObjCBool = false
            _ = FileManager.default.fileExists(atPath: target.path, isDirectory: &isDirectory)
            guard force, !isDirectory.boolValue else {
                throw ResignError("輸出檔案已存在；請改用其他檔名，或加上 --force 覆蓋既有輸出。")
            }
        }
    }

    // MARK: - Inspection

    /// Reads what an IPA declares, leaving the original untouched.
    public static func inspect(_ source: URL) throws -> IPAInspection {
        let work = try scratchDirectory()
        defer { try? FileManager.default.removeItem(at: work) }
        let app = try IPAArchive.extract(source, into: work)
        let bundles = try AppBundle.all(in: app)
        guard let application = bundles.last else {
            throw ResignError("IPA 的 Payload 必須包含一個主要 .app。")
        }
        var encrypted = false
        for bundle in bundles where try MachO.isEncrypted(bundle.executable) {
            encrypted = true
        }
        let requests = try bundles.map { (bundle: $0.name, values: try Entitlements.read(from: $0.url)) }
        let capabilities = Entitlements.optionalCapabilities(in: requests)
        let size = (try? source.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        return IPAInspection(
            name: application.displayName,
            bundleID: application.identifier,
            version: application.version,
            minimumOS: application.info["MinimumOSVersion"]?.string ?? "—",
            size: Int64(size),
            extensionCount: bundles.count - 1,
            extensions: bundles.dropLast().map {
                ExtensionSummary(name: $0.displayName, bundleID: $0.identifier)
            },
            healthRecordsRequested: capabilities.contains { $0.id == "health-records" },
            optionalCapabilities: capabilities,
            encrypted: encrypted,
            fileName: source.lastPathComponent)
    }

    // MARK: - Re-signing

    private enum SigningCredential {
        case pkcs12(certificate: URL, password: String)
        case existingIdentity(sha1: String, keychain: URL?)
    }

    public static func resign(
        source: URL,
        certificate: URL,
        profile: URL,
        output requestedOutput: URL? = nil,
        password: String = "",
        extensionProfiles: [String: URL] = [:],
        bundleIdentifier: String? = nil,
        appGroups: [String: String] = [:],
        omitting omissions: Set<String> = [],
        device: String? = nil,
        force: Bool = false,
        /// Chooses the signing certificate. Injectable so a test can drive a
        /// self-signed fixture, which `security find-identity -v` filters out
        /// because it is deliberately untrusted.
        selectIdentity: @Sendable (URL, [ProvisioningProfile]) throws -> String = SigningPlan.selectIdentity,
        onProgress: @Sendable (String) -> Void = { _ in }
    ) throws -> ResignResult {
        try performResign(
            source: source,
            credential: .pkcs12(certificate: certificate, password: password),
            profile: profile,
            output: requestedOutput,
            extensionProfiles: extensionProfiles,
            bundleIdentifier: bundleIdentifier,
            appGroups: appGroups,
            omitting: omissions,
            device: device,
            force: force,
            selectIdentity: selectIdentity,
            onProgress: onProgress)
    }

    /// Re-signs an IPA using an identity already present in a keychain.
    ///
    /// Pass `keychain: nil` to sign with an identity from the user's keychain search list
    /// without modifying any keychain, or a throwaway keychain URL for isolated tests.
    public static func resignUsingIdentity(
        source: URL,
        identity: String,
        keychain: URL? = nil,
        profile: URL,
        output requestedOutput: URL? = nil,
        extensionProfiles: [String: URL] = [:],
        bundleIdentifier: String? = nil,
        appGroups: [String: String] = [:],
        omitting omissions: Set<String> = [],
        device: String? = nil,
        force: Bool = false,
        onProgress: @Sendable (String) -> Void = { _ in }
    ) throws -> ResignResult {
        let normalized = identity.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard normalized.wholeMatch(of: /[A-F0-9]{40}/) != nil else {
            throw ResignError("簽署憑證指紋格式無效，請重新選擇有效的本機鑰匙圈憑證。")
        }
        return try performResign(
            source: source,
            credential: .existingIdentity(sha1: normalized, keychain: keychain),
            profile: profile,
            output: requestedOutput,
            extensionProfiles: extensionProfiles,
            bundleIdentifier: bundleIdentifier,
            appGroups: appGroups,
            omitting: omissions,
            device: device,
            force: force,
            selectIdentity: SigningPlan.selectIdentity,
            onProgress: onProgress)
    }

    private static func performResign(
        source: URL,
        credential: SigningCredential,
        profile: URL,
        output requestedOutput: URL?,
        extensionProfiles: [String: URL],
        bundleIdentifier: String?,
        appGroups: [String: String],
        omitting omissions: Set<String>,
        device: String?,
        force: Bool,
        selectIdentity: @Sendable (URL, [ProvisioningProfile]) throws -> String,
        onProgress: @Sendable (String) -> Void
    ) throws -> ResignResult {
        let output = outputPath(for: source, requested: requestedOutput, force: force)
        let certificateURL: URL?
        switch credential {
        case .pkcs12(let certificate, _): certificateURL = certificate
        case .existingIdentity: certificateURL = nil
        }
        try checkPaths(source: source, certificate: certificateURL, profile: profile,
                       output: output, extensionProfiles: extensionProfiles, force: force)
        try Entitlements.validatedOmissions(omissions)

        let work = try scratchDirectory()
        defer { try? FileManager.default.removeItem(at: work) }
        let archiveRoot = work.appendingPathComponent("archive")
        let signingWork = work.appendingPathComponent("signing")
        for directory in [archiveRoot, signingWork] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }

        onProgress("建立 IPA 工作副本並檢查內容…")
        // Work from a copy so the source cannot change under us mid-operation.
        let workingCopy = work.appendingPathComponent("input.ipa")
        try FileManager.default.copyItem(at: source, to: workingCopy)
        let app = try IPAArchive.extract(workingCopy, into: archiveRoot)

        var minimumOS = "0"
        for bundle in try AppBundle.all(in: app) {
            if versionIsOlder(minimumOS, than: bundle.minimumOS) {
                minimumOS = bundle.minimumOS
            }
            if try MachO.isEncrypted(bundle.executable) {
                throw ResignError("IPA 的執行檔受到加密保護，請提供開發者發佈的未加密版本。")
            }
        }

        onProgress("檢查描述檔、Bundle ID 與權限…")
        let plan = try SigningPlan.make(app: app, profile: profile,
                                        extensionProfiles: extensionProfiles,
                                        bundleIdentifier: bundleIdentifier,
                                        appGroups: appGroups, omitting: omissions, device: device)
        for record in plan.records {
            onProgress("\(record.bundle.identifier) → \(record.newIdentifier)")
        }
        for identifier in omissions.sorted() {
            if let capability = Entitlements.optional.first(where: { $0.id == identifier }) {
                onProgress("略過權限：\(capability.title)")
            }
        }

        switch credential {
        case .pkcs12(let certificate, let password):
            onProgress("匯入暫存鑰匙圈並使用 codesign 重簽…")
            let keychain = try SigningKeychain(at: work.appendingPathComponent("signing.keychain-db"),
                                               certificate: certificate, password: password)
            defer { keychain.destroy() }
            let identity = try selectIdentity(keychain.url, plan.records.map(\.profile))
            try validateCertificate(identity, in: plan, device: device)
            try CodeSign.apply(plan, app: app, workingDirectory: signingWork,
                               identity: identity, keychain: keychain.url, onProgress: onProgress)
            keychain.destroy()
        case .existingIdentity(let identity, let keychain):
            onProgress("使用本機鑰匙圈憑證與 codesign 重簽…")
            try validateCertificate(identity, in: plan, device: device)
            try CodeSign.apply(plan, app: app, workingDirectory: signingWork,
                               identity: identity, keychain: keychain, onProgress: onProgress)
        }

        onProgress("簽章檢查通過，封裝 IPA…")
        try publish(archiveRoot, to: output, force: force)

        let application = plan.application
        return ResignResult(
            output: output.absoluteURL.path,
            bundleID: application.newIdentifier,
            name: application.bundle.displayName,
            minimumOS: minimumOS,
            requiresDeveloperMode: application.entitlements["get-task-allow"]?.isTruthy ?? false,
            expires: iso8601(plan.expiry),
            extensionCount: plan.extensionCount)
    }

    private static func validateCertificate(_ identity: String, in plan: SigningPlan, device: String?) throws {
        for record in plan.records {
            do {
                try record.profile.validate(identifier: record.newIdentifier, device: device,
                                            desired: record.entitlements, certificate: identity)
            } catch let error as ResignError {
                throw ResignError("\(record.bundle.name)：\(error.message)")
            }
        }
    }

    // MARK: - Publishing

    /// Packs into a temporary file and publishes only a complete archive.
    private static func publish(_ root: URL, to target: URL, force: Bool) throws {
        let temporary = target.deletingLastPathComponent()
            .appendingPathComponent(".sideload-resigned-\(UUID().uuidString).ipa")
        defer { try? FileManager.default.removeItem(at: temporary) }
        try IPAArchive.pack(root, to: temporary)
        if force {
            _ = try? FileManager.default.removeItem(at: target)
            try FileManager.default.moveItem(at: temporary, to: target)
            return
        }
        // Publish without overwriting: a hard link fails if the target exists.
        if link(temporary.path, target.path) == 0 { return }
        let linkError = errno
        guard linkError == EPERM || linkError == EACCES else {
            throw failure(linkError, target)
        }
        // Some volumes deny hard links but allow an exclusive rename.
        let renameExclusive: UInt32 = 0x0000_0004  // RENAME_EXCL
        if renamex_np(temporary.path, target.path, renameExclusive) == 0 { return }
        throw failure(errno, target)
    }

    private static func failure(_ code: Int32, _ target: URL) -> ResignError {
        code == EEXIST
            ? ResignError("輸出檔案已存在，未覆蓋；請改用其他檔名或 --force。")
            : ResignError("無法寫入輸出檔案：\(String(cString: strerror(code)))")
    }

    // MARK: - Helpers

    private static func scratchDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("sideload-resign-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private static func exists(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path) || isSymbolicLink(url)
    }

    private static func isSymbolicLink(_ url: URL) -> Bool {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType)
            == FileAttributeType.typeSymbolicLink
    }

    /// Matches the format the Python implementation emitted, down to the offset.
    static func iso8601(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        return formatter.string(from: date) + "+00:00"
    }
}
