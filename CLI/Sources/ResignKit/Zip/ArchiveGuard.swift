import Foundation

/// One central-directory record, read without trusting a third-party parser.
struct ArchiveRecord: Sendable {
    let name: String
    let flags: UInt16
    let uncompressedSize: UInt64
    let externalAttributes: UInt32

    /// The POSIX mode a Unix writer recorded, or 0 when another platform wrote it.
    var posixMode: mode_t { mode_t(truncatingIfNeeded: externalAttributes >> 16) }
    var isEncrypted: Bool { flags & 1 != 0 }
    var isExecutable: Bool { externalAttributes >> 16 & 0o111 != 0 }
}

/// Validates an archive's central directory before anything is extracted.
///
/// ZIPFoundation silently drops records it cannot represent: `Entry.init` returns
/// nil for an encrypted entry, so a protected archive iterates as a *partial* one
/// rather than reporting a failure. Reading the records ourselves keeps a partial
/// archive from passing as a complete one, and keeps the remaining limits — entry
/// count, expanded size, unsafe paths, symlinks — on checks we control.
enum ArchiveGuard {
    static let maximumEntries = 100_000
    static let maximumExpandedBytes: UInt64 = 8 * 1024 * 1024 * 1024

    private static let endOfCentralDirectory: UInt32 = 0x0605_4b50
    private static let zip64Locator: UInt32 = 0x0706_4b50
    private static let zip64EndOfCentralDirectory: UInt32 = 0x0606_4b50
    private static let centralFileHeader: UInt32 = 0x0201_4b50

    /// Reads and checks every central-directory record of the archive at `url`.
    static func inspect(_ url: URL) throws -> [ArchiveRecord] {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else {
            throw ResignError("無法讀取 IPA。")
        }
        let records = try readRecords(data)
        try validate(records)
        return records
    }

    // MARK: - Central directory

    private static func readRecords(_ data: Data) throws -> [ArchiveRecord] {
        let (entryCount, directoryOffset) = try locateCentralDirectory(data)
        guard entryCount <= UInt64(maximumEntries) else {
            throw ResignError("IPA 解壓縮後超過 8 GB 或檔案數過多。")
        }
        var cursor = Cursor(data, offset: Int(directoryOffset))
        var records: [ArchiveRecord] = []
        records.reserveCapacity(Int(entryCount))
        for _ in 0..<entryCount {
            records.append(try readRecord(&cursor))
        }
        return records
    }

    private static func readRecord(_ cursor: inout Cursor) throws -> ArchiveRecord {
        guard try cursor.uint32() == centralFileHeader else {
            throw ResignError("IPA 的目錄結構損壞。")
        }
        try cursor.skip(4)                               // versionMadeBy, versionNeeded
        let flags = try cursor.uint16()
        try cursor.skip(2 + 2 + 2 + 4)                   // method, modTime, modDate, crc32
        let compressedSize = try cursor.uint32()
        let uncompressedSize = try cursor.uint32()
        let nameLength = Int(try cursor.uint16())
        let extraLength = Int(try cursor.uint16())
        let commentLength = Int(try cursor.uint16())
        try cursor.skip(2 + 2)                           // diskStart, internalAttributes
        let externalAttributes = try cursor.uint32()
        let localHeaderOffset = try cursor.uint32()
        let nameData = try cursor.bytes(nameLength)
        let extra = try cursor.bytes(extraLength)
        try cursor.skip(commentLength)

        // A writer that could not fit a value in 32 bits stores it in a ZIP64 field.
        var expanded = UInt64(uncompressedSize)
        if uncompressedSize == .max {
            expanded = try zip64UncompressedSize(extra)
        }
        _ = compressedSize
        _ = localHeaderOffset
        // Names are raw bytes; decode permissively so an undecodable name is still checked.
        let name = String(data: nameData, encoding: .utf8) ?? String(decoding: nameData, as: UTF8.self)
        return ArchiveRecord(name: name, flags: flags, uncompressedSize: expanded,
                             externalAttributes: externalAttributes)
    }

    /// The uncompressed size from the ZIP64 extended information field, which
    /// always stores it first when present.
    private static func zip64UncompressedSize(_ extra: Data) throws -> UInt64 {
        var cursor = Cursor(extra)
        while cursor.remaining >= 4 {
            let identifier = try cursor.uint16()
            let size = Int(try cursor.uint16())
            guard identifier == 0x0001 else {
                try cursor.skip(size)
                continue
            }
            guard size >= 8 else { throw ResignError("IPA 的 ZIP64 欄位不完整。") }
            return try cursor.uint64()
        }
        throw ResignError("IPA 的 ZIP64 欄位不完整。")
    }

