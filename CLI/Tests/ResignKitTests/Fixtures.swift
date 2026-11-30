import Foundation
import Testing
@testable import ResignKit

/// Asserts the operation fails with a `ResignError` whose message contains `fragment`.
func expectFailure(
    _ fragment: String,
    sourceLocation: SourceLocation = #_sourceLocation,
    _ operation: () throws -> Void
) {
    do {
        try operation()
        Issue.record("預期應該失敗，但成功了。", sourceLocation: sourceLocation)
    } catch let error as ResignError {
        #expect(error.message.contains(fragment),
                "錯誤訊息未包含「\(fragment)」：\(error.message)",
                sourceLocation: sourceLocation)
    } catch {
        Issue.record("丟出非預期的錯誤：\(error)", sourceLocation: sourceLocation)
    }
}

/// A scratch directory removed when the test finishes.
final class Scratch {
    let url: URL

    init() throws {
        url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("resignkit-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    func directory(_ name: String) throws -> URL {
        let child = url.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
        return child
    }

    deinit {
        try? FileManager.default.removeItem(at: url)
    }
}

enum Fixture {
    /// A minimal 64-bit Mach-O carrying one LC_ENCRYPTION_INFO_64 command.
    static func executable(encrypted: Bool = false) -> Data {
        var data = Data()
        for value: UInt32 in [0xFEED_FACF, 0x0100_000C, 0, 2, 1, 24, 0, 0] {
            data.append(contentsOf: withUnsafeBytes(of: value.littleEndian, Array.init))
        }
        for value: UInt32 in [0x2C, 24, 0, 0, encrypted ? 1 : 0, 0] {
            data.append(contentsOf: withUnsafeBytes(of: value.littleEndian, Array.init))
        }
        return data
    }

    /// A universal binary whose *second* slice is the encrypted one.
    static func fatExecutable() -> Data {
        let first = executable()
        let second = executable(encrypted: true)
        var header = Data()
        func append(_ values: [UInt32]) {
            for value in values {
                header.append(contentsOf: withUnsafeBytes(of: value.bigEndian, Array.init))
            }
        }
        append([0xCAFE_BABE, 2])
        append([0x0100_000C, 0, 48, UInt32(first.count), 0])
        append([0x0100_000C, 1, 48 + UInt32(first.count), UInt32(second.count), 0])
        return header + first + second
    }

    static func infoPlist(identifier: String, executable: String = "Main") -> Data {
        let info: [String: PlistValue] = [
            "CFBundleIdentifier": .string(identifier),
            "CFBundleExecutable": .string(executable),
            "CFBundleDisplayName": .string("Test App"),
            "CFBundleShortVersionString": .string("1.0"),
            "MinimumOSVersion": .string("17.0"),
            "CFBundleSupportedPlatforms": .array([.string("iPhoneOS")]),
        ]
        return (try? PlistValue.data(from: info)) ?? Data()
    }

    /// A well-formed single-app IPA, optionally with extra entries appended.
    static func ipa(at url: URL, encrypted: Bool = false, extra: [RawZipBuilder.Item] = []) throws {
        var builder = RawZipBuilder()
        builder.items = [
            .init(name: "Payload/Test.app/Info.plist", contents: infoPlist(identifier: "example.test")),
            .init(name: "Payload/Test.app/Main", contents: executable(encrypted: encrypted),
                  mode: S_IFREG | 0o755),
        ] + extra
        try builder.write(to: url)
    }
}
