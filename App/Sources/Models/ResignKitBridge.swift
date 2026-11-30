import Foundation
import ResignKit

/// Maps ResignKit's results onto the view models the interface already uses.
///
/// Re-signing now runs in this process rather than through the Python worker, so
/// these replace what used to arrive as decoded JSON.
extension ExtensionInfo {
    init(_ summary: ExtensionSummary) {
        self.init(name: summary.name, bundleID: summary.bundleID)
    }
}

extension CapabilityOption {
    init(_ request: CapabilityRequest) {
        self.init(id: request.id, title: request.title, impact: request.impact,
                  bundles: request.bundles)
    }
}

extension IPAInfo {
    init(_ inspection: IPAInspection) {
        self.init(name: inspection.name,
                  bundleID: inspection.bundleID,
                  version: inspection.version,
                  minimumOS: inspection.minimumOS,
                  size: inspection.size,
                  extensionCount: inspection.extensionCount,
                  extensions: inspection.extensions.map(ExtensionInfo.init),
                  healthRecordsRequested: inspection.healthRecordsRequested,
                  optionalCapabilities: inspection.optionalCapabilities.map(CapabilityOption.init),
                  encrypted: inspection.encrypted,
                  fileName: inspection.fileName)
    }
}

extension InstallReceipt {
    init(_ result: ResignResult, deviceName: String) {
        self.init(name: result.name, bundleID: result.bundleID, deviceName: deviceName,
                  expires: result.expires, output: result.output)
    }
}

/// What the device worker reports once an already-signed archive is installed.
struct DeviceInstallResult: Decodable, Sendable {
    let deviceName: String
}
