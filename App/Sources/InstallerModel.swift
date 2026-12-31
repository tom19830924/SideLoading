import ResignKit
import SwiftUI
import UniformTypeIdentifiers

enum FinderRevealTarget: Sendable, Equatable {
    case selectFile(URL)
    case openDirectory(URL)
}

@MainActor @Observable
final class InstallerModel {
    var environment: EnvironmentStatus?
    var ipa: IPAInfo?
    var ipaURL: URL?
    var selectedDeviceID = ""

    // Signing mode & credentials
    var xcodeAvailable = false
    var signingMode: SigningMode = .manualP12
    var keychainIdentities: [SigningIdentityOption] = []
    var selectedIdentitySHA1 = ""
    var certificateURL: URL?
    var password = ""
    var teamID = ""

    // Provisioning profiles & summaries
    var profileURL: URL?
    var mainProfileSummary: ProfileSummary?
    var extensionProfiles: [String: URL] = [:]
    var extensionProfileSummaries: [String: ProfileSummary] = [:]
    var profileCertificateMismatch = false

    // Identifiers, App Groups & optional capabilities
    var bundleIdentifier = ""
    var declaredAppGroups: [String] = []
    var availableAppGroups: [String] = []
    var appGroupSelection: [String: String] = [:]
    var appGroupMappings = ""
    var capabilityOptions: [CapabilityOption] = []
    var bundleDetails: [BundleEntitlementDetail] = []

    // Status & workflow
    var isBusy = false
    var status = "選擇 IPA，開始準備安裝。"
    var stage = "ready"
    var errorMessage: String?
    var showSetup = false
    var logs: [String] = []
    var receipt: InstallReceipt?

    private let backend = BackendRunner()
    private let provisioner = XcodeProfileProvisioner()
    private let preferences: PreferencesStore
    private let profileDirectories: [URL]
    private let xcodeAvailableProvider: @Sendable () -> Bool
    private let identityDiscoveryProvider: @Sendable () -> [SigningIdentityOption]
    private let finderRevealer: @MainActor (FinderRevealTarget) -> Void

    init(
        preferences: PreferencesStore = PreferencesStore(),
        profileDirectories: [URL] = ProfileLibrary.defaultDirectories,
        xcodeAvailableProvider: @escaping @Sendable () -> Bool = XcodeIdentityDiscovery.isFullXcodeAvailable,
        identityDiscoveryProvider: @escaping @Sendable () -> [SigningIdentityOption] = XcodeIdentityDiscovery.discoverDevelopmentIdentities,
        finderRevealer: @escaping @MainActor (FinderRevealTarget) -> Void = InstallerModel.defaultFinderRevealer
    ) {
        self.preferences = preferences
        self.profileDirectories = profileDirectories
        self.xcodeAvailableProvider = xcodeAvailableProvider
        self.identityDiscoveryProvider = identityDiscoveryProvider
        self.finderRevealer = finderRevealer
    }

    var device: Device? { environment?.devices.first { $0.id == selectedDeviceID } }
    var selectedIdentity: SigningIdentityOption? {
        keychainIdentities.first { $0.id == selectedIdentitySHA1 }
    }
    var hasValidCredential: Bool {
        switch signingMode {
        case .manualP12:
            certificateURL != nil
        case .xcodeAutomatic:
            selectedIdentity != nil
        }
    }
    var canInstall: Bool {
        !isBusy && ipa != nil && ipa?.encrypted == false && environment?.runtimeReady == true
        && device?.available == true
        && hasValidCredential && profileURL != nil
    }
    var canProvisionWithXcode: Bool {
        !isBusy && xcodeAvailable && ipa != nil && ipa?.encrypted == false && !bundleDetails.isEmpty
    }
    var provisioningAccountSummary: String? {
        guard xcodeAvailable else { return nil }
        if signingMode == .xcodeAutomatic, let identity = selectedIdentity {
            return "將使用步驟 3 憑證：\(identity.displayLabel)"
        }
        let trimmedTeam = teamID.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if !trimmedTeam.isEmpty {
            return "將使用 Team：\(trimmedTeam)"
        }
        return nil
    }
    var readiness: String {
        if ipa == nil { return "先選擇要安裝的 IPA 檔案。" }
        if ipa?.encrypted == true { return "這個 IPA 受到加密保護，請取得開發者提供的側載版本。" }
        if environment?.runtimeReady != true { return "請確認使用完整 App，並連接手機後重新整理。" }
        if device == nil { return "選擇你的 iPhone。" }
        if device?.available != true { return "請用 USB 連接 iPhone、解鎖並信任這台 Mac。" }
        if !hasValidCredential {
            return signingMode == .xcodeAutomatic
                ? "選擇本機鑰匙圈中的 Apple Development 憑證，或切換回手動 P12 模式。"
                : "選擇包含憑證與私鑰的 P12／PFX 檔案。"
        }
        if profileURL == nil {
            return xcodeAvailable
                ? "選擇描述檔，或點選「掃描本機描述檔」／「向 Xcode 申請／更新描述檔」。"
                : "選擇主 App 的描述檔。"
        }
        if mainProfileSummary?.isExpired() == true {
            return "所選主 App 描述檔已過期，請更新描述檔後再安裝。"
        }
        if profileCertificateMismatch {
            return "所選描述檔不包含目前憑證，請更換憑證或重新向 Xcode 申請描述檔。"
        }
        return "準備完成，安裝前請保持 iPhone 解鎖。"
    }

