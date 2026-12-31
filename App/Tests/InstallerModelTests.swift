import Foundation
import ResignKit
import Testing
@testable import SideLoading

@MainActor
struct InstallerModelTests {
    @Test func requiresIPADeviceCertificateAndProfileWithoutXcodeIdentity() {
        let model = InstallerModel()
        model.environment = EnvironmentStatus(runtimeReady: true, devices: [
            Device(id: "DEVICE", name: "Fixture", model: "iPhone", osVersion: "26.0", available: true,
                   connected: true, developerMode: "enabled", transport: "USB")], warnings: [])
        #expect(!model.canInstall)
        model.ipa = IPAInfo(name: "Fixture", bundleID: "example.fixture", version: "1.0", minimumOS: "17.0", size: 100,
                           extensionCount: 0, extensions: [], healthRecordsRequested: false, optionalCapabilities: [],
                           encrypted: false, fileName: "Fixture.ipa")
        model.ipaURL = URL(filePath: "/tmp/Fixture.ipa")
        model.selectedDeviceID = "DEVICE"
        #expect(!model.canInstall)
        model.certificateURL = URL(filePath: "/tmp/Fixture.p12")
        #expect(!model.canInstall)
        model.profileURL = URL(filePath: "/tmp/Fixture.mobileprovision")
        #expect(model.canInstall)
        model.isBusy = true
        #expect(!model.canInstall)
    }

    @Test func reimportClearsExtensionProfilesAndReportsInvalidIPA() async {
        let model = InstallerModel()
        model.extensionProfiles = ["example.widget": URL(filePath: "/tmp/Widget.mobileprovision")]
        await model.importIPA(URL(filePath: "/tmp/nonexistent-model-test.ipa"))
        #expect(model.extensionProfiles.isEmpty)
        #expect(model.ipa == nil)
        #expect(model.errorMessage?.contains("請選擇有效的 .ipa") == true)
        #expect(!model.isBusy)
    }

    @Test func xcodeAutomaticModeCanInstallWithKeychainIdentityWithoutP12() async {
        let suite = "local.sideloading.modeltests.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }

        let identity = SigningIdentityOption(
            sha1: "AABBCCDD00112233445566778899AABBCCDDEEFF",
            name: "Apple Development: Fixture (DEV0000001)",
            teamID: "TEAM123456"
        )
        let model = InstallerModel(
            preferences: PreferencesStore(suiteName: suite),
            profileDirectories: [],
            xcodeAvailableProvider: { true },
            identityDiscoveryProvider: { [identity] }
        )
        await model.refreshXcodeEnvironment()

        #expect(model.xcodeAvailable)
        #expect(model.signingMode == .xcodeAutomatic)
        #expect(model.selectedIdentity == identity)
        #expect(model.teamID == "TEAM123456")

        model.environment = EnvironmentStatus(runtimeReady: true, devices: [
            Device(id: "DEVICE", name: "Fixture", model: "iPhone", osVersion: "26.0", available: true,
                   connected: true, developerMode: "enabled", transport: "USB")], warnings: [])
        model.ipa = IPAInfo(name: "Fixture", bundleID: "example.fixture", version: "1.0", minimumOS: "17.0", size: 100,
                            extensionCount: 0, extensions: [], healthRecordsRequested: false, optionalCapabilities: [],
                            encrypted: false, fileName: "Fixture.ipa")
        model.ipaURL = URL(filePath: "/tmp/Fixture.ipa")
        model.selectedDeviceID = "DEVICE"
        model.profileURL = URL(filePath: "/tmp/Fixture.mobileprovision")

        // No P12 certificate needed in Xcode automatic mode.
        #expect(model.certificateURL == nil)
        #expect(model.canInstall)
    }

    @Test func fallsBackToManualModeWhenFullXcodeIsUnavailable() async {
        let suite = "local.sideloading.modeltests.\(UUID().uuidString)"
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }

        let model = InstallerModel(
            preferences: PreferencesStore(suiteName: suite),
            profileDirectories: [],
            xcodeAvailableProvider: { false },
            identityDiscoveryProvider: { [] }
        )
        model.signingMode = .xcodeAutomatic
        await model.refreshXcodeEnvironment()