    /// Returns the entry count and the byte offset where the central directory starts.
    private static func locateCentralDirectory(_ data: Data) throws -> (entries: UInt64, offset: UInt64) {
        guard let end = lastIndex(of: endOfCentralDirectory, in: data) else {
            throw ResignError("無法解開 IPA：不是有效的 ZIP 封存。")
        }
        var cursor = Cursor(data, offset: end + 10)
        let entries16 = try cursor.uint16()
        try cursor.skip(4)                               // central directory size
        let offset32 = try cursor.uint32()
        guard entries16 == .max || offset32 == .max else {
            return (UInt64(entries16), UInt64(offset32))
        }
        // ZIP64: the real values live in the record the locator points at.
        guard end >= 20 else { throw ResignError("IPA 的 ZIP64 目錄不完整。") }
        var locator = Cursor(data, offset: end - 20)
        guard try locator.uint32() == zip64Locator else {
            throw ResignError("IPA 的 ZIP64 目錄不完整。")
        }
        try locator.skip(4)                              // disk holding the record
        let recordOffset = try locator.uint64()
        var record = Cursor(data, offset: Int(recordOffset))
        guard try record.uint32() == zip64EndOfCentralDirectory else {
            throw ResignError("IPA 的 ZIP64 目錄不完整。")
        }
        try record.skip(8 + 2 + 2 + 4 + 4 + 8)           // size, versions, disks, entriesOnDisk
        let entries = try record.uint64()
        try record.skip(8)                               // central directory size
        return (entries, try record.uint64())
    }

    private static func lastIndex(of signature: UInt32, in data: Data) -> Int? {
        // The record is at most 22 bytes plus a 65535-byte comment.
        let window = min(data.count, 22 + 0xFFFF)
        guard window >= 4 else { return nil }
        let expected = withUnsafeBytes(of: signature.littleEndian) { Data($0) }
        var index = data.count - window
        var found: Int?
        while index <= data.count - 4 {
            if data[data.startIndex + index ..< data.startIndex + index + 4] == expected {
                found = index
            }
            index += 1
        }
        return found
    }

    // MARK: - Policy

    private static func validate(_ records: [ArchiveRecord]) throws {
        let expanded = records.reduce(UInt64(0)) { $0 &+ $1.uncompressedSize }
        guard records.count <= maximumEntries, expanded <= maximumExpandedBytes else {
            throw ResignError("IPA 解壓縮後超過 8 GB 或檔案數過多。")
        }
        var seen = Set<String>()
        for record in records {
            let name = record.name
            let components = name.split(separator: "/", omittingEmptySubsequences: true)
            guard !name.isEmpty, !name.hasPrefix("/"), !components.contains(".."),
                  !components.isEmpty, !name.contains("\\"), !name.contains("\0") else {
                throw ResignError("IPA 包含不安全的檔案路徑。")
            }
            let key = components.joined(separator: "/").folding(options: .caseInsensitive, locale: nil)
            guard seen.insert(key).inserted else {
                throw ResignError("IPA 包含重複或大小寫衝突的路徑。")
            }
            let format = record.posixMode & S_IFMT
            guard format == 0 || format == S_IFREG || format == S_IFDIR else {
                throw ResignError("目前不支援包含符號連結或特殊檔案的 IPA。")
            }
            guard !record.isEncrypted else {
                throw ResignError("IPA 是加密 ZIP，請提供未加密的 IPA 封裝。")
            }
        }
    }
}

// MARK: - Little-endian reader

/// Reads little-endian fields, refusing to run past the end of the buffer.
private struct Cursor {
    private let data: Data
    private(set) var offset: Int

    init(_ data: Data, offset: Int = 0) {
        self.data = data
        self.offset = offset
    }

    var remaining: Int { max(0, data.count - offset) }

    mutating func skip(_ count: Int) throws {
        _ = try bytes(count)
    }

    mutating func bytes(_ count: Int) throws -> Data {
        guard count >= 0, offset >= 0, offset <= data.count - count else {
            throw ResignError("IPA 的目錄結構損壞。")
        }
        defer { offset += count }
        let start = data.startIndex + offset
        return data[start ..< start + count]
    }

    mutating func uint16() throws -> UInt16 { try integer(2) }
    mutating func uint32() throws -> UInt32 { try integer(4) }
    mutating func uint64() throws -> UInt64 { try integer(8) }

    private mutating func integer<T: FixedWidthInteger & UnsignedInteger>(_ count: Int) throws -> T {
        let raw = try bytes(count)
        var value: T = 0
        for (index, byte) in raw.enumerated() {
            value |= T(byte) << (8 * index)
        }
        return value
    }
}