    // MARK: - Lifecycle

    func start() async {
        restorePreferences()
        await refreshXcodeEnvironment()
        await refresh()
        let arguments = CommandLine.arguments
        if let index = arguments.firstIndex(of: "--ipa"), arguments.indices.contains(index + 1) {
            await importIPA(URL(filePath: arguments[index + 1]))
        }
    }

    func restorePreferences() {
        let savedBundleID = preferences.loadBundleIdentifier()
        if bundleIdentifier.isEmpty, !savedBundleID.isEmpty {
            bundleIdentifier = savedBundleID
        }
        let savedTeam = preferences.loadTeamID()
        if teamID.isEmpty, !savedTeam.isEmpty {
            teamID = savedTeam
        }
        let savedIdentity = preferences.loadSelectedIdentitySHA1()
        if selectedIdentitySHA1.isEmpty, !savedIdentity.isEmpty {
            selectedIdentitySHA1 = savedIdentity
        }
        if certificateURL == nil, let savedCert = preferences.loadCertificatePath(),
           FileManager.default.fileExists(atPath: savedCert) {
            certificateURL = URL(filePath: savedCert)
        }
        if let savedMode = preferences.loadSigningMode() {
            signingMode = savedMode
        }
    }

    func saveCurrentPreferences() {
        preferences.saveSigningMode(signingMode)
        preferences.saveSelectedIdentitySHA1(selectedIdentitySHA1)
        preferences.saveCertificatePath(certificateURL?.path)
        preferences.saveBundleIdentifier(bundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines))
        preferences.saveTeamID(teamID.trimmingCharacters(in: .whitespacesAndNewlines).uppercased())
        if let ipaBundleID = ipa?.bundleID {
            preferences.saveAppGroupMappings(resolvedAppGroups(), for: ipaBundleID)
            let omissions = Set(capabilityOptions.filter(\.isOmitted).map(\.id))
            preferences.saveOmittedCapabilities(omissions, for: ipaBundleID)
        }
    }

    func refreshXcodeEnvironment() async {
        let checkXcode = xcodeAvailableProvider
        let discover = identityDiscoveryProvider
        let (hasXcode, identities) = await Task.detached(priority: .userInitiated) {
            let available = checkXcode()
            let list = available ? discover() : []
            return (available, list)
        }.value

        xcodeAvailable = hasXcode
        keychainIdentities = identities

        if !hasXcode {
            signingMode = .manualP12
            return
        }

        if let savedMode = preferences.loadSigningMode() {
            signingMode = savedMode
        } else if !identities.isEmpty && certificateURL == nil {
            signingMode = .xcodeAutomatic
        }

        if !identities.contains(where: { $0.id == selectedIdentitySHA1 }) {
            selectedIdentitySHA1 = identities.first?.id ?? ""
        }
        if teamID.isEmpty, let detectedTeam = selectedIdentity?.teamID {
            teamID = detectedTeam
        }
    }

    func refreshXcodeIdentitiesAction() {
        guard !isBusy else { return }
        Task {
            await refreshXcodeEnvironment()
            if keychainIdentities.isEmpty {
                appendLog("本機鑰匙圈目前沒有有效的 Apple Development 簽署憑證。")
            } else {
                appendLog("已找到 \(keychainIdentities.count) 組本機簽署憑證。")
            }
        }
    }

    func selectIdentity(_ sha1: String) {
        selectedIdentitySHA1 = sha1
        if let detectedTeam = selectedIdentity?.teamID, !detectedTeam.isEmpty {
            teamID = detectedTeam
        }
        preferences.saveSelectedIdentitySHA1(sha1)
        updateProfileCertificateMismatch()
    }

    func selectSigningMode(_ mode: SigningMode) {
        guard mode == .manualP12 || xcodeAvailable else { return }
        signingMode = mode
        if mode == .xcodeAutomatic, let detectedTeam = selectedIdentity?.teamID, !detectedTeam.isEmpty {
            teamID = detectedTeam
        }
        preferences.saveSigningMode(mode)
        updateProfileCertificateMismatch()
    }

    func refresh() async {
        guard !isBusy else { return }
        isBusy = true
        errorMessage = nil
        status = "讀取 USB 手機清單…"
        defer { isBusy = false }
        do {
            let response = try await backend.run(EnvironmentStatus.self, arguments: ["environment"])
            environment = response
            if !response.devices.contains(where: { $0.id == selectedDeviceID }) { selectedDeviceID = "" }
            if selectedDeviceID.isEmpty, response.devices.count == 1, response.devices[0].available {
                selectedDeviceID = response.devices[0].id
            }
            status = "環境檢查完成。"
            response.warnings.forEach(appendLog)
        } catch { report(error) }
    }

    func refreshAction() { Task { await refresh() } }

    // MARK: - IPA Import

    func chooseIPA() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "ipa") ?? .data]
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.prompt = "選擇 IPA"
        if panel.runModal() == .OK, let url = panel.url { Task { await importIPA(url) } }
    }

    func acceptDrop(_ urls: [URL]) -> Bool {
        guard !isBusy, let url = urls.first, url.pathExtension.lowercased() == "ipa" else { return false }
        Task { await importIPA(url) }
        return true
    }

    func importIPA(_ url: URL) async {
        guard !isBusy else { return }
        isBusy = true
        ipa = nil
        ipaURL = nil
        capabilityOptions = []
        declaredAppGroups = []
        availableAppGroups = []
        appGroupSelection = [:]
        bundleDetails = []
        extensionProfiles = [:]
        extensionProfileSummaries = [:]
        profileCertificateMismatch = false
        receipt = nil
        errorMessage = nil
        stage = "inspect"
        status = "檢查 IPA 內容…"
        defer { isBusy = false }
        do {
            let details = try await Task.detached(priority: .userInitiated) {
                try IPADetailInspector.inspect(url)
            }.value
            ipa = details.ipa
            bundleDetails = details.bundles
            declaredAppGroups = details.declaredAppGroups
            let savedOmissions = preferences.loadOmittedCapabilities(for: details.ipa.bundleID)
            capabilityOptions = (details.ipa.optionalCapabilities ?? []).map { option in
                var copy = option
                copy.isOmitted = savedOmissions.contains(option.id)
                return copy
            }
            let savedGroups = preferences.loadAppGroupMappings(for: details.ipa.bundleID)
            for group in declaredAppGroups {
                appGroupSelection[group] = savedGroups[group] ?? ""
            }
            ipaURL = url
            stage = "ready"
            status = "IPA 已就緒。"
            appendLog("已檢查 \(url.lastPathComponent)")
        } catch {
            report(error)
            return
        }

        // Release busy lock via defer before running silent auto-match.
        await autoMatchXcodeProfiles(silent: true)
    }

    // MARK: - Xcode Profile Auto-Match & Provisioning

    func autoMatchXcodeProfilesAction() {
        Task { await autoMatchXcodeProfiles(silent: false) }
    }

    func autoMatchXcodeProfiles(silent: Bool = false) async {
        guard let ipa else {
            if !silent {
                report(InstallerError(message: "請先選擇要安裝的 IPA 檔案。"))
            }
            return
        }
        let dirs = profileDirectories
        let preferredRoot = bundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        let preferredTeam = activeTeamID()
        let certFingerprints = await activeCertificateFingerprints()
        let deviceID = device?.id
        let extIDs = (ipa.extensions ?? []).map(\.bundleID)

        if !silent {
            errorMessage = nil
            status = "掃描 Xcode 描述檔資料夾…"
        }

        let match = await Task.detached(priority: .userInitiated) {
            let loaded = ProfileLibrary.load(from: dirs)
            return ProfileLibrary.match(
                profiles: loaded,
                ipaRootBundleID: ipa.bundleID,
                extensionBundleIDs: extIDs,
                preferredRootBundleID: preferredRoot.isEmpty ? nil : preferredRoot,
                teamID: preferredTeam.isEmpty ? nil : preferredTeam,
                certificateFingerprints: certFingerprints.isEmpty ? nil : certFingerprints,
                deviceUDID: deviceID
            )
        }.value

        applyProfileMatch(match, silent: silent)
    }

    func applyProfileMatch(_ match: ProfileMatchResult, silent: Bool = false) {
        guard let main = match.mainProfile else {
            if !silent {
                let message = "在 Xcode 描述檔資料夾找不到符合的未過期描述檔；請確認目標 Bundle ID，或點選「向 Xcode 申請／更新描述檔」。"
                status = message
                appendLog(message)
            }
            return
        }

        profileURL = main.url
        mainProfileSummary = main
        extensionProfiles = match.extensionProfiles.mapValues(\.url)
        extensionProfileSummaries = match.extensionProfiles
        profileCertificateMismatch = match.certificateMismatch
        receipt = nil

        if bundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           let resolvedRoot = match.resolvedRootBundleID {
            bundleIdentifier = resolvedRoot
        }
        if teamID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           let matchedTeam = match.teamID {
            teamID = matchedTeam
        }

        availableAppGroups = match.sharedAppGroups
        applySuggestedAppGroups()

        let days = max(0, main.remainingDays())
        let matchedExtCount = match.extensionProfiles.count
        let totalExtCount = ipa?.extensionCount ?? 0
        var summaryText = "已自動配對主 App"
        if totalExtCount > 0 {
            summaryText += " 與 \(matchedExtCount)/\(totalExtCount) 個 Extension 描述檔"
        } else {
            summaryText += " 描述檔"
        }
        summaryText += "（剩餘約 \(days) 天）。"
        if !match.missingExtensions.isEmpty {
            summaryText += "尚缺 \(match.missingExtensions.count) 個 Extension 描述檔。"
        }
        if match.certificateMismatch {
            summaryText += "提醒：描述檔憑證與目前所選憑證不符。"
        }
        status = summaryText
        appendLog(summaryText)
    }

    func provisionWithXcodeAction() {
        Task { await provisionWithXcode() }
    }

    func provisionWithXcode() async {
        guard !isBusy else { return }
        guard xcodeAvailable else {
            report(InstallerError(message: "這台 Mac 尚未安裝完整版 Xcode，請使用手動方式選擇描述檔。"))
            return
        }
        guard let ipa, !bundleDetails.isEmpty else {
            report(InstallerError(message: "請先選擇有效的 IPA 檔案。"))
            return
        }

        let targetRoot = bundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard targetRoot.wholeMatch(of: /[A-Za-z0-9\-]+(?:\.[A-Za-z0-9\-]+)+/) != nil else {
            report(InstallerError(message: "請先輸入有效的目標 Bundle ID（例如 com.yourname.app），再向 Xcode 申請描述檔。"))
            return
        }

        let resolvedTeam = await resolveTeamIDForProvisioning()
        guard resolvedTeam.wholeMatch(of: /[A-Z0-9]{10}/) != nil else {
            report(InstallerError(message: "無法判斷 10 碼 Team ID。請選擇本機鑰匙圈憑證、輸入 P12 密碼，或手動填寫 Team ID。"))
            return
        }
        teamID = resolvedTeam

        // Fill default target App Groups for any unmapped groups so Xcode registers unique groups.
        for original in declaredAppGroups {
            let current = appGroupSelection[original]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if current.isEmpty {
                appGroupSelection[original] = ProfileLibrary.defaultAppGroupIdentifier(
                    for: original,
                    rootBundleID: targetRoot
                )
            }
        }
        saveCurrentPreferences()

        let omissions = Set(capabilityOptions.filter(\.isOmitted).map(\.id))
        let mappedGroups = resolvedAppGroups()
        let targets = XcodeProfileProvisioner.buildTargets(
            from: bundleDetails,
            ipaRootBundleID: ipa.bundleID,
            newRootBundleID: targetRoot,
            appGroups: mappedGroups,
            omitting: omissions
        )
        let request = ProvisionRequest(
            rootBundleID: targetRoot,
            teamID: resolvedTeam,
            minimumOS: ipa.minimumOS,
            targets: targets,
            deviceUDID: device?.available == true ? device?.id : nil
        )

        isBusy = true
        errorMessage = nil
        receipt = nil
        stage = "provision"
        status = "準備透過 Xcode 申請／更新描述檔…"
        appendLog("開始透過 Xcode 申請描述檔（\(targetRoot)，Team \(resolvedTeam)，共 \(targets.count) 個目標）")

        var succeeded = false
        do {
            let notify: @Sendable (String) -> Void = { message in
                Task { @MainActor [weak self] in
                    self?.status = message
                    self?.appendLog(message)
                }
            }
            try await provisioner.provision(request, onProgress: notify)
            succeeded = true
        } catch {
            report(error)
        }
        isBusy = false

        if succeeded {
            stage = "ready"
            appendLog("Xcode 描述檔申請完成，開始自動配對最新描述檔…")
            await autoMatchXcodeProfiles(silent: false)
        }
    }

    func applySuggestedAppGroups() {
        guard !declaredAppGroups.isEmpty else { return }
        if !availableAppGroups.isEmpty {
            let suggested = ProfileLibrary.suggestedAppGroupMappings(
                declared: declaredAppGroups,
                available: availableAppGroups,
                existing: appGroupSelection
            )
            for (original, mapped) in suggested {
                appGroupSelection[original] = mapped
            }
        } else {
            let root = bundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !root.isEmpty else { return }
            for original in declaredAppGroups {
                let current = appGroupSelection[original]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if current.isEmpty {
                    appGroupSelection[original] = ProfileLibrary.defaultAppGroupIdentifier(
                        for: original,
                        rootBundleID: root
                    )
                }
            }
        }
    }

    // MARK: - Resigning & Installing

    func install() {
        guard canInstall, let ipaURL, let device, let profileURL else { return }
        let mode = signingMode
        let certURL = certificateURL
        let identitySHA1 = selectedIdentity?.sha1
        let extensions = extensionProfiles
        let identifier = bundleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        let groups = resolvedAppGroups()
        let omissions = Set(capabilityOptions.filter(\.isOmitted).map(\.id))
        let secret = password
        let deviceID = device.id

        saveCurrentPreferences()
        isBusy = true
        errorMessage = nil
        receipt = nil
        Task {
            defer { isBusy = false; password = "" }
            var signedPath: String?
            do {
                stage = "sign"
                let notify: @Sendable (String) -> Void = { message in
                    Task { @MainActor [weak self] in
                        self?.status = message
                        self?.appendLog(message)
                    }
                }
                let signed: ResignResult = try await Task.detached(priority: .userInitiated) {
                    switch mode {
                    case .manualP12:
                        guard let certURL else {
                            throw InstallerError(message: "請先選擇 .p12／.pfx 簽署憑證。")
                        }
                        return try Resigner.resign(
                            source: ipaURL, certificate: certURL, profile: profileURL,
                            password: secret,
                            extensionProfiles: extensions,
                            bundleIdentifier: identifier.isEmpty ? nil : identifier,
                            appGroups: groups,
                            omitting: omissions,
                            device: deviceID,
                            onProgress: notify)
                    case .xcodeAutomatic:
                        guard let identitySHA1 else {
                            throw InstallerError(message: "請先選擇本機鑰匙圈中的開發者憑證。")
                        }
                        return try Resigner.resignUsingIdentity(
                            source: ipaURL, identity: identitySHA1, keychain: nil, profile: profileURL,
                            extensionProfiles: extensions,
                            bundleIdentifier: identifier.isEmpty ? nil : identifier,
                            appGroups: groups,
                            omitting: omissions,
                            device: deviceID,
                            onProgress: notify)
                    }
                }.value
                signedPath = signed.output

                stage = "install"
                status = "重簽完成，開始傳送至所選手機…"
                appendLog(status)
                var arguments = ["install-signed", "--ipa", signed.output, "--device", deviceID,
                                 "--bundle-id", signed.bundleID, "--minimum-os", signed.minimumOS]
                if signed.requiresDeveloperMode {
                    arguments.append("--requires-developer-mode")
                }
                let transfer = try await backend.run(DeviceInstallResult.self,
                                                     arguments: arguments) { [weak self] message, stage in
                    self?.status = message
                    self?.stage = stage
                    self?.appendLog(message)
                }
                receipt = InstallReceipt(signed, deviceName: transfer.deviceName)
                stage = "done"
                status = "安裝完成。請在 iPhone 開啟 App。"
                appendLog(status)
            } catch {
                if let signedPath {
                    report(InstallerError(message: "\(error.localizedDescription)\n重簽 IPA 已保留：\(signedPath)"))
                } else {
                    report(error)
                }
            }
        }
    }

    /// Combines structured per-group UI rows with any extra lines entered in the advanced field.
    func resolvedAppGroups() -> [String: String] {
        var result: [String: String] = [:]
        for line in appGroupMappings.split(whereSeparator: \.isNewline) {
            let value = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let separator = value.firstIndex(of: "=") else { continue }
            let key = String(value[value.startIndex..<separator]).trimmingCharacters(in: .whitespaces)
            let mapped = String(value[value.index(after: separator)...]).trimmingCharacters(in: .whitespaces)
            if !key.isEmpty, !mapped.isEmpty { result[key] = mapped }
        }
        for (original, target) in appGroupSelection {
            let trimmed = target.trimmingCharacters(in: .whitespacesAndNewlines)
            if !original.isEmpty, !trimmed.isEmpty {
                result[original] = trimmed
            }
        }
        return result
    }

    func cancel() {
        status = "正在停止作業…"
        backend.cancel()
        provisioner.cancel()
    }

    // MARK: - Manual File Pickers (Preserved for non-Xcode / manual workflows)

    private func chooseSigningFile(extensions: [String], prompt: String) -> URL? {
        guard !isBusy else { return nil }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = extensions.compactMap { UTType(filenameExtension: $0) }
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.prompt = prompt
        return panel.runModal() == .OK ? panel.url : nil
    }

    func chooseCertificate() {
        if let url = chooseSigningFile(extensions: ["p12", "pfx"], prompt: "選擇憑證") {
            certificateURL = url
            password = ""
            receipt = nil
            preferences.saveCertificatePath(url.path)
            updateProfileCertificateMismatch()
        }
    }

    func chooseProfile() {
        if let url = chooseSigningFile(extensions: ["mobileprovision"], prompt: "選擇描述檔") {
            profileURL = url
            receipt = nil
            Task { await loadManualProfileSummary(for: nil, url: url) }
        }
    }

    func chooseExtensionProfile(_ identifier: String) {
        if let url = chooseSigningFile(extensions: ["mobileprovision"], prompt: "選擇 Extension 描述檔") {
            extensionProfiles[identifier] = url
            receipt = nil
            Task { await loadManualProfileSummary(for: identifier, url: url) }
        }
    }

    func clearExtensionProfile(_ identifier: String) {
        extensionProfiles[identifier] = nil
        extensionProfileSummaries[identifier] = nil
        recomputeSharedAppGroupsFromLoadedProfiles()
        updateProfileCertificateMismatch()
    }

    func revealIPA() {
        if let ipaURL { NSWorkspace.shared.activateFileViewerSelecting([ipaURL]) }
    }

    var canRevealMainProfile: Bool {
        profileRevealTarget(for: profileURL) != nil
    }

    func profileRevealTarget(for url: URL?) -> FinderRevealTarget? {
        let fm = FileManager.default
        if let url {
            var isDirectory: ObjCBool = false
            if fm.fileExists(atPath: url.path, isDirectory: &isDirectory) {
                return isDirectory.boolValue ? .openDirectory(url) : .selectFile(url)
            }
            let parent = url.deletingLastPathComponent()
            if fm.fileExists(atPath: parent.path, isDirectory: &isDirectory), isDirectory.boolValue {
                return .openDirectory(parent)
            }
        }
        for directory in profileDirectories {
            var isDirectory: ObjCBool = false
            if fm.fileExists(atPath: directory.path, isDirectory: &isDirectory), isDirectory.boolValue {
                return .openDirectory(directory)
            }
        }
        return nil
    }

    func revealMainProfile() {
        revealProfile(url: profileURL)
    }

    func revealExtensionProfile(_ identifier: String) {
        revealProfile(url: extensionProfiles[identifier])
    }

    private func revealProfile(url: URL?) {
        guard let target = profileRevealTarget(for: url) else {
            let message = "找不到可開啟的描述檔位置或本機描述檔資料夾。"
            status = message
            appendLog(message)
            return
        }
        finderRevealer(target)
    }

    private static func defaultFinderRevealer(_ target: FinderRevealTarget) {
        switch target {
        case .selectFile(let url):
            NSWorkspace.shared.activateFileViewerSelecting([url])
        case .openDirectory(let url):
            NSWorkspace.shared.open(url)
        }
    }

    func copyLogs() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(logs.joined(separator: "\n"), forType: .string)
    }

    func clearLogs() {
        logs.removeAll()
    }

    // MARK: - Private helpers

    private func loadManualProfileSummary(for extensionID: String?, url: URL) async {
        let summary = await Task.detached(priority: .userInitiated) {
            (try? ProvisioningProfile.read(url)).flatMap(ProfileLibrary.summary(from:))
        }.value
        if let extensionID {
            extensionProfileSummaries[extensionID] = summary
        } else {
            mainProfileSummary = summary
            if teamID.isEmpty, let matchedTeam = summary?.team {
                teamID = matchedTeam
            }
        }
        recomputeSharedAppGroupsFromLoadedProfiles()
        updateProfileCertificateMismatch()
    }

    private func recomputeSharedAppGroupsFromLoadedProfiles() {
        guard let main = mainProfileSummary else {
            availableAppGroups = []
            return
        }
        let all = [main] + extensionProfileSummaries.values
        availableAppGroups = main.appGroups.filter { group in
            all.allSatisfy { profile in
                Entitlements.permits(profile.grants[Entitlements.appGroups], .array([.string(group)]))
            }
        }
        applySuggestedAppGroups()
    }

    private func activeTeamID() -> String {
        if signingMode == .xcodeAutomatic, let detected = selectedIdentity?.teamID, !detected.isEmpty {
            return detected
        }
        return teamID.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
    }

    private func resolveTeamIDForProvisioning() async -> String {
        let current = activeTeamID()
        if current.wholeMatch(of: /[A-Z0-9]{10}/) != nil {
            return current
        }
        if signingMode == .manualP12, let certURL = certificateURL {
            let secret = password
            let inspected = await Task.detached(priority: .userInitiated) {
                try? CertificateInspector.inspect(p12: certURL, password: secret)
            }.value
            if let detected = inspected?.teamID, !detected.isEmpty {
                return detected
            }
        }
        if let profileTeam = mainProfileSummary?.team, !profileTeam.isEmpty {
            return profileTeam
        }
        return ""
    }

    private func activeCertificateFingerprints() async -> Set<String> {
        switch signingMode {
        case .xcodeAutomatic:
            if let sha1 = selectedIdentity?.sha1 {
                return [sha1]
            }
            return []
        case .manualP12:
            guard let certURL = certificateURL else { return [] }
            let secret = password
            let inspected = await Task.detached(priority: .userInitiated) {
                try? CertificateInspector.inspect(p12: certURL, password: secret)
            }.value
            return inspected?.fingerprints ?? []
        }
    }

    private func updateProfileCertificateMismatch() {
        guard signingMode == .xcodeAutomatic, let sha1 = selectedIdentity?.sha1 else {
            profileCertificateMismatch = false
            return
        }
        let loaded = ([mainProfileSummary].compactMap { $0 }) + Array(extensionProfileSummaries.values)
        guard !loaded.isEmpty else {
            profileCertificateMismatch = false
            return
        }
        profileCertificateMismatch = loaded.contains { !$0.certificateFingerprints.contains(sha1) }
    }

    private func appendLog(_ text: String) {
        logs.append(text)
        if logs.count > 100 { logs.removeFirst(logs.count - 100) }
    }

    private func report(_ error: Error) {
        stage = "error"
        status = "作業未完成，請查看下方說明。"
        errorMessage = error.localizedDescription
        appendLog(error.localizedDescription)
    }
}
