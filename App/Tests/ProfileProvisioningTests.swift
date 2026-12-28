import CryptoKit
import Foundation
import ResignKit
import Testing
@testable import SideLoading

// MARK: - Helpers

private func runTool(_ arguments: [String], input: Data? = nil) throws -> Data {
    let process = Process()
    process.executableURL = URL(filePath: arguments[0])
    process.arguments = Array(arguments.dropFirst())
    let out = Pipe()
    let err = Pipe()
    process.standardOutput = out
    process.standardError = err
    if let input {
        let stdin = Pipe()
        process.standardInput = stdin
        try process.run()
        stdin.fileHandleForWriting.write(input)
        try stdin.fileHandleForWriting.close()
    } else {
        try process.run()
    }
    let outputData = out.fileHandleForReading.readDataToEndOfFile()
    let errorData = err.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else {
        throw InstallerError(message: String(decoding: errorData, as: UTF8.self))
    }
    return outputData
}

private func makeScratchDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("sideloading-app-tests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func makeSummary(
    name: String,
    pattern: String,
    team: String = "TEAM123456",
    expiryOffsetDays: Double = 7,
    creationOffsetSeconds: Double = 0,
    appGroups: [String] = [],
    devices: Set<String> = ["DEVICE-1"],
    provisionsAllDevices: Bool = false,
    fingerprints: Set<String> = ["AABBCCDD00112233445566778899AABBCCDDEEFF"],
    now: Date = Date()
) -> ProfileSummary {
    let grants: [String: PlistValue] = [
        Entitlements.applicationIdentifier: .string("\(team).\(pattern)"),
        Entitlements.teamIdentifier: .string(team),
        Entitlements.appGroups: .array(appGroups.map { .string($0) }),
    ]
    return ProfileSummary(
        url: URL(filePath: "/tmp/\(name).mobileprovision"),
        name: name,
        team: team,
        prefix: team,
        pattern: pattern,
        expiry: now.addingTimeInterval(expiryOffsetDays * 86_400),
        creationDate: now.addingTimeInterval(creationOffsetSeconds),
        appGroups: appGroups,
        provisionsAllDevices: provisionsAllDevices,
        devices: devices,
        certificateFingerprints: fingerprints,
        grants: grants
    )
}

// MARK: - XcodeIdentityDiscovery

@Suite("Xcode 鑰匙圈憑證解析")
struct XcodeIdentityDiscoveryTests {
    @Test("從 find-identity 輸出解析開發者憑證並過濾非簽署行")
    func parsesAppleDevelopmentIdentities() {
        let sample = """
          1) AABBCCDD00112233445566778899AABBCCDDEEFF "Apple Development: Fixture User (DEV0000001)"
          2) 11223344556677889900AABBCCDDEEFF00112233 "Developer ID Application: Example Corp (CORP123456)"
          3) FFEEDDCCBBAA99887766554433221100FFEEDDCC "iPhone Developer: Legacy User (LEG0000002)"
             3 valid identities found
        """
        let parsed = XcodeIdentityDiscovery.parseIdentityListing(sample)
        #expect(parsed.count == 2)
        #expect(parsed[0].sha1 == "AABBCCDD00112233445566778899AABBCCDDEEFF")
        #expect(parsed[0].name == "Apple Development: Fixture User (DEV0000001)")
        #expect(parsed[1].sha1 == "FFEEDDCCBBAA99887766554433221100FFEEDDCC")
    }

    @Test("從 X.509 Subject 擷取 10 碼 Team ID")
    func extractsTeamIDFromSubject() {
        #expect(XcodeIdentityDiscovery.extractTeamID(
            fromSubject: "subject= /UID=123/CN=Apple Development: Fixture/OU=TEAM123456/O=Fixture/C=US"
        ) == "TEAM123456")
        #expect(XcodeIdentityDiscovery.extractTeamID(
            fromSubject: "subject=CN = Apple Development: Fixture, OU = AB12CD34EF, C = TW"
        ) == "AB12CD34EF")
        #expect(XcodeIdentityDiscovery.extractTeamID(fromSubject: "subject=CN=NoOU") == nil)
    }
}

// MARK: - CertificateInspector

