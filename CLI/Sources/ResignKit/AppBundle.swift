import Foundation

/// One signable bundle: the application itself, or one of its extensions.
public struct AppBundle: Sendable {
    public let url: URL
    public var info: [String: PlistValue]

    public var identifier: String { info["CFBundleIdentifier"]?.string ?? "" }
    public var executableName: String { info["CFBundleExecutable"]?.string ?? "" }
    public var executable: URL { url.appendingPathComponent(executableName) }
    public var name: String { url.lastPathComponent }
    public var minimumOS: String { info["MinimumOSVersion"]?.string ?? "0" }
    public var version: String { info["CFBundleShortVersionString"]?.string ?? "—" }
    public var displayName: String {
        info["CFBundleDisplayName"]?.string
            ?? info["CFBundleName"]?.string
            ?? url.deletingPathExtension().lastPathComponent
    }
    /// Groups a SideStore-style host declares for its extensions to share.
    public var declaredAppGroups: [String] { info["ALTAppGroups"]?.strings ?? [] }
    public var extensionPointIdentifier: String? {
        info["NSExtension"]?.dictionary?["NSExtensionPointIdentifier"]?.string
    }
    /// A Watch extension names the app it belongs to; those are not supported.
    public var watchHostIdentifier: String? {
        info["NSExtension"]?.dictionary?["NSExtensionAttributes"]?
            .dictionary?["WKAppBundleIdentifier"]?.string
    }

    /// Reads and checks a bundle's `Info.plist`.
    public static func read(_ url: URL) throws -> AppBundle {
        guard let info = try? [String: PlistValue].read(
            contentsOf: url.appendingPathComponent("Info.plist")) else {
            throw ResignError("IPA 缺少有效的 Info.plist。")
        }
        let bundle = AppBundle(url: url, info: info)
        guard bundle.identifier.wholeMatch(of: /[A-Za-z0-9\-]+(?:\.[A-Za-z0-9\-]+)+/) != nil else {
            throw ResignError("IPA 的 Bundle ID 無效。")
        }
        let executable = bundle.executableName
        guard !executable.isEmpty, !executable.contains("/"), executable != ".", executable != ".." else {
            throw ResignError("IPA 的執行檔路徑無效。")
        }
        guard FileManager.default.fileExists(atPath: bundle.executable.path) else {
            throw ResignError("IPA 缺少主執行檔。")
        }
        if let platforms = info["CFBundleSupportedPlatforms"]?.strings, !platforms.isEmpty,
           !platforms.contains("iPhoneOS") {
            throw ResignError("請選擇 iPhone 實機的 IPA，不能使用模擬器或其他平台的程式。")
        }
        return bundle
    }

    /// Every bundle to sign, nested ones first so a container is signed after its contents.
    ///
    /// The application itself is always last; ``SigningPlan`` relies on that order.
    public static func all(in app: URL) throws -> [AppBundle] {
        let contents = descendants(of: app)
        guard !contents.contains(where: { $0.pathExtension == "app" }),
              !FileManager.default.fileExists(
                  atPath: app.appendingPathComponent("AppClips").path) else {
            throw ResignError("此版本尚不支援含 Watch App 或 App Clip 的 IPA。")
        }
        let extensions = contents
            .filter { $0.pathExtension == "appex" }
            .sorted { left, right in
                let depth = (left.pathComponents.count, right.pathComponents.count)
                return depth.0 == depth.1 ? left.path < right.path : depth.0 > depth.1
            }
        return try (extensions + [app]).map(AppBundle.read)
    }

    /// Native code that must be signed before the bundle containing it.
    public static func nestedCode(in app: URL) -> [URL] {
        descendants(of: app).filter { ["framework", "dylib"].contains($0.pathExtension) }
    }

    static func descendants(of root: URL) -> [URL] {
        let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)
        return walker?.compactMap { $0 as? URL } ?? []
    }
}

/// Splits a dotted version string, padding to four components.
public func versionComponents(_ value: String) -> [Int] {
    let parts = value.split(separator: ".", omittingEmptySubsequences: false).map { Int($0) }
    guard !parts.isEmpty, !parts.contains(where: { $0 == nil }) else { return [] }
    return parts.compactMap { $0 } + Array(repeating: 0, count: max(0, 4 - parts.count))
}

/// Whether `left` names an older release than `right`, ignoring trailing zeroes.
public func versionIsOlder(_ left: String, than right: String) -> Bool {
    let (first, second) = (versionComponents(left), versionComponents(right))
    for index in 0..<max(first.count, second.count) {
        let a = index < first.count ? first[index] : 0
        let b = index < second.count ? second[index] : 0
        if a != b { return a < b }
    }
    return false
}
