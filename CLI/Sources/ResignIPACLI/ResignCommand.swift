import ArgumentParser
import Darwin
import Foundation
import ResignKit

/// Keep in step with SideLoading/Info.plist's CFBundleShortVersionString;
/// Tools/prepare_release.py compares the two when tagging a release.
let toolVersion = "0.3.3"
/// The release workflow compares this exact string; see release.yml.
let versionBanner = "resign-ipa \(toolVersion)"

@main
enum Entry {
    /// Names a subcommand when none was given, so that `--help` documents
    /// re-signing rather than listing two subcommands. Re-signing is what
    /// nearly every invocation wants, and `defaultSubcommand` alone covers
    /// arguments but not help.
    static func main() {
        var arguments = Array(CommandLine.arguments.dropFirst())
        let subcommands = ["resign", "inspect", "help"]
        if arguments.first.map({ !subcommands.contains($0) }) ?? true {
            arguments.insert("resign", at: 0)
        }
        ResignIPA.main(arguments)
    }
}

struct ResignIPA: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "resign-ipa",
        abstract: "使用提供的 IPA、P12 與描述檔重簽；原始檔保持不變。",
        version: versionBanner,
        subcommands: [Resign.self, Inspect.self],
        defaultSubcommand: Resign.self)
}

/// Emits newline-delimited JSON for a caller that drives this as a worker.
struct EventOutput {
    let enabled: Bool

    func progress(_ message: String) {
        if enabled {
            emit(["type": "progress", "message": message, "stage": "sign"])
        } else {
            FileHandle.standardError.write(Data((message + "\n").utf8))
        }
    }

    func result<T: Encodable>(_ value: T) throws {
        guard enabled else { return }
        let encoder = JSONEncoder()
        guard let data = try? encoder.encode(value),
              let payload = try? JSONSerialization.jsonObject(with: data) else { return }
        emit(["type": "result", "data": payload])
    }

    func failure(_ message: String) {
        if enabled {
            emit(["type": "error", "message": message])
        } else {
            FileHandle.standardError.write(Data(("作業未完成：" + message + "\n").utf8))
        }
    }

    private func emit(_ payload: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: payload,
                                                     options: [.withoutEscapingSlashes]) else { return }
        FileHandle.standardOutput.write(data + Data("\n".utf8))
    }
}

struct Inspect: ParsableCommand {
    static let configuration = CommandConfiguration(abstract: "檢查 IPA 並輸出 JSON")

    @Flag(name: .customLong("json"), help: "供 GUI 使用的逐行 JSON 事件")
    var jsonEvents = false

    @Argument(help: "要檢查的 .ipa")
    var ipa: String

    func run() throws {
        let events = EventOutput(enabled: jsonEvents)
        do {
            let inspection = try Resigner.inspect(URL(fileURLWithPath: ipa))
            if jsonEvents {
                try events.result(inspection)
            } else {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
                let data = try encoder.encode(inspection)
                print(String(decoding: data, as: UTF8.self))
            }
        } catch {
            events.failure(describe(error))
            throw ExitCode(1)
        }
    }
}

