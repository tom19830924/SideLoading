import Foundation

/// Reads Mach-O load commands without executing the file.
public enum MachO {
    private static let fatMagics: Set<UInt32> = [0xCAFE_BABE, 0xCAFE_BABF, 0xBEBA_FECA, 0xBFBA_FECA]
    private static let encryptionInfo: UInt32 = 0x21
    private static let encryptionInfo64: UInt32 = 0x2C

    /// Whether any architecture in the file carries a non-zero `cryptid`.
    ///
    /// An App Store download is encrypted and cannot be re-signed, so this is
    /// checked before any work begins.
    public static func isEncrypted(_ url: URL) throws -> Bool {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else {
            throw ResignError("IPA 的執行檔格式不完整。")
        }
        let size = data.count
        var slices: [(offset: Int, length: Int)] = [(0, size)]
        let magic: UInt32 = try read(data, at: 0, bigEndian: false)
        if fatMagics.contains(magic) {
            // The magic was read little-endian, so the file's first byte is the low one.
            let bigEndian = magic & 0xFF == 0xCA
            let is64 = magic == 0xCAFE_BABF || magic == 0xBFBA_FECA
            let count: UInt32 = try read(data, at: 4, bigEndian: bigEndian)
            guard (1...32).contains(count) else {
                throw ResignError("IPA 的 Mach-O 架構數無效。")
            }
            slices = try (0..<Int(count)).map { index in
                let entry = 8 + index * (is64 ? 32 : 20)
                let offset: Int
                let length: Int
                if is64 {
                    offset = Int(try read(data, at: entry + 8, bigEndian: bigEndian) as UInt64)
                    length = Int(try read(data, at: entry + 16, bigEndian: bigEndian) as UInt64)
                } else {
                    offset = Int(try read(data, at: entry + 8, bigEndian: bigEndian) as UInt32)
                    length = Int(try read(data, at: entry + 12, bigEndian: bigEndian) as UInt32)
                }
                guard offset >= 0, length >= 0, offset + length <= size else {
                    throw ResignError("IPA 的 Mach-O 架構範圍無效。")
                }
                return (offset, length)
            }
        }
        var encrypted = false
        for slice in slices {
            encrypted = try scan(data, slice: slice) || encrypted
        }
        return encrypted
    }

    private static func scan(_ data: Data, slice: (offset: Int, length: Int)) throws -> Bool {
        let header: UInt32 = try read(data, at: slice.offset, bigEndian: false)
        let bigEndian: Bool
        let headerSize: Int
        switch header {
        case 0xFEED_FACF: (bigEndian, headerSize) = (false, 32)
        case 0xFEED_FACE: (bigEndian, headerSize) = (false, 28)
        case 0xCFFA_EDFE: (bigEndian, headerSize) = (true, 32)
        case 0xCEFA_EDFE: (bigEndian, headerSize) = (true, 28)
        default:
            throw ResignError("IPA 的主程式不是有效的 Mach-O 執行檔。")
        }
        let count: UInt32 = try read(data, at: slice.offset + 16, bigEndian: bigEndian)
        let commandSize: UInt32 = try read(data, at: slice.offset + 20, bigEndian: bigEndian)
        guard count <= 65536, headerSize + Int(commandSize) <= slice.length else {
            throw ResignError("IPA 的 Mach-O 指令表無效。")
        }
        var cursor = slice.offset + headerSize
        let end = cursor + Int(commandSize)
        var encrypted = false
        for _ in 0..<count {
            guard cursor + 8 <= end else {
                throw ResignError("IPA 的 Mach-O 指令不完整。")
            }
            let command: UInt32 = try read(data, at: cursor, bigEndian: bigEndian)
            let length: UInt32 = try read(data, at: cursor + 4, bigEndian: bigEndian)
            guard length >= 8, cursor + Int(length) <= end else {
                throw ResignError("IPA 的 Mach-O 指令長度無效。")
            }
            if command == encryptionInfo || command == encryptionInfo64 {
                guard length >= 20 else {
                    throw ResignError("IPA 的加密資訊不完整。")
                }
                let identifier: UInt32 = try read(data, at: cursor + 16, bigEndian: bigEndian)
                encrypted = encrypted || identifier != 0
            }
            cursor += Int(length)
        }
        return encrypted
    }

    private static func read<T: FixedWidthInteger & UnsignedInteger>(
        _ data: Data, at offset: Int, bigEndian: Bool
    ) throws -> T {
        let width = MemoryLayout<T>.size
        guard offset >= 0, offset <= data.count - width else {
            throw ResignError("IPA 的執行檔格式不完整。")
        }
        var value: T = 0
        let start = data.startIndex + offset
        for index in 0..<width {
            value |= T(data[start + index]) << (8 * index)
        }
        return bigEndian ? value.byteSwapped : value
    }
}