@Suite("憑證資訊讀取")
struct CertificateInspectorTests {
    @Test("從 P12 擷取 Team ID 與 SHA-1 指紋")
    func extractsTeamAndFingerprintFromP12() throws {
        let dir = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let cnf = dir.appendingPathComponent("cert.cnf")
        try """
        [req]
        distinguished_name = subject
        prompt = no
        [subject]
        CN = Apple Development: Fixture User (TEST000001)
        OU = TEAM123456
        """.write(to: cnf, atomically: true, encoding: .utf8)

        let key = dir.appendingPathComponent("key.pem")
        let cert = dir.appendingPathComponent("cert.pem")
        let p12 = dir.appendingPathComponent("fixture.p12")
        let password = "fixture-secret-pass"

        _ = try runTool(["/usr/bin/openssl", "req", "-x509", "-newkey", "rsa:2048",
                         "-nodes", "-days", "1", "-config", cnf.path,
                         "-keyout", key.path, "-out", cert.path])
        _ = try runTool(["/usr/bin/openssl", "pkcs12", "-export",
                         "-inkey", key.path, "-in", cert.path,
                         "-out", p12.path, "-passout", "stdin"],
                        input: Data((password + "\n").utf8))
        let der = try runTool(["/usr/bin/openssl", "x509", "-in", cert.path, "-outform", "DER"])
        let expectedFP = Insecure.SHA1.hash(data: der)
            .map { String(format: "%02X", $0) }.joined()

        let metadata = try CertificateInspector.inspect(p12: p12, password: password)
        #expect(metadata.teamID == "TEAM123456")
        #expect(metadata.fingerprints == [expectedFP])
    }

    @Test("密碼錯誤時回報錯誤且不洩漏密碼")
    func rejectsWrongPasswordWithoutLeakingSecret() throws {
        let dir = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let key = dir.appendingPathComponent("key.pem")
        let cert = dir.appendingPathComponent("cert.pem")
        let p12 = dir.appendingPathComponent("fixture.p12")

        _ = try runTool(["/usr/bin/openssl", "req", "-x509", "-newkey", "rsa:2048",
                         "-nodes", "-days", "1", "-subj", "/CN=Fixture/OU=TEAM123456",
                         "-keyout", key.path, "-out", cert.path])
        _ = try runTool(["/usr/bin/openssl", "pkcs12", "-export",
                         "-inkey", key.path, "-in", cert.path,
                         "-out", p12.path, "-passout", "stdin"],
                        input: Data("correct-pass\n".utf8))

        let wrongSecret = "VERY_SECRET_WRONG_PASS_999"
        do {
            _ = try CertificateInspector.inspect(p12: p12, password: wrongSecret)
            Issue.record("Expected wrong password error")
        } catch {
            #expect(!error.localizedDescription.contains(wrongSecret))
        }
    }
}

// MARK: - ProfileLibrary

@Suite("Xcode 描述檔自動配對")
struct ProfileLibraryTests {
    @Test("配對主 App 與三個 Extension，略過過期並優先最新精準符合")
    func matchesMainAndExtensionsChoosingNewestNonExpiredExact() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let groups = ["group.com.user.app.sidestore", "group.com.user.app.altstore"]
        let mainGroups = groups + ["group.com.user.app.extra"]

        let expired = makeSummary(name: "expired-main", pattern: "com.user.app",
                                  expiryOffsetDays: -1, appGroups: mainGroups, now: now)
        let wildcard = makeSummary(name: "wildcard", pattern: "*",
                                   expiryOffsetDays: 30, appGroups: groups, now: now)
        let oldMain = makeSummary(name: "old-main", pattern: "com.user.app",
                                  expiryOffsetDays: 5, creationOffsetSeconds: -3600,
                                  appGroups: mainGroups, now: now)
        let newMain = makeSummary(name: "new-main", pattern: "com.user.app",
                                  expiryOffsetDays: 7, creationOffsetSeconds: 0,
                                  appGroups: mainGroups, now: now)
        let ext1 = makeSummary(name: "ext-launch", pattern: "com.user.app.LaunchAppExtension",
                               expiryOffsetDays: 7, appGroups: groups, now: now)
        let ext2 = makeSummary(name: "ext-live", pattern: "com.user.app.LiveProcess",
                               expiryOffsetDays: 7, appGroups: groups, now: now)
        let ext3 = makeSummary(name: "ext-share", pattern: "com.user.app.ShareExtension",
                               expiryOffsetDays: 7, appGroups: groups, now: now)
        let wrongDevice = makeSummary(name: "wrong-dev", pattern: "com.user.app.ShareExtension",
                                      expiryOffsetDays: 10, appGroups: groups,
                                      devices: ["OTHER-DEVICE"], now: now)

