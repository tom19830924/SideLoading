import Foundation
import ResignKit

struct BundleEntitlementDetail: Sendable, Equatable {
    let name: String
    let bundleID: String
    let isApplication: Bool
    let extensionPointIdentifier: String?
    let appGroups: [String]
    let entitlements: [String: PlistValue]
}

struct IPAProvisioningDetails: Sendable {
    let ipa: IPAInfo
    let declaredAppGroups: [String]
    let bundles: [BundleEntitlementDetail]
}

enum IPADetailInspector {
    /// Extracts an IPA once into a throwaway directory via ResignKit and returns
    /// both the standard inspection summary and per-bundle entitlement details.
    static func inspect(_ source: URL) throws -> IPAProvisioningDetails {
        let work = FileManager.default.temporaryDirectory
            .appendingPathComponent("sideloading-inspect-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }

        let app = try IPAArchive.extract(source, into: work)
        let bundles = try AppBundle.all(in: app)
        guard let application = bundles.last else {
            throw ResignError("IPA 的 Payload 必須包含一個主要 .app。")
        }

        var encrypted = false
        var requests: [(bundle: String, values: [String: PlistValue])] = []
        var details: [BundleEntitlementDetail] = []
        var declaredGroups: [String] = []
        var seenGroups = Set<String>()

        for bundle in bundles {
            if try MachO.isEncrypted(bundle.executable) {
                encrypted = true
            }
            let values = try Entitlements.read(from: bundle.url)
            requests.append((bundle: bundle.name, values: values))

            var bundleGroups: [String] = []
            var seenInBundle = Set<String>()
            for group in (values[Entitlements.appGroups]?.strings ?? []) + bundle.declaredAppGroups {
                if seenInBundle.insert(group).inserted {
                    bundleGroups.append(group)
                }
                if seenGroups.insert(group).inserted {
                    declaredGroups.append(group)
                }
            }

            details.append(BundleEntitlementDetail(
                name: bundle.name,
                bundleID: bundle.identifier,
                isApplication: bundle.url == application.url,
                extensionPointIdentifier: bundle.extensionPointIdentifier,
                appGroups: bundleGroups,
                entitlements: values
            ))
        }

        let capabilities = Entitlements.optionalCapabilities(in: requests)
        let size = (try? source.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        let ipa = IPAInfo(
            name: application.displayName,
            bundleID: application.identifier,
            version: application.version,
            minimumOS: application.info["MinimumOSVersion"]?.string ?? "—",
            size: Int64(size),
            extensionCount: bundles.count - 1,
            extensions: bundles.dropLast().map {
                ExtensionInfo(name: $0.displayName, bundleID: $0.identifier)
            },
            healthRecordsRequested: capabilities.contains { $0.id == "health-records" },
            optionalCapabilities: capabilities.map(CapabilityOption.init),
            encrypted: encrypted,
            fileName: source.lastPathComponent
        )
        return IPAProvisioningDetails(
            ipa: ipa,
            declaredAppGroups: declaredGroups,
            bundles: details
        )
    }
}
