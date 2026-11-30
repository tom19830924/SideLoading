import Foundation
import ZIPFoundation

/// Reads and writes IPA archives.
///
/// Every archive is checked by ``ArchiveGuard`` before a byte is extracted, and the
/// entry count is compared against what ZIPFoundation iterates, so an archive the
/// library quietly reads as partial cannot pass as a complete one.
public enum IPAArchive {
    /// Extracts `source` into `destination` and returns the one application bundle it holds.
    @discardableResult
    public static func extract(_ source: URL, into destination: URL) throws -> URL {
        let source = source.resolvingSymlinksInPath()
        var isDirectory: ObjCBool = false
        guard source.pathExtension.lowercased() == "ipa",
              FileManager.default.fileExists(atPath: source.path, isDirectory: &isDirectory),
              !isDirectory.boolValue else {
            throw ResignError("請選擇有效的 .ipa 檔案。")
        }
        let records = try ArchiveGuard.inspect(source)
        try checkFreeSpace(for: records, at: destination)

        let archive: Archive
        do {
            archive = try Archive(url: source, accessMode: .read)
        } catch {
            throw ResignError("無法解開 IPA：\(error.localizedDescription)")
        }
        let entries = Array(archive)
        guard entries.count == records.count else {
            // ZIPFoundation drops records it cannot represent rather than reporting them.
            throw ResignError("IPA 的目錄結構損壞，或含有不支援的項目。")
        }
        for (entry, record) in zip(entries, records) {
            try write(entry, record, from: archive, into: destination)
        }

        let payload = destination.appendingPathComponent("Payload", isDirectory: true)
        let apps = ((try? FileManager.default.contentsOfDirectory(
            at: payload, includingPropertiesForKeys: [.isDirectoryKey])) ?? [])
            .filter { $0.pathExtension == "app" }
        guard apps.count == 1,
              (try? apps[0].resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else {
            throw ResignError("IPA 的 Payload 必須包含一個主要 .app。")
        }
        return apps[0]
    }

    /// Writes every file below `root` into a new archive at `output`.
    static func pack(_ root: URL, to output: URL) throws {
        let archive: Archive
        do {
            archive = try Archive(url: output, accessMode: .create)
        } catch {
            throw ResignError("無法建立 IPA：\(error.localizedDescription)")
        }
        // The enumerator reports resolved paths, so compare components rather than
        // trimming by prefix length: /var and /private/var name the same directory.
        let rootComponents = root.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        for item in try contents(of: root) {
            let components = item.standardizedFileURL.pathComponents
            guard components.count > rootComponents.count,
                  Array(components.prefix(rootComponents.count)) == rootComponents else {
                throw ResignError("無法封裝：項目不在工作目錄內。")
            }
            let relative = components.dropFirst(rootComponents.count).joined(separator: "/")
            do {
                try archive.addEntry(with: relative, fileURL: item, compressionMethod: .deflate)
            } catch {
                throw ResignError("無法封裝 \(relative)：\(error.localizedDescription)")
            }
        }
    }

    // MARK: - Extraction

    private static func write(
        _ entry: Entry, _ record: ArchiveRecord, from archive: Archive, into destination: URL
    ) throws {
        let components = record.name.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        var target = destination
        for component in components {
            target.appendPathComponent(component)
        }
        if entry.type == .directory {
            try createDirectory(target)
            return
        }
        try createDirectory(target.deletingLastPathComponent())
        // Exclusive create: a duplicate path must fail rather than overwrite a sibling.
        let descriptor = open(target.path, O_WRONLY | O_CREAT | O_EXCL, 0o644)
        guard descriptor >= 0 else {
            throw ResignError("無法解開 IPA：無法建立 \(components.joined(separator: "/"))。")
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        do {
            _ = try archive.extract(entry, bufferSize: 1024 * 1024) { chunk in
                try handle.write(contentsOf: chunk)
            }
            try handle.close()
        } catch {
            try? handle.close()
            throw ResignError("無法解開 IPA：\(error.localizedDescription)")
        }
        // Mirror the archive's executable bit only; never carry setuid or group bits across.
        try? FileManager.default.setAttributes(
            [.posixPermissions: record.isExecutable ? 0o755 : 0o644], ofItemAtPath: target.path)
    }

    private static func createDirectory(_ url: URL) throws {
        do {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        } catch {
            throw ResignError("無法解開 IPA：\(error.localizedDescription)")
        }
    }

    private static func checkFreeSpace(for records: [ArchiveRecord], at destination: URL) throws {
        let needed = records.reduce(UInt64(0)) { $0 &+ $1.uncompressedSize } + 256 * 1024 * 1024
        let values = try? destination.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        if let available = values?.volumeAvailableCapacityForImportantUsage,
           available >= 0, UInt64(available) < needed {
            throw ResignError("Mac 的可用空間不足，請先清出空間。")
        }
    }

    /// Every file and directory below `root`, ordered by path so archives are reproducible.
    private static func contents(of root: URL) throws -> [URL] {
        let root = root.resolvingSymlinksInPath()
        guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else {
            throw ResignError("無法讀取要封裝的內容。")
        }
        return walker.compactMap { $0 as? URL }.sorted { $0.path < $1.path }
    }
}