        let result = ProfileLibrary.match(
            profiles: [expired, wildcard, oldMain, newMain, ext1, ext2, ext3, wrongDevice],
            ipaRootBundleID: "com.kdt.livecontainer",
            extensionBundleIDs: [
                "com.kdt.livecontainer.LaunchAppExtension",
                "com.kdt.livecontainer.LiveProcess",
                "com.kdt.livecontainer.ShareExtension",
            ],
            preferredRootBundleID: "com.user.app",
            teamID: "TEAM123456",
            certificateFingerprints: ["AABBCCDD00112233445566778899AABBCCDDEEFF"],
            deviceUDID: "DEVICE-1",
            now: now
        )

        #expect(result.mainProfile?.name == "new-main")
        #expect(result.resolvedRootBundleID == "com.user.app")
        #expect(result.extensionProfiles["com.kdt.livecontainer.LaunchAppExtension"]?.name == "ext-launch")
        #expect(result.extensionProfiles["com.kdt.livecontainer.LiveProcess"]?.name == "ext-live")
        #expect(result.extensionProfiles["com.kdt.livecontainer.ShareExtension"]?.name == "ext-share")
        #expect(result.missingExtensions.isEmpty)
        #expect(!result.certificateMismatch)
        #expect(result.sharedAppGroups == groups)
    }

    @Test("未指定 Root Bundle ID 時自動選擇涵蓋最多 Extension 的主描述檔")
    func infersBestRootBundleIDWhenUnset() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let unrelated = makeSummary(name: "other", pattern: "com.other.solo",
                                    expiryOffsetDays: 30, now: now)
        let main = makeSummary(name: "lc-main", pattern: "com.user.lc",
                               expiryOffsetDays: 7, now: now)
        let ext = makeSummary(name: "lc-ext", pattern: "com.user.lc.ShareExtension",
                              expiryOffsetDays: 7, now: now)

        let result = ProfileLibrary.match(
            profiles: [unrelated, main, ext],
            ipaRootBundleID: "com.kdt.livecontainer",
            extensionBundleIDs: ["com.kdt.livecontainer.ShareExtension"],
            preferredRootBundleID: nil,
            deviceUDID: "DEVICE-1",
            now: now
        )

        #expect(result.mainProfile?.name == "lc-main")
        #expect(result.resolvedRootBundleID == "com.user.lc")
        #expect(result.extensionProfiles["com.kdt.livecontainer.ShareExtension"]?.name == "lc-ext")
    }

    @Test("偵測描述檔憑證與所選憑證指紋不符")
    func detectsCertificateMismatch() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let main = makeSummary(name: "main", pattern: "com.user.app",
                               fingerprints: ["1111111111111111111111111111111111111111"], now: now)
        let result = ProfileLibrary.match(
            profiles: [main],
            ipaRootBundleID: "com.orig.app",
            extensionBundleIDs: [],
            preferredRootBundleID: "com.user.app",
            certificateFingerprints: ["2222222222222222222222222222222222222222"],
            deviceUDID: "DEVICE-1",
            now: now
        )
        #expect(result.mainProfile?.name == "main")
        #expect(result.certificateMismatch)
    }

    @Test("智慧建議 App Group 對照並保留既有有效設定")
    func suggestsAppGroupMappingsBySuffixAndPreservesValidExisting() {
        let declared = ["group.com.SideStore.SideStore", "group.com.rileytestut.AltStore"]
        let available = ["group.com.user.app.altstore", "group.com.user.app.sidestore"]

        let suggested = ProfileLibrary.suggestedAppGroupMappings(
            declared: declared,
            available: available
        )
        #expect(suggested["group.com.SideStore.SideStore"] == "group.com.user.app.sidestore")
        #expect(suggested["group.com.rileytestut.AltStore"] == "group.com.user.app.altstore")

        let custom = ProfileLibrary.suggestedAppGroupMappings(
            declared: declared,
            available: available + ["group.com.user.app.custom"],
            existing: ["group.com.SideStore.SideStore": "group.com.user.app.custom"]
        )
        #expect(custom["group.com.SideStore.SideStore"] == "group.com.user.app.custom")
        #expect(custom["group.com.rileytestut.AltStore"] == "group.com.user.app.altstore")
    }

    @Test("依新 Bundle ID 推導預設目標 App Group 名稱")
    func derivesDefaultAppGroupIdentifier() {
        #expect(ProfileLibrary.defaultAppGroupIdentifier(
            for: "group.com.SideStore.SideStore",
            rootBundleID: "com.user.app"
        ) == "group.com.user.app.sidestore")
        #expect(ProfileLibrary.defaultAppGroupIdentifier(
            for: "group.com.rileytestut.AltStore",
            rootBundleID: "com.user.app"
        ) == "group.com.user.app.altstore")
    }
}