        #expect(!model.xcodeAvailable)
        #expect(model.signingMode == .manualP12)
        #expect(!model.canProvisionWithXcode)
    }

    @Test func applyProfileMatchPopulatesProfilesAppGroupsAndSuggestions() {
        let now = Date()
        let groups = ["group.com.user.app.sidestore", "group.com.user.app.altstore"]
        let main = ProfileSummary(
            url: URL(filePath: "/tmp/main.mobileprovision"),
            name: "iOS Team Provisioning Profile: com.user.app",
            team: "TEAM123456",
            prefix: "TEAM123456",
            pattern: "com.user.app",
            expiry: now.addingTimeInterval(7 * 86_400),
            creationDate: now,
            appGroups: groups,
            provisionsAllDevices: false,
            devices: ["DEVICE"],
            certificateFingerprints: ["AABBCCDD00112233445566778899AABBCCDDEEFF"],
            grants: [
                Entitlements.applicationIdentifier: .string("TEAM123456.com.user.app"),
                Entitlements.appGroups: .array(groups.map { .string($0) }),
            ]
        )
        let ext = ProfileSummary(
            url: URL(filePath: "/tmp/share.mobileprovision"),
            name: "iOS Team Provisioning Profile: com.user.app.ShareExtension",
            team: "TEAM123456",
            prefix: "TEAM123456",
            pattern: "com.user.app.ShareExtension",
            expiry: now.addingTimeInterval(7 * 86_400),
            creationDate: now,
            appGroups: groups,
            provisionsAllDevices: false,
            devices: ["DEVICE"],
            certificateFingerprints: ["AABBCCDD00112233445566778899AABBCCDDEEFF"],
            grants: [
                Entitlements.applicationIdentifier: .string("TEAM123456.com.user.app.ShareExtension"),
                Entitlements.appGroups: .array(groups.map { .string($0) }),
            ]
        )

        let model = InstallerModel()
        model.ipa = IPAInfo(
            name: "LiveContainer",
            bundleID: "com.kdt.livecontainer",
            version: "3.8.0",
            minimumOS: "15.0",
            size: 100,
            extensionCount: 1,
            extensions: [ExtensionInfo(name: "ShareExtension", bundleID: "com.kdt.livecontainer.ShareExtension")],
            healthRecordsRequested: false,
            optionalCapabilities: [],
            encrypted: false,
            fileName: "LiveContainer.ipa"
        )
        model.declaredAppGroups = ["group.com.SideStore.SideStore", "group.com.rileytestut.AltStore"]

        let match = ProfileMatchResult(
            mainProfile: main,
            extensionProfiles: ["com.kdt.livecontainer.ShareExtension": ext],
            resolvedRootBundleID: "com.user.app",
            sharedAppGroups: groups,
            missingExtensions: [],
            certificateMismatch: false,
            teamID: "TEAM123456"
        )
        model.applyProfileMatch(match)

        #expect(model.profileURL == main.url)
        #expect(model.extensionProfiles["com.kdt.livecontainer.ShareExtension"] == ext.url)
        #expect(model.bundleIdentifier == "com.user.app")
        #expect(model.teamID == "TEAM123456")
        #expect(model.availableAppGroups == groups)
        #expect(model.resolvedAppGroups()["group.com.SideStore.SideStore"] == "group.com.user.app.sidestore")
        #expect(model.resolvedAppGroups()["group.com.rileytestut.AltStore"] == "group.com.user.app.altstore")
    }

    @Test func resolvedAppGroupsMergesStructuredAndAdvancedLines() {
        let model = InstallerModel()
        model.appGroupMappings = "group.old.a=group.new.fromText\ngroup.old.b=group.new.b"
        model.appGroupSelection = ["group.old.a": "group.new.fromPicker"]

        let merged = model.resolvedAppGroups()
        #expect(merged["group.old.a"] == "group.new.fromPicker")
        #expect(merged["group.old.b"] == "group.new.b")
    }

    @Test func provisioningAccountSummaryReflectsActiveModeAndTeam() {
        let model = InstallerModel()
        #expect(model.provisioningAccountSummary == nil)

        model.xcodeAvailable = true
        model.signingMode = .manualP12
        model.teamID = "team123456"
        #expect(model.provisioningAccountSummary == "將使用 Team：TEAM123456")

        let identity = SigningIdentityOption(
            sha1: "AABBCCDD00112233445566778899AABBCCDDEEFF",
            name: "Apple Development: Fixture",
            teamID: "TEAM123456"
        )
        model.keychainIdentities = [identity]
        model.selectedIdentitySHA1 = identity.sha1
        model.signingMode = .xcodeAutomatic
        #expect(model.provisioningAccountSummary?.contains("Apple Development: Fixture") == true)
        #expect(model.provisioningAccountSummary?.contains("TEAM123456") == true)
    }

    @Test func clearLogsEmptiesAllRecordedLogs() {
        let model = InstallerModel()
        model.logs = ["第一筆紀錄", "第二筆紀錄"]
        #expect(!model.logs.isEmpty)

        model.clearLogs()
        #expect(model.logs.isEmpty)
    }

    @Test func revealMainProfileSelectsExistingFileAndFallsBackToParentWhenDeleted() throws {
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("sideloading-reveal-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }

        let profileFile = scratch.appendingPathComponent("sample.mobileprovision")
        try Data("stub".utf8).write(to: profileFile)

        var revealed: [FinderRevealTarget] = []
        let model = InstallerModel(
            profileDirectories: [],
            finderRevealer: { revealed.append($0) }
        )
        model.profileURL = profileFile

        #expect(model.canRevealMainProfile)
        model.revealMainProfile()
        #expect(revealed == [.selectFile(profileFile)])

        try FileManager.default.removeItem(at: profileFile)
        #expect(model.canRevealMainProfile)
        model.revealMainProfile()
        #expect(revealed == [.selectFile(profileFile), .openDirectory(scratch)])
    }

    @Test func revealMainProfileFallsBackToFirstExistingProfileDirectoryWhenUnselected() throws {
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("sideloading-reveal-dir-\(UUID().uuidString)", isDirectory: true)
        let missingDir = scratch.appendingPathComponent("missing", isDirectory: true)
        let existingDir = scratch.appendingPathComponent("existing", isDirectory: true)
        try FileManager.default.createDirectory(at: existingDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }

        var revealed: [FinderRevealTarget] = []
        let model = InstallerModel(
            profileDirectories: [missingDir, existingDir],
            finderRevealer: { revealed.append($0) }
        )

        #expect(model.canRevealMainProfile)
        model.revealMainProfile()
        #expect(revealed == [.openDirectory(existingDir)])
    }

    @Test func revealMainProfileDisablesAndReportsWhenNoProfileOrDirectoryExists() {
        let missingDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("sideloading-missing-\(UUID().uuidString)", isDirectory: true)
        var revealed: [FinderRevealTarget] = []
        let model = InstallerModel(
            profileDirectories: [missingDir],
            finderRevealer: { revealed.append($0) }
        )

        #expect(!model.canRevealMainProfile)
        model.revealMainProfile()
        #expect(revealed.isEmpty)
        #expect(model.status.contains("找不到"))
    }

    @Test func revealExtensionProfileSelectsMatchedFile() throws {
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("sideloading-ext-reveal-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }

        let extFile = scratch.appendingPathComponent("share.mobileprovision")
        try Data("stub".utf8).write(to: extFile)

        var revealed: [FinderRevealTarget] = []
        let model = InstallerModel(
            profileDirectories: [],
            finderRevealer: { revealed.append($0) }
        )
        model.extensionProfiles["com.example.app.ShareExtension"] = extFile

        model.revealExtensionProfile("com.example.app.ShareExtension")
        #expect(revealed == [.selectFile(extFile)])
    }

    @Test func readinessPromptUsesLocalScanButtonTitleWhenXcodeIsAvailable() {
        let model = InstallerModel(profileDirectories: [])
        model.xcodeAvailable = true
        model.environment = EnvironmentStatus(runtimeReady: true, devices: [
            Device(id: "DEVICE", name: "Fixture", model: "iPhone", osVersion: "26.0", available: true,
                   connected: true, developerMode: "enabled", transport: "USB")], warnings: [])
        model.ipa = IPAInfo(name: "Fixture", bundleID: "example.fixture", version: "1.0", minimumOS: "17.0", size: 100,
                            extensionCount: 0, extensions: [], healthRecordsRequested: false, optionalCapabilities: [],
                            encrypted: false, fileName: "Fixture.ipa")
        model.selectedDeviceID = "DEVICE"
        model.certificateURL = URL(filePath: "/tmp/Fixture.p12")

        #expect(model.readiness.contains("掃描本機描述檔"))
        #expect(!model.readiness.contains("從 Xcode 自動配對"))
    }
}
