import Foundation

/// Builds stored-method ZIP archives byte by byte, including ones a normal writer
/// refuses to produce. The security checks need archives that are deliberately wrong.
struct RawZipBuilder {
    struct Item {
        var name: String
        var contents: Data
        var flags: UInt16
        var externalAttributes: UInt32
        var declaredSize: UInt32?

        init(name: String, contents: Data = Data(), flags: UInt16 = 0,
             mode: mode_t = S_IFREG | 0o644, declaredSize: UInt32? = nil) {
            self.name = name
            self.contents = contents
            self.flags = flags
            self.externalAttributes = UInt32(mode) << 16
            self.declaredSize = declaredSize
        }
    }

    var items: [Item] = []

    func write(to url: URL) throws {
        var payload = Data()
        var directory = Data()
        for item in items {
            let name = Data(item.name.utf8)
            let size = item.declaredSize ?? UInt32(item.contents.count)
            let checksum = RawZipBuilder.crc32(item.contents)
            let offset = UInt32(payload.count)

            payload += number(UInt32(0x0403_4b50)) + number(UInt16(20)) + number(item.flags)
            payload += number(UInt16(0)) + number(UInt16(0)) + number(UInt16(0x21))
            payload += number(checksum) + number(size) + number(size)
            payload += number(UInt16(name.count)) + number(UInt16(0))
            payload += name + item.contents

            directory += number(UInt32(0x0201_4b50)) + number(UInt16(0x031E)) + number(UInt16(20))
            directory += number(item.flags) + number(UInt16(0)) + number(UInt16(0)) + number(UInt16(0x21))
            directory += number(checksum) + number(size) + number(size)
            directory += number(UInt16(name.count)) + number(UInt16(0)) + number(UInt16(0))
            directory += number(UInt16(0)) + number(UInt16(0))
            directory += number(item.externalAttributes) + number(offset)
            directory += name
        }
        let directoryOffset = UInt32(payload.count)
        payload += directory
        payload += number(UInt32(0x0605_4b50)) + number(UInt16(0)) + number(UInt16(0))
        payload += number(UInt16(items.count)) + number(UInt16(items.count))
        payload += number(UInt32(directory.count)) + number(directoryOffset) + number(UInt16(0))
        try payload.write(to: url)
    }

    private func number<T: FixedWidthInteger>(_ value: T) -> Data {
        withUnsafeBytes(of: value.littleEndian) { Data($0) }
    }

    static func crc32(_ data: Data) -> UInt32 {
        var table = [UInt32](repeating: 0, count: 256)
        for index in 0..<256 {
            var value = UInt32(index)
            for _ in 0..<8 {
                value = value & 1 == 1 ? 0xEDB8_8320 ^ (value >> 1) : value >> 1
            }
            table[index] = value
        }
        var checksum: UInt32 = 0xFFFF_FFFF
        for byte in data {
            checksum = table[Int((checksum ^ UInt32(byte)) & 0xFF)] ^ (checksum >> 8)
        }
        return checksum ^ 0xFFFF_FFFF
    }
}