// MARK: - XcodeProfileProvisioner

@Suite("Xcode 背景描述檔專案生成")
struct XcodeProfileProvisionerTests {
    @Test("組裝 Target 時套用 App Groups 並移除略過權限與簽署系統鍵")
    func buildsTargetsWithMappedGroupsAndFilteredEntitlements() throws {
        let bundles: [BundleEntitlementDetail] = [
            BundleEntitlementDetail(
                name: "LiveProcess.appex",
                bundleID: "com.kdt.livecontainer.LiveProcess",
                isApplication: false,
                extensionPointIdentifier: "com.apple.extensionkit.extension-point",
                appGroups: ["group.com.SideStore.SideStore"],
                entitlements: [
                    Entitlements.applicationIdentifier: .string("OLDTEAM123.com.kdt.livecontainer.LiveProcess"),
                    Entitlements.teamIdentifier: .string("OLDTEAM123"),
                    "get-task-allow": .boolean(true),
                    Entitlements.keychainGroups: .array([.string("OLDTEAM123.com.kdt.livecontainer.shared")]),
                    Entitlements.appGroups: .array([.string("group.com.SideStore.SideStore")]),
                    "com.apple.developer.healthkit": .boolean(true),
                    "com.apple.developer.kernel.increased-memory-limit": .boolean(true),
                ]
            ),
            BundleEntitlementDetail(
                name: "LiveContainer.app",
                bundleID: "com.kdt.livecontainer",
                isApplication: true,
                extensionPointIdentifier: nil,
                appGroups: ["group.com.SideStore.SideStore", "group.com.rileytestut.AltStore"],
                entitlements: [
                    Entitlements.appGroups: .array([
                        .string("group.com.SideStore.SideStore"),
                        .string("group.com.rileytestut.AltStore"),
                    ]),
                    "com.apple.developer.healthkit": .boolean(true),
                    "com.apple.developer.healthkit.access": .array([.string("health-records")]),
                    "com.apple.developer.kernel.increased-memory-limit": .boolean(true),
                ]
            ),
        ]

        let targets = XcodeProfileProvisioner.buildTargets(
            from: bundles,
            ipaRootBundleID: "com.kdt.livecontainer",
            newRootBundleID: "com.user.app",
            appGroups: [
                "group.com.SideStore.SideStore": "group.com.user.app.sidestore",
                "group.com.rileytestut.AltStore": "group.com.user.app.altstore",
            ],
            omitting: ["increased-memory", "health-records"]
        )

        #expect(targets.count == 2)
        let mainCandidate = targets.first(where: \.isApplication)
        let extCandidate = targets.first(where: { !$0.isApplication })
        let main = try #require(mainCandidate)
        let ext = try #require(extCandidate)

        #expect(main.bundleID == "com.user.app")
        #expect(main.entitlements["com.apple.developer.healthkit"] == .boolean(true))
        #expect(main.entitlements["com.apple.developer.healthkit.access"] == nil)
        #expect(main.entitlements["com.apple.developer.kernel.increased-memory-limit"] == nil)
        #expect(main.entitlements[Entitlements.appGroups] == .array([
            .string("group.com.user.app.sidestore"),
            .string("group.com.user.app.altstore"),
        ]))

        #expect(ext.bundleID == "com.user.app.LiveProcess")
        #expect(ext.entitlements[Entitlements.applicationIdentifier] == nil)
        #expect(ext.entitlements[Entitlements.teamIdentifier] == nil)
        #expect(ext.entitlements[Entitlements.keychainGroups] == nil)
        #expect(ext.entitlements["get-task-allow"] == nil)
        #expect(ext.entitlements[Entitlements.appGroups] == .array([.string("group.com.user.app.sidestore")]))
    }

    @Test("產生合法的暫存 Xcode 專案、Entitlements 與 Scheme")
    func generatesValidStubXcodeProject() throws {
        let dir = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let request = ProvisionRequest(
            rootBundleID: "com.user.app",
            teamID: "TEAM123456",
            minimumOS: "15.0",
            targets: [
                ProvisionTarget(
                    name: "ShareExtension",
                    bundleID: "com.user.app.ShareExtension",
                    isApplication: false,
                    extensionPointIdentifier: "com.apple.share-services",
                    entitlements: [
                        Entitlements.appGroups: .array([.string("group.com.user.app.sidestore")]),
                    ]
                ),
                ProvisionTarget(
                    name: "LiveContainer",
                    bundleID: "com.user.app",
                    isApplication: true,
                    extensionPointIdentifier: nil,
                    entitlements: [
                        Entitlements.appGroups: .array([.string("group.com.user.app.sidestore")]),
                        "com.apple.developer.healthkit": .boolean(true),
                    ]
                ),
            ],
            deviceUDID: "DEVICE-1"
        )

        let generated = try XcodeProfileProvisioner.generateProject(for: request, in: dir)
        let pbxproj = generated.projectURL.appendingPathComponent("project.pbxproj")
        #expect(FileManager.default.fileExists(atPath: pbxproj.path))

        _ = try runTool(["/usr/bin/plutil", "-lint", pbxproj.path])

        let text = try String(contentsOf: pbxproj, encoding: .utf8)
        #expect(text.contains("DEVELOPMENT_TEAM = TEAM123456;"))
        #expect(text.contains("CODE_SIGN_STYLE = Automatic;"))
        #expect(text.contains("com.user.app"))
        #expect(text.contains("com.user.app.ShareExtension"))

        let mainEntURL = try #require(generated.entitlementFiles["com.user.app"])
        let mainEnt = try [String: PlistValue].read(contentsOf: mainEntURL)
        #expect(mainEnt["com.apple.developer.healthkit"] == .boolean(true))

        let extInfoURL = try #require(generated.extensionInfoPlists["com.user.app.ShareExtension"])
        let extInfo = try [String: PlistValue].read(contentsOf: extInfoURL)
        #expect(extInfo["NSExtension"]?.dictionary?["NSExtensionPointIdentifier"]?.string == "com.apple.share-services")

        let schemeURL = generated.projectURL
            .appendingPathComponent("xcshareddata/xcschemes/\(generated.schemeName).xcscheme")
        #expect(FileManager.default.fileExists(atPath: schemeURL.path))
    }

    @Test("xcodebuild 參數只做 build 不安裝，並啟用自動描述檔更新")
    func buildsSafeXcodebuildArguments() {
        let project = URL(filePath: "/tmp/Stub.xcodeproj")
        let derived = URL(filePath: "/tmp/Derived")

        let withDevice = XcodeProfileProvisioner.buildXcodebuildArguments(
            projectURL: project,
            schemeName: "StubApp",
            derivedDataURL: derived,
            deviceUDID: "00008130-TEST"
        )
        #expect(withDevice.contains("-allowProvisioningUpdates"))
        #expect(withDevice.contains("-allowProvisioningDeviceRegistration"))
        #expect(withDevice.contains("id=00008130-TEST"))
        #expect(withDevice.last == "build")
        #expect(!withDevice.contains("install"))
        #expect(!withDevice.contains("test"))

        let generic = XcodeProfileProvisioner.buildXcodebuildArguments(
            projectURL: project,
            schemeName: "StubApp",
            derivedDataURL: derived,
            deviceUDID: nil
        )
        #expect(generic.contains("generic/platform=iOS"))
    }

    @Test("整理常見的 xcodebuild 簽署失敗訊息並保留原始系統錯誤")
    func summarizesXcodebuildSigningErrors() {
        let noAccount = "error: No Account for Team \"TEAM123456\". Add a new account in Settings."
        let noAccountMsg = XcodeProfileProvisioner.summarizeError(from: noAccount)
        #expect(noAccountMsg.contains("Xcode"))
        #expect(noAccountMsg.contains("No Account for Team \"TEAM123456\""))

        let bundleConflict = "error: Failed to register bundle identifier: The app identifier \"com.user.app\" cannot be registered."
        let conflictMsg = XcodeProfileProvisioner.summarizeError(from: bundleConflict)
        #expect(conflictMsg.contains("Bundle ID"))
        #expect(conflictMsg.contains("Failed to register bundle identifier"))

        let maxDevices = """
        /tmp/Stub.xcodeproj: error: Your development team has reached the maximum number of registered iPhone devices. (in target 'StubApp' from project 'Stub')
        /tmp/Stub.xcodeproj: error: Your development team has reached the maximum number of registered iPhone devices. (in target 'StubApp' from project 'Stub')
        /tmp/Stub.xcodeproj: error: No profiles for 'com.user.app' were found
        """
        let maxDevicesMsg = XcodeProfileProvisioner.summarizeError(from: maxDevices)
        #expect(maxDevicesMsg.contains("上限"))
        #expect(maxDevicesMsg.contains("maximum number of registered iPhone devices"))
        #expect(maxDevicesMsg.contains("No profiles for 'com.user.app' were found"))
    }

    @Test("子行程輸出超過 64 KB 時不會因 Pipe 緩衝區滿而死鎖")
    func handlesLargeSubprocessOutputWithoutPipeDeadlock() async throws {
        let dir = try makeScratchDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }

        let provisioner = XcodeProfileProvisioner()
        let (status, output) = try await provisioner.runProcess(
            executableURL: URL(filePath: "/usr/bin/perl"),
            arguments: ["-e", "print STDOUT 'A' x 262144; print STDERR 'B' x 65536;"],
            outputDirectory: dir,
            timeoutSeconds: 10
        )

        #expect(status == 0)
        #expect(output.count == 262_144 + 65_536)
    }
}

