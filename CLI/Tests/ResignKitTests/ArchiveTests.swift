import Foundation
import Testing
@testable import ResignKit

@Suite("封存檢查")
struct ArchiveTests {
    @Test("拒絕路徑穿越，且在解開任何檔案前就擋下")
    func rejectsPathTraversal() throws {
        let scratch = try Scratch()
        let source = scratch.url.appendingPathComponent("Test.ipa")
        try Fixture.ipa(at: source, extra: [.init(name: "../escaped", contents: Data("no".utf8))])
        let destination = try scratch.directory("out")

        expectFailure("不安全") { try IPAArchive.extract(source, into: destination) }
        #expect(!FileManager.default.fileExists(atPath: destination.appendingPathComponent("Payload").path))
        #expect(!FileManager.default.fileExists(atPath: scratch.url.appendingPathComponent("escaped").path))
    }

    @Test("拒絕符號連結")
    func rejectsSymlink() throws {
        let scratch = try Scratch()
        let source = scratch.url.appendingPathComponent("Test.ipa")
        try Fixture.ipa(at: source, extra: [
            .init(name: "Payload/Test.app/evil", contents: Data("/etc/passwd".utf8), mode: S_IFLNK | 0o777)
        ])
        expectFailure("符號連結") { _ = try ArchiveGuard.inspect(source) }
    }

    @Test("拒絕大小寫衝突的路徑")
    func rejectsCaseCollision() throws {
        let scratch = try Scratch()
        let source = scratch.url.appendingPathComponent("Test.ipa")
        try Fixture.ipa(at: source, extra: [.init(name: "payload/test.app/main", contents: Data("x".utf8))])
        expectFailure("大小寫衝突") { _ = try ArchiveGuard.inspect(source) }
    }

    /// ZIPFoundation drops encrypted entries instead of reporting them, so this
    /// check is all that stands between a protected archive and a silently
    /// incomplete extraction.
    @Test("拒絕加密 ZIP，而不是靜默跳過該項目")
    func rejectsEncryptedEntry() throws {
        let scratch = try Scratch()
        let source = scratch.url.appendingPathComponent("Test.ipa")
        try Fixture.ipa(at: source, extra: [
            .init(name: "Payload/Test.app/secret", contents: Data("hidden".utf8), flags: 1)
        ])
        expectFailure("加密 ZIP") { _ = try ArchiveGuard.inspect(source) }
    }

    @Test("在寫入任何檔案前就擋下超過展開上限的封存")
    func rejectsExpansionLimit() throws {
        let scratch = try Scratch()
        let source = scratch.url.appendingPathComponent("Test.ipa")
        try Fixture.ipa(at: source, extra: (0..<3).map {
            .init(name: "Payload/Test.app/huge-\($0)", declaredSize: 4_200_000_000)
        })
        expectFailure("8 GB") { _ = try ArchiveGuard.inspect(source) }
    }

    @Test("解開有效的 IPA 並保留執行位元")
    func extractsPreservingExecutableBit() throws {
        let scratch = try Scratch()
        let source = scratch.url.appendingPathComponent("Test.ipa")
        try Fixture.ipa(at: source)
        let destination = try scratch.directory("out")

        let app = try IPAArchive.extract(source, into: destination)
        #expect(app.lastPathComponent == "Test.app")

        let modeOf = { (url: URL) -> Int in
            let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
            return (attributes?[.posixPermissions] as? NSNumber)?.intValue ?? 0
        }
        #expect(modeOf(app.appendingPathComponent("Main")) == 0o755)
        #expect(modeOf(app.appendingPathComponent("Info.plist")) == 0o644)
    }

    @Test("Payload 必須正好包含一個 .app")
    func requiresSingleApplication() throws {
        let scratch = try Scratch()
        let source = scratch.url.appendingPathComponent("Test.ipa")
        var builder = RawZipBuilder()
        builder.items = [.init(name: "Payload/readme.txt", contents: Data("nothing".utf8))]
        try builder.write(to: source)
        let destination = try scratch.directory("out")

        expectFailure("一個主要 .app") { try IPAArchive.extract(source, into: destination) }
    }

    @Test("打包後能原樣解回來")
    func packRoundTrip() throws {
        let scratch = try Scratch()
        let source = scratch.url.appendingPathComponent("Test.ipa")
        try Fixture.ipa(at: source)
        let first = try scratch.directory("first")
        try IPAArchive.extract(source, into: first)

        let repacked = scratch.url.appendingPathComponent("Repacked.ipa")
        try IPAArchive.pack(first, to: repacked)
        let second = try scratch.directory("second")
        let app = try IPAArchive.extract(repacked, into: second)

        #expect(app.lastPathComponent == "Test.app")
        let original = try Data(contentsOf: first.appendingPathComponent("Payload/Test.app/Main"))
        let roundTripped = try Data(contentsOf: app.appendingPathComponent("Main"))
        #expect(original == roundTripped)
    }
}
