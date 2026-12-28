import Foundation
import ResignKit

struct ProvisionTarget: Sendable, Equatable {
    let name: String
    let bundleID: String
    let isApplication: Bool
    let extensionPointIdentifier: String?
    let entitlements: [String: PlistValue]
}

struct ProvisionRequest: Sendable, Equatable {
    let rootBundleID: String
    let teamID: String
    let minimumOS: String
    let targets: [ProvisionTarget]
    let deviceUDID: String?
}

struct GeneratedXcodeProject: Sendable {
    let projectURL: URL
    let schemeName: String
    let entitlementFiles: [String: URL]
    let extensionInfoPlists: [String: URL]
}

final class XcodeProfileProvisioner: @unchecked Sendable {
    private let lock = NSLock()
    private var activeProcess: Process?

    private static let signingPolicyKeys: Set<String> = [
        Entitlements.applicationIdentifier,
        Entitlements.teamIdentifier,
        Entitlements.keychainGroups,
        "get-task-allow",
        "beta-reports-active",
    ]

    /// Builds sanitized Xcode provisioning targets from an IPA's bundles.
    static func buildTargets(
        from bundles: [BundleEntitlementDetail],
        ipaRootBundleID: String,
        newRootBundleID: String,
        appGroups: [String: String],
        omitting omissions: Set<String>
    ) -> [ProvisionTarget] {
        var usedNames = Set<String>()
        return bundles.map { bundle in
            let targetBundleID: String
            if bundle.isApplication {
                targetBundleID = newRootBundleID
            } else if bundle.bundleID.hasPrefix(ipaRootBundleID) {
                targetBundleID = newRootBundleID + bundle.bundleID.dropFirst(ipaRootBundleID.count)
            } else {
                let tail = bundle.bundleID.split(separator: ".").last.map(String.init) ?? "Extension"
                targetBundleID = "\(newRootBundleID).\(tail)"
            }

            var filtered = bundle.entitlements
            for key in signingPolicyKeys {
                filtered.removeValue(forKey: key)
            }

            // Apply optional capability omissions matching ResignKit's rules.
            for omission in omissions {
                switch omission {
                case "health-records":
                    let key = "com.apple.developer.healthkit.access"
                    let remaining = (filtered[key]?.array ?? []).filter { $0 != .string("health-records") }
                    if remaining.isEmpty {
                        filtered.removeValue(forKey: key)
                    } else {
                        filtered[key] = .array(remaining)
                    }
                case "healthkit-background":
                    filtered.removeValue(forKey: "com.apple.developer.healthkit.background-delivery")
                case "increased-memory":
                    filtered.removeValue(forKey: "com.apple.developer.kernel.increased-memory-limit")
                default:
                    break
                }
            }

            // Rewrite App Groups to target identifiers so Apple does not reject third-party groups.
            if !bundle.appGroups.isEmpty {
                var mappedGroups: [String] = []
                var seen = Set<String>()
                for original in bundle.appGroups {
                    let chosen = appGroups[original]?.trimmingCharacters(in: .whitespacesAndNewlines)
                    let target = (chosen?.isEmpty == false ? chosen! : ProfileLibrary.defaultAppGroupIdentifier(
                        for: original,
                        rootBundleID: newRootBundleID
                    ))
                    if seen.insert(target).inserted {
                        mappedGroups.append(target)
                    }
                }
                filtered[Entitlements.appGroups] = .array(mappedGroups.map { .string($0) })
            }

            let rawBase = bundle.name
                .replacingOccurrences(of: ".appex", with: "")
                .replacingOccurrences(of: ".app", with: "")
            let baseName = sanitizedTargetName(rawBase, fallback: bundle.isApplication ? "StubApp" : "StubExt")
            var uniqueName = baseName
            var suffix = 2
            while !usedNames.insert(uniqueName).inserted {
                uniqueName = "\(baseName)\(suffix)"
                suffix += 1
            }

            return ProvisionTarget(
                name: uniqueName,
                bundleID: targetBundleID,
                isApplication: bundle.isApplication,
                extensionPointIdentifier: bundle.extensionPointIdentifier,
                entitlements: filtered
            )
        }
    }