// MARK: - PreferencesStore

@Suite("本機常用設定保存")
struct PreferencesStoreTests {
    @Test("保存與讀取非機密設定，且依 IPA 區隔 App Groups 與略過權限")
    func persistsNonSecretPreferencesPerIPA() {
        let suite = "local.sideloading.tests.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }

        let store = PreferencesStore(suiteName: suite)
        store.saveSigningMode(.xcodeAutomatic)
        store.saveSelectedIdentitySHA1("AABBCCDD00112233445566778899AABBCCDDEEFF")
        store.saveCertificatePath("/tmp/fixture.p12")
        store.saveBundleIdentifier("com.user.app")
        store.saveTeamID("TEAM123456")
        store.saveAppGroupMappings(
            ["group.old.a": "group.new.a"],
            for: "com.kdt.livecontainer"
        )
        store.saveOmittedCapabilities(["increased-memory"], for: "com.kdt.livecontainer")

        #expect(store.loadSigningMode() == .xcodeAutomatic)
        #expect(store.loadSelectedIdentitySHA1() == "AABBCCDD00112233445566778899AABBCCDDEEFF")
        #expect(store.loadCertificatePath() == "/tmp/fixture.p12")
        #expect(store.loadBundleIdentifier() == "com.user.app")
        #expect(store.loadTeamID() == "TEAM123456")
        #expect(store.loadAppGroupMappings(for: "com.kdt.livecontainer") == ["group.old.a": "group.new.a"])
        #expect(store.loadAppGroupMappings(for: "com.other.app").isEmpty)
        #expect(store.loadOmittedCapabilities(for: "com.kdt.livecontainer") == ["increased-memory"])
    }
}