struct Resign: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "使用提供的 IPA、P12 與描述檔重簽；原始檔保持不變。",
        version: versionBanner)

    @Flag(name: .customLong("json"), help: "供 GUI 使用的逐行 JSON 事件")
    var jsonEvents = false

    @Flag(name: .customShort("v"), help: "顯示工具版本")
    var showVersion = false

    @Option(help: "要重簽的 .ipa")
    var ipa: String = ""

    @Option(name: [.customLong("certificate"), .customLong("p12")],
            help: "包含憑證與私鑰的 .p12／.pfx")
    var certificate: String = ""

    @Option(help: "主 App 的描述檔")
    var profile: String = ""

    @Option(name: [.customLong("output"), .customShort("o")],
            help: "可省略；預設在來源資料夾產生 原檔名-signed.ipa，同名時加編號")
    var output: String?

    @Option(name: .customLong("extension-profile"),
            help: ArgumentHelp("為 Extension 指定描述檔，可重複", valueName: "BUNDLE_ID=PATH"))
    var extensionProfile: [String] = []

    @Option(name: .customLong("bundle-id"), help: "留空依描述檔決定；萬用描述檔預設保留原 ID")
    var bundleIdentifier: String?

    @Option(name: .customLong("app-group"),
            help: ArgumentHelp("App Group 對照，可重複", valueName: "OLD=NEW"))
    var appGroup: [String] = []

    @Option(name: .customLong("omit-capability"),
            help: "略過 health-records、healthkit-background 或 increased-memory，可重複")
    var omitCapability: [String] = []

    @Option(help: "裝置 UDID；僅檢查描述檔是否包含此裝置")
    var device: String?

    @Option(name: .customLong("password-env"),
            help: ArgumentHelp("從指定環境變數讀取密碼", valueName: "NAME"))
    var passwordEnvironment: String?

    @Flag(name: .customLong("password-stdin"), help: "透過標準輸入讀取密碼")
    var passwordStdin = false

    @Flag(help: "覆寫既有輸出；仍禁止覆寫輸入檔")
    var force = false

    func validate() throws {
        // These are required for a real run, but -v must work without them.
        if !showVersion {
            for (value, name) in [(ipa, "--ipa"), (certificate, "--certificate"), (profile, "--profile")]
            where value.isEmpty {
                throw ValidationError("缺少必要選項 '\(name)'。")
            }
        }
        if passwordEnvironment != nil && passwordStdin {
            throw ValidationError("--password-env 與 --password-stdin 不能同時使用。")
        }
    }

    func run() throws {
        if showVersion {
            print(versionBanner)
            return
        }
        let events = EventOutput(enabled: jsonEvents)
        do {
            let result = try perform(events)
            if jsonEvents {
                try events.result(result)
            } else {
                print("重簽完成：\(result.output)")
                print("Bundle ID：\(result.bundleID)")
                print("描述檔到期：\(result.expires)")
            }
        } catch {
            events.failure(describe(error))
            throw ExitCode(1)
        }
    }

    private func perform(_ events: EventOutput) throws -> ResignResult {
        let extensions = try mappings(extensionProfile)
        let groups = try mappings(appGroup)
        let unknown = Set(omitCapability).subtracting(ResignKit.Entitlements.optional.map(\.id))
        guard unknown.isEmpty else {
            throw ResignError("不支援略過此權限：" + unknown.sorted().joined(separator: "、"))
        }
        return try Resigner.resign(
            source: URL(fileURLWithPath: ipa),
            certificate: URL(fileURLWithPath: certificate),
            profile: URL(fileURLWithPath: profile),
            output: output.map { URL(fileURLWithPath: $0) },
            password: try readPassword(),
            extensionProfiles: extensions.mapValues { URL(fileURLWithPath: $0) },
            bundleIdentifier: bundleIdentifier,
            appGroups: groups,
            omitting: Set(omitCapability),
            device: device,
            force: force,
            onProgress: events.progress)
    }

    private func readPassword() throws -> String {
        if let name = passwordEnvironment {
            guard let value = ProcessInfo.processInfo.environment[name] else {
                throw ResignError("找不到密碼環境變數：\(name)")
            }
            unsetenv(name)
            return value
        }
        if passwordStdin {
            let data = FileHandle.standardInput.readDataToEndOfFile()
            return String(decoding: data, as: UTF8.self)
        }
        guard isatty(STDIN_FILENO) == 1 else {
            throw ResignError("非互動模式請指定 --password-env 或 --password-stdin；空密碼也需明確提供。")
        }
        guard let entered = getpass("P12 密碼（若無密碼直接按 Enter）：") else {
            throw ResignError("無法讀取密碼。")
        }
        return String(cString: entered)
    }

    /// Parses repeated `KEY=VALUE` options, rejecting duplicate keys.
    private func mappings(_ values: [String]) throws -> [String: String] {
        var result: [String: String] = [:]
        for value in values {
            guard let separator = value.firstIndex(of: "=") else {
                throw ResignError("格式必須是 原識別碼=新群組或描述檔路徑")
            }
            let key = String(value[value.startIndex..<separator])
            let mapped = String(value[value.index(after: separator)...])
            guard !key.isEmpty, !mapped.isEmpty else {
                throw ResignError("格式必須是 原識別碼=新群組或描述檔路徑")
            }
            guard result[key] == nil else {
                throw ResignError("重複指定識別碼：\(key)")
            }
            result[key] = mapped
        }
        return result
    }
}

/// Unwraps the message a `ResignError` carries, falling back for anything else.
func describe(_ error: Error) -> String {
    (error as? ResignError)?.message ?? error.localizedDescription
}