    /// Generates a minimal temporary Xcode project whose Automatic Signing triggers
    /// provisioning profile creation/renewal for the app and every extension.
    static func generateProject(
        for request: ProvisionRequest,
        in directory: URL
    ) throws -> GeneratedXcodeProject {
        guard request.rootBundleID.wholeMatch(of: /[A-Za-z0-9\-]+(?:\.[A-Za-z0-9\-]+)+/) != nil else {
            throw InstallerError(message: "目標 Bundle ID 格式無效：\(request.rootBundleID)")
        }
        guard request.teamID.wholeMatch(of: /[A-Z0-9]{10}/) != nil else {
            throw InstallerError(message: "Team ID 格式無效（須為 10 碼大寫英數字）：\(request.teamID)")
        }
        guard let appTarget = request.targets.first(where: \.isApplication) else {
            throw InstallerError(message: "缺少主 App 目標，無法產生 Xcode 描述檔專案。")
        }
        let extensionTargets = request.targets.filter { !$0.isApplication }
        let deploymentTarget = normalizedDeploymentTarget(request.minimumOS)

        let fm = FileManager.default
        let projectURL = directory.appendingPathComponent("Stub.xcodeproj", isDirectory: true)
        let schemesDir = projectURL.appendingPathComponent("xcshareddata/xcschemes", isDirectory: true)
        try fm.createDirectory(at: schemesDir, withIntermediateDirectories: true)

        var entitlementFiles: [String: URL] = [:]
        var extensionInfoPlists: [String: URL] = [:]

        // Write source, entitlements, and extension Info.plists.
        let appDir = directory.appendingPathComponent(appTarget.name, isDirectory: true)
        try fm.createDirectory(at: appDir, withIntermediateDirectories: true)
        try """
        import UIKit

        @main
        final class AppDelegate: UIResponder, UIApplicationDelegate {}
        """.write(to: appDir.appendingPathComponent("App.swift"), atomically: true, encoding: .utf8)

        let appEntitlementRelPath: String?
        if !appTarget.entitlements.isEmpty {
            let rel = "\(appTarget.name)/\(appTarget.name).entitlements"
            let url = directory.appendingPathComponent(rel)
            try appTarget.entitlements.write(to: url)
            entitlementFiles[appTarget.bundleID] = url
            appEntitlementRelPath = rel
        } else {
            appEntitlementRelPath = nil
        }

        struct ExtensionArtifacts {
            let target: ProvisionTarget
            let index: Int
            let sourceRelPath: String
            let infoPlistRelPath: String
            let entitlementRelPath: String?
        }

        var extArtifacts: [ExtensionArtifacts] = []
        for (idx, ext) in extensionTargets.enumerated() {
            let extDir = directory.appendingPathComponent(ext.name, isDirectory: true)
            try fm.createDirectory(at: extDir, withIntermediateDirectories: true)

            let srcRel = "\(ext.name)/Extension.swift"
            try "import Foundation\n".write(
                to: directory.appendingPathComponent(srcRel),
                atomically: true,
                encoding: .utf8
            )

            let infoRel = "\(ext.name)/Info.plist"
            let infoURL = directory.appendingPathComponent(infoRel)
            let pointID = ext.extensionPointIdentifier ?? "com.apple.share-services"
            let extInfo: [String: PlistValue] = [
                "CFBundleDevelopmentRegion": .string("en"),
                "CFBundleDisplayName": .string(ext.name),
                "CFBundleExecutable": .string("$(EXECUTABLE_NAME)"),
                "CFBundleIdentifier": .string("$(PRODUCT_BUNDLE_IDENTIFIER)"),
                "CFBundleInfoDictionaryVersion": .string("6.0"),
                "CFBundleName": .string("$(PRODUCT_NAME)"),
                "CFBundlePackageType": .string("XPC!"),
                "CFBundleShortVersionString": .string("1.0"),
                "CFBundleVersion": .string("1"),
                "NSExtension": .dictionary([
                    "NSExtensionPointIdentifier": .string(pointID),
                ]),
            ]
            try extInfo.write(to: infoURL)
            extensionInfoPlists[ext.bundleID] = infoURL

            let entRel: String?
            if !ext.entitlements.isEmpty {
                let rel = "\(ext.name)/\(ext.name).entitlements"
                let url = directory.appendingPathComponent(rel)
                try ext.entitlements.write(to: url)
                entitlementFiles[ext.bundleID] = url
                entRel = rel
            } else {
                entRel = nil
            }

            extArtifacts.append(ExtensionArtifacts(
                target: ext,
                index: idx + 1,
                sourceRelPath: srcRel,
                infoPlistRelPath: infoRel,
                entitlementRelPath: entRel
            ))
        }

        // Deterministic 24-hex-char object IDs for pbxproj.
        func oid(_ prefix: String, _ num: Int) -> String {
            String(format: "%@%020X", prefix, num)
        }

        let projectID = oid("1000", 1)
        let projectConfigListID = oid("1000", 2)
        let projectDebugConfigID = oid("1000", 3)
        let mainGroupID = oid("1000", 4)
        let productsGroupID = oid("1000", 5)

        let appTargetID = oid("2000", 1)
        let appConfigListID = oid("2000", 2)
        let appDebugConfigID = oid("2000", 3)
        let appProductRefID = oid("2000", 4)
        let appSourceRefID = oid("2000", 5)
        let appSourceBuildID = oid("2000", 6)
        let appSourcesPhaseID = oid("2000", 7)
        let appEmbedPhaseID = oid("2000", 8)

        var buildFiles: [String] = [
            "\t\t\(appSourceBuildID) /* App.swift in Sources */ = {isa = PBXBuildFile; fileRef = \(appSourceRefID) /* App.swift */; };",
        ]
        var fileRefs: [String] = [
            "\t\t\(appProductRefID) /* \(appTarget.name).app */ = {isa = PBXFileReference; explicitFileType = wrapper.application; includeInIndex = 0; path = \"\(appTarget.name).app\"; sourceTree = BUILT_PRODUCTS_DIR; };",
            "\t\t\(appSourceRefID) /* App.swift */ = {isa = PBXFileReference; lastKnownFileType = sourcecode.swift; path = \"\(appTarget.name)/App.swift\"; sourceTree = \"<group>\"; };",
        ]
        var mainGroupChildren: [String] = [appSourceRefID]
        var productsChildren: [String] = [appProductRefID]
        var containerProxies: [String] = []
        var targetDependencies: [String] = []
        var appDependencyIDs: [String] = []
        var embedBuildFileIDs: [String] = []
        var nativeTargets: [String] = []
        var sourcesPhases: [String] = [
            "\t\t\(appSourcesPhaseID) /* Sources */ = {isa = PBXSourcesBuildPhase; buildActionMask = 2147483647; files = (\(appSourceBuildID), ); runOnlyForDeploymentPostprocessing = 0; };",
        ]
        var buildConfigs: [String] = [
            """
            \t\t\(projectDebugConfigID) /* Debug */ = {
            \t\t\tisa = XCBuildConfiguration;
            \t\t\tbuildSettings = {
            \t\t\t\tIPHONEOS_DEPLOYMENT_TARGET = \(deploymentTarget);
            \t\t\t\tSDKROOT = iphoneos;
            \t\t\t\tSUPPORTED_PLATFORMS = iphoneos;
            \t\t\t\tSWIFT_VERSION = 5.0;
            \t\t\t\tTARGETED_DEVICE_FAMILY = "1,2";
            \t\t\t};
            \t\t\tname = Debug;
            \t\t};
            """,
        ]
        var configLists: [String] = [
            "\t\t\(projectConfigListID) = {isa = XCConfigurationList; buildConfigurations = (\(projectDebugConfigID), ); defaultConfigurationIsVisible = 0; defaultConfigurationName = Debug; };",
        ]

        let appEntSetting = appEntitlementRelPath.map { "\t\t\t\tCODE_SIGN_ENTITLEMENTS = \"\($0)\";\n" } ?? ""
        buildConfigs.append(
            """
            \t\t\(appDebugConfigID) /* Debug */ = {
            \t\t\tisa = XCBuildConfiguration;
            \t\t\tbuildSettings = {
            \(appEntSetting)\t\t\t\tCODE_SIGN_STYLE = Automatic;
            \t\t\t\tDEVELOPMENT_TEAM = \(request.teamID);
            \t\t\t\tGENERATE_INFOPLIST_FILE = YES;
            \t\t\t\tINFOPLIST_KEY_UIApplicationSupportsIndirectInputEvents = YES;
            \t\t\t\tINFOPLIST_KEY_UILaunchScreen_Generation = YES;
            \t\t\t\tPRODUCT_BUNDLE_IDENTIFIER = "\(appTarget.bundleID)";
            \t\t\t\tPRODUCT_NAME = "$(TARGET_NAME)";
            \t\t\t};
            \t\t\tname = Debug;
            \t\t};
            """
        )
        configLists.append(
            "\t\t\(appConfigListID) = {isa = XCConfigurationList; buildConfigurations = (\(appDebugConfigID), ); defaultConfigurationIsVisible = 0; defaultConfigurationName = Debug; };"
        )

        var allTargetIDs: [String] = [appTargetID]
        var targetAttributes: [String] = [
            "\t\t\t\t\t\(appTargetID) = { ProvisioningStyle = Automatic; };",
        ]

        for item in extArtifacts {
            let base = item.index * 10
            let extTargetID = oid("3000", base + 1)
            let extConfigListID = oid("3000", base + 2)
            let extDebugConfigID = oid("3000", base + 3)
            let extProductRefID = oid("3000", base + 4)
            let extSourceRefID = oid("3000", base + 5)
            let extSourceBuildID = oid("3000", base + 6)
            let extSourcesPhaseID = oid("3000", base + 7)
            let proxyID = oid("3000", base + 8)
            let depID = oid("3000", base + 9)
            let embedFileID = oid("4000", base + 1)

            allTargetIDs.append(extTargetID)
            appDependencyIDs.append(depID)
            embedBuildFileIDs.append(embedFileID)
            mainGroupChildren.append(extSourceRefID)
            productsChildren.append(extProductRefID)

            buildFiles.append("\t\t\(extSourceBuildID) = {isa = PBXBuildFile; fileRef = \(extSourceRefID); };")
            buildFiles.append("\t\t\(embedFileID) = {isa = PBXBuildFile; fileRef = \(extProductRefID); settings = {ATTRIBUTES = (RemoveHeadersOnCopy, ); }; };")

            fileRefs.append("\t\t\(extProductRefID) = {isa = PBXFileReference; explicitFileType = \"wrapper.app-extension\"; includeInIndex = 0; path = \"\(item.target.name).appex\"; sourceTree = BUILT_PRODUCTS_DIR; };")
            fileRefs.append("\t\t\(extSourceRefID) = {isa = PBXFileReference; lastKnownFileType = sourcecode.swift; path = \"\(item.sourceRelPath)\"; sourceTree = \"<group>\"; };")

            containerProxies.append(
                "\t\t\(proxyID) = {isa = PBXContainerItemProxy; containerPortal = \(projectID); proxyType = 1; remoteGlobalIDString = \(extTargetID); remoteInfo = \"\(item.target.name)\"; };"
            )
            targetDependencies.append(
                "\t\t\(depID) = {isa = PBXTargetDependency; target = \(extTargetID); targetProxy = \(proxyID); };"
            )
            sourcesPhases.append(
                "\t\t\(extSourcesPhaseID) = {isa = PBXSourcesBuildPhase; buildActionMask = 2147483647; files = (\(extSourceBuildID), ); runOnlyForDeploymentPostprocessing = 0; };"
            )

            let extEntSetting = item.entitlementRelPath.map { "\t\t\t\tCODE_SIGN_ENTITLEMENTS = \"\($0)\";\n" } ?? ""
            buildConfigs.append(
                """
                \t\t\(extDebugConfigID) /* Debug */ = {
                \t\t\tisa = XCBuildConfiguration;
                \t\t\tbuildSettings = {
                \t\t\t\tAPPLICATION_EXTENSION_API_ONLY = YES;
                \(extEntSetting)\t\t\t\tCODE_SIGN_STYLE = Automatic;
                \t\t\t\tDEVELOPMENT_TEAM = \(request.teamID);
                \t\t\t\tINFOPLIST_FILE = "\(item.infoPlistRelPath)";
                \t\t\t\tLD_RUNPATH_SEARCH_PATHS = "$(inherited) @executable_path/Frameworks @executable_path/../../Frameworks";
                \t\t\t\tPRODUCT_BUNDLE_IDENTIFIER = "\(item.target.bundleID)";
                \t\t\t\tPRODUCT_NAME = "$(TARGET_NAME)";
                \t\t\t\tSKIP_INSTALL = YES;
                \t\t\t};
                \t\t\tname = Debug;
                \t\t};
                """
            )
            configLists.append(
                "\t\t\(extConfigListID) = {isa = XCConfigurationList; buildConfigurations = (\(extDebugConfigID), ); defaultConfigurationIsVisible = 0; defaultConfigurationName = Debug; };"
            )
            nativeTargets.append(
                """
                \t\t\(extTargetID) /* \(item.target.name) */ = {
                \t\t\tisa = PBXNativeTarget;
                \t\t\tbuildConfigurationList = \(extConfigListID);
                \t\t\tbuildPhases = (\(extSourcesPhaseID), );
                \t\t\tbuildRules = ();
                \t\t\tdependencies = ();
                \t\t\tname = "\(item.target.name)";
                \t\t\tproductName = "\(item.target.name)";
                \t\t\tproductReference = \(extProductRefID);
                \t\t\tproductType = "com.apple.product-type.app-extension";
                \t\t};
                """
            )
            targetAttributes.append("\t\t\t\t\t\(extTargetID) = { ProvisioningStyle = Automatic; };")
        }

        let appPhasesList = embedBuildFileIDs.isEmpty
            ? "(\(appSourcesPhaseID), )"
            : "(\(appSourcesPhaseID), \(appEmbedPhaseID), )"
        let appDepsList = appDependencyIDs.isEmpty
            ? "()"
            : "(\(appDependencyIDs.joined(separator: ", ")), )"

        nativeTargets.insert(
            """
            \t\t\(appTargetID) /* \(appTarget.name) */ = {
            \t\t\tisa = PBXNativeTarget;
            \t\t\tbuildConfigurationList = \(appConfigListID);
            \t\t\tbuildPhases = \(appPhasesList);
            \t\t\tbuildRules = ();
            \t\t\tdependencies = \(appDepsList);
            \t\t\tname = "\(appTarget.name)";
            \t\t\tproductName = "\(appTarget.name)";
            \t\t\tproductReference = \(appProductRefID);
            \t\t\tproductType = "com.apple.product-type.application";
            \t\t};
            """,
            at: 0
        )

        let copyFilesSection: String
        if embedBuildFileIDs.isEmpty {
            copyFilesSection = ""
        } else {
            copyFilesSection = """
            /* Begin PBXCopyFilesBuildPhase section */
            \t\t\(appEmbedPhaseID) /* Embed App Extensions */ = {
            \t\t\tisa = PBXCopyFilesBuildPhase;
            \t\t\tbuildActionMask = 2147483647;
            \t\t\tdstPath = "";
            \t\t\tdstSubfolderSpec = 13;
            \t\t\tfiles = (\(embedBuildFileIDs.joined(separator: ", ")), );
            \t\t\tname = "Embed App Extensions";
            \t\t\trunOnlyForDeploymentPostprocessing = 0;
            \t\t};
            /* End PBXCopyFilesBuildPhase section */
            """
        }

        let pbxproj = """
        // !$*UTF8*$!
        {
        \tarchiveVersion = 1;
        \tclasses = {};
        \tobjectVersion = 56;
        \tobjects = {

        /* Begin PBXBuildFile section */
        \(buildFiles.joined(separator: "\n"))
        /* End PBXBuildFile section */

        /* Begin PBXContainerItemProxy section */
        \(containerProxies.joined(separator: "\n"))
        /* End PBXContainerItemProxy section */

        \(copyFilesSection)

        /* Begin PBXFileReference section */
        \(fileRefs.joined(separator: "\n"))
        /* End PBXFileReference section */

        /* Begin PBXGroup section */
        \t\t\(mainGroupID) = {isa = PBXGroup; children = (\(mainGroupChildren.joined(separator: ", ")), \(productsGroupID), ); sourceTree = "<group>"; };
        \t\t\(productsGroupID) /* Products */ = {isa = PBXGroup; children = (\(productsChildren.joined(separator: ", ")), ); name = Products; sourceTree = "<group>"; };
        /* End PBXGroup section */

        /* Begin PBXNativeTarget section */
        \(nativeTargets.joined(separator: "\n"))
        /* End PBXNativeTarget section */

        /* Begin PBXProject section */
        \t\t\(projectID) /* Project object */ = {
        \t\t\tisa = PBXProject;
        \t\t\tattributes = {
        \t\t\t\tBuildIndependentTargetsInParallel = 1;
        \t\t\t\tTargetAttributes = {
        \(targetAttributes.joined(separator: "\n"))
        \t\t\t\t};
        \t\t\t};
        \t\t\tbuildConfigurationList = \(projectConfigListID);
        \t\t\tcompatibilityVersion = "Xcode 14.0";
        \t\t\tdevelopmentRegion = en;
        \t\t\thasScannedForEncodings = 0;
        \t\t\tknownRegions = (en, Base);
        \t\t\tmainGroup = \(mainGroupID);
        \t\t\tproductRefGroup = \(productsGroupID);
        \t\t\tprojectDirPath = "";
        \t\t\tprojectRoot = "";
        \t\t\ttargets = (\(allTargetIDs.joined(separator: ", ")), );
        \t\t};
        /* End PBXProject section */

        /* Begin PBXSourcesBuildPhase section */
        \(sourcesPhases.joined(separator: "\n"))
        /* End PBXSourcesBuildPhase section */

        /* Begin PBXTargetDependency section */
        \(targetDependencies.joined(separator: "\n"))
        /* End PBXTargetDependency section */

        /* Begin XCBuildConfiguration section */
        \(buildConfigs.joined(separator: "\n"))
        /* End XCBuildConfiguration section */

        /* Begin XCConfigurationList section */
        \(configLists.joined(separator: "\n"))
        /* End XCConfigurationList section */
        \t};
        \trootObject = \(projectID) /* Project object */;
        }
        """

        try pbxproj.write(
            to: projectURL.appendingPathComponent("project.pbxproj"),
            atomically: true,
            encoding: .utf8
        )

        let schemeName = appTarget.name
        let schemeXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <Scheme LastUpgradeVersion = "1600" version = "1.7">
           <BuildAction parallelizeBuildables = "YES" buildImplicitDependencies = "YES">
              <BuildActionEntries>
                 <BuildActionEntry buildForTesting = "NO" buildForRunning = "YES" buildForProfiling = "NO" buildForArchiving = "NO" buildForAnalyzing = "NO">
                    <BuildableReference
                       BuildableIdentifier = "primary"
                       BlueprintIdentifier = "\(appTargetID)"
                       BuildableName = "\(appTarget.name).app"
                       BlueprintName = "\(appTarget.name)"
                       ReferencedContainer = "container:Stub.xcodeproj">
                    </BuildableReference>
                 </BuildActionEntry>
              </BuildActionEntries>
           </BuildAction>
        </Scheme>
        """
        try schemeXML.write(
            to: schemesDir.appendingPathComponent("\(schemeName).xcscheme"),
            atomically: true,
            encoding: .utf8
        )

        return GeneratedXcodeProject(
            projectURL: projectURL,
            schemeName: schemeName,
            entitlementFiles: entitlementFiles,
            extensionInfoPlists: extensionInfoPlists
        )
    }

    static func buildXcodebuildArguments(
        projectURL: URL,
        schemeName: String,
        derivedDataURL: URL,
        deviceUDID: String?
    ) -> [String] {
        let destination: String
        if let udid = deviceUDID?.trimmingCharacters(in: .whitespacesAndNewlines), !udid.isEmpty {
            destination = "id=\(udid)"
        } else {
            destination = "generic/platform=iOS"
        }
        return [
            "-project", projectURL.path,
            "-scheme", schemeName,
            "-configuration", "Debug",
            "-destination", destination,
            "-derivedDataPath", derivedDataURL.path,
            "-allowProvisioningUpdates",
            "-allowProvisioningDeviceRegistration",
            "build",
        ]
    }

    static func summarizeError(from output: String) -> String {
        let lower = output.lowercased()
        let rawLines = extractRawErrorLines(from: output)

        let hint: String
        if lower.contains("no account for team") || lower.contains("no accounts with app store connect") {
            hint = "Xcode 尚未登入對應 Team 的 Apple 帳號，請先開啟 Xcode「設定 → Accounts」登入，或確認步驟 3 選擇的開發者憑證是否正確。"
        } else if lower.contains("failed to register bundle identifier") || lower.contains("cannot be registered") {
            hint = "無法向 Apple 註冊此 Bundle ID，請確認步驟 3 的開發者憑證／Team 是否正確，或更換一個唯一的 Bundle ID。"
        } else if lower.contains("maximum number of registered") || lower.contains("maximum number of apps") {
            hint = "此 Apple 帳號已達免費開發者上限，請確認步驟 3 是否選錯開發者憑證／Team，或查看下方 Xcode 原始錯誤。"
        } else if lower.contains("capability") && (lower.contains("not supported") || lower.contains("cannot be enabled")) {
            hint = "此 Apple 帳號不支援部分權限，請先勾選略過不支援的額外權限（例如記憶體增額）後再申請描述檔。"
        } else if lower.contains("unable to find a destination matching") {
            hint = "Xcode 找不到所選的 USB 裝置，請確認手機已解鎖、信任此電腦，且 Xcode 裝置清單看得到這台 iPhone。"
        } else {
            hint = "Xcode 產生描述檔未完成。"
        }

        guard !rawLines.isEmpty else { return hint }
        return "\(hint)\n\nXcode 原始錯誤：\n" + rawLines.joined(separator: "\n")
    }

    private static func extractRawErrorLines(from output: String) -> [String] {
        let lines = output
            .split(whereSeparator: \.isNewline)
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        var seen = Set<String>()
        let errorLines = lines.filter { line in
            let lower = line.lowercased()
            return lower.contains("error:") || lower.contains("** build failed **")
        }.filter { seen.insert($0).inserted }

        if !errorLines.isEmpty {
            return Array(errorLines.prefix(6))
        }
        return Array(lines.suffix(8))
    }

    func provision(
        _ request: ProvisionRequest,
        onProgress: @escaping @Sendable (String) -> Void
    ) async throws {
        guard XcodeIdentityDiscovery.isFullXcodeAvailable() else {
            throw InstallerError(message: "找不到完整版 Xcode，請先安裝 Xcode 並在 Xcode 登入 Apple 帳號。")
        }

        let work = FileManager.default.temporaryDirectory
            .appendingPathComponent("sideloading-provision-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }

        onProgress("產生暫存 Xcode 專案（共 \(request.targets.count) 個簽署目標，Team \(request.teamID)）…")
        let generated = try Self.generateProject(for: request, in: work)
        let derived = work.appendingPathComponent("DerivedData", isDirectory: true)
        let arguments = Self.buildXcodebuildArguments(
            projectURL: generated.projectURL,
            schemeName: generated.schemeName,
            derivedDataURL: derived,
            deviceUDID: request.deviceUDID
        )

        onProgress("透過 Xcode 背景向 Apple 申請／更新描述檔（不會安裝到手機）…")
        let (status, output) = try await runProcess(
            executableURL: URL(filePath: "/usr/bin/xcodebuild"),
            arguments: arguments,
            outputDirectory: work
        )
        guard status == 0 else {
            // If targeting a specific device UDID failed because CoreDevice hasn't prepared it,
            // fall back once to generic/platform=iOS so Xcode can still refresh profiles.
            if request.deviceUDID != nil,
               output.lowercased().contains("unable to find a destination matching") {
                onProgress("Xcode 暫時無法直接指定此裝置，改用通用 iOS 目標重新申請描述檔…")
                let fallbackArgs = Self.buildXcodebuildArguments(
                    projectURL: generated.projectURL,
                    schemeName: generated.schemeName,
                    derivedDataURL: derived,
                    deviceUDID: nil
                )
                let (fallbackStatus, fallbackOutput) = try await runProcess(
                    executableURL: URL(filePath: "/usr/bin/xcodebuild"),
                    arguments: fallbackArgs,
                    outputDirectory: work
                )
                guard fallbackStatus == 0 else {
                    for line in Self.extractRawErrorLines(from: fallbackOutput) {
                        onProgress(line)
                    }
                    throw InstallerError(message: Self.summarizeError(from: fallbackOutput))
                }
                return
            }
            for line in Self.extractRawErrorLines(from: output) {
                onProgress(line)
            }
            throw InstallerError(message: Self.summarizeError(from: output))
        }
    }

    func cancel() {
        lock.lock()
        let current = activeProcess
        lock.unlock()
        if let current, current.isRunning {
            current.terminate()
        }
    }

    // MARK: - Subprocess execution

    /// Runs a subprocess capturing combined stdout/stderr into a temporary file so
    /// arbitrarily large output (e.g. >64 KB from `xcodebuild`) can never deadlock a pipe.
    func runProcess(
        executableURL: URL,
        arguments: [String],
        outputDirectory: URL,
        timeoutSeconds: TimeInterval = 180
    ) async throws -> (Int32, String) {
        let logURL = outputDirectory.appendingPathComponent("process-\(UUID().uuidString).log")
        guard FileManager.default.createFile(atPath: logURL.path, contents: nil),
              let writeHandle = try? FileHandle(forWritingTo: logURL) else {
            throw InstallerError(message: "無法建立暫存紀錄檔以執行 \(executableURL.lastPathComponent)。")
        }
        defer { try? FileManager.default.removeItem(at: logURL) }

        final class TimeoutState: @unchecked Sendable {
            private let lock = NSLock()
            private var finished = false
            private var timedOut = false

            func markTimedOutIfRunning() -> Bool {
                lock.lock()
                defer { lock.unlock() }
                guard !finished else { return false }
                timedOut = true
                return true
            }

            func finishAndCheckTimedOut() -> Bool {
                lock.lock()
                defer { lock.unlock() }
                finished = true
                return timedOut
            }
        }

        return try await withCheckedThrowingContinuation { continuation in
            let process = Process()
            process.executableURL = executableURL
            process.arguments = arguments
            process.standardOutput = writeHandle
            process.standardError = writeHandle

            let state = TimeoutState()

            let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
            timer.schedule(deadline: .now() + timeoutSeconds)
            timer.setEventHandler {
                if state.markTimedOutIfRunning(), process.isRunning {
                    process.terminate()
                }
            }
            timer.resume()

            lock.lock()
            activeProcess = process
            lock.unlock()

            process.terminationHandler = { [weak self] terminated in
                timer.cancel()
                self?.lock.lock()
                if self?.activeProcess === terminated {
                    self?.activeProcess = nil
                }
                self?.lock.unlock()

                let didTimeout = state.finishAndCheckTimedOut()

                try? writeHandle.close()
                let data = (try? Data(contentsOf: logURL)) ?? Data()
                let combined = String(decoding: data, as: UTF8.self)
                if didTimeout {
                    continuation.resume(throwing: InstallerError(
                        message: "執行 \(executableURL.lastPathComponent) 逾時（超過 \(Int(timeoutSeconds)) 秒），已自動中止。"
                    ))
                } else {
                    continuation.resume(returning: (terminated.terminationStatus, combined))
                }
            }

            do {
                try process.run()
            } catch {
                timer.cancel()
                try? writeHandle.close()
                lock.lock()
                activeProcess = nil
                lock.unlock()
                continuation.resume(throwing: InstallerError(
                    message: "無法啟動 \(executableURL.lastPathComponent)：\(error.localizedDescription)"
                ))
            }
        }
    }

    private static func sanitizedTargetName(_ raw: String, fallback: String) -> String {
        let filtered = raw.filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }
        guard let first = filtered.first else { return fallback }
        return first.isNumber ? "T\(filtered)" : filtered
    }

    private static func normalizedDeploymentTarget(_ minimumOS: String) -> String {
        let parts = minimumOS.split(separator: ".").compactMap { Int($0) }
        guard let major = parts.first, major >= 12 else { return "15.0" }
        let minor = parts.count > 1 ? parts[1] : 0
        return "\(major).\(minor)"
    }
}
