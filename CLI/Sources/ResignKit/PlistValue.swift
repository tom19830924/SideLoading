import Foundation

/// A property-list value with its type preserved.
///
/// Entitlement comparisons depend on the exact type: a boolean `true` must not
/// satisfy a grant of the integer `1`. Carrying plist values as `Any` loses that
/// distinction, because both arrive as `NSNumber`.
public indirect enum PlistValue: Sendable, Equatable {
    case string(String)
    case boolean(Bool)
    case integer(Int)
    case real(Double)
    case data(Data)
    case date(Date)
    case array([PlistValue])
    case dictionary([String: PlistValue])

    public init?(plist: Any) {
        switch plist {
        case let value as String:
            self = .string(value)
        case let value as Data:
            self = .data(value)
        case let value as Date:
            self = .date(value)
        case let value as [Any]:
            self = .array(value.compactMap(PlistValue.init(plist:)))
        case let value as [String: Any]:
            self = .dictionary(value.compactMapValues(PlistValue.init(plist:)))
        case let value as NSNumber:
            if CFGetTypeID(value) == CFBooleanGetTypeID() {
                self = .boolean(value.boolValue)
            } else if CFNumberIsFloatType(value) {
                self = .real(value.doubleValue)
            } else {
                self = .integer(value.intValue)
            }
        default:
            return nil
        }
    }

    public var plist: Any {
        switch self {
        case .string(let value): value
        case .boolean(let value): value as NSNumber
        case .integer(let value): value as NSNumber
        case .real(let value): value as NSNumber
        case .data(let value): value
        case .date(let value): value
        case .array(let values): values.map(\.plist)
        case .dictionary(let values): values.mapValues(\.plist)
        }
    }

    // MARK: - Convenience

    public var string: String? {
        if case .string(let value) = self { value } else { nil }
    }

    public var array: [PlistValue]? {
        if case .array(let values) = self { values } else { nil }
    }

    public var dictionary: [String: PlistValue]? {
        if case .dictionary(let values) = self { values } else { nil }
    }

    /// The contained strings, or nil when any element is not a string.
    public var strings: [String]? {
        guard case .array(let values) = self else { return nil }
        let strings = values.compactMap(\.string)
        return strings.count == values.count ? strings : nil
    }

    /// Whether the value counts as present, matching how a plist truth test reads.
    public var isTruthy: Bool {
        switch self {
        case .boolean(let value): value
        case .integer(let value): value != 0
        case .real(let value): value != 0
        case .string(let value): !value.isEmpty
        case .data(let value): !value.isEmpty
        case .array(let values): !values.isEmpty
        case .dictionary(let values): !values.isEmpty
        case .date: true
        }
    }

    // MARK: - Serialization

    public static func dictionary(fromPlistData data: Data) throws -> [String: PlistValue] {
        guard let raw = try? PropertyListSerialization.propertyList(from: data, format: nil),
              let values = raw as? [String: Any],
              let value = PlistValue(plist: values), let dictionary = value.dictionary else {
            throw ResignError("屬性清單的格式無效。")
        }
        return dictionary
    }

    public static func data(from values: [String: PlistValue]) throws -> Data {
        do {
            return try PropertyListSerialization.data(fromPropertyList: values.mapValues(\.plist),
                                                      format: .xml, options: 0)
        } catch {
            throw ResignError("無法產生屬性清單。")
        }
    }
}

public extension [String: PlistValue] {
    /// Reads a property list from `url`.
    static func read(contentsOf url: URL) throws -> Self {
        guard let data = try? Data(contentsOf: url) else {
            throw ResignError("無法讀取 \(url.lastPathComponent)。")
        }
        return try PlistValue.dictionary(fromPlistData: data)
    }

    /// Writes the receiver to `url` as a property list.
    func write(to url: URL) throws {
        let data = try PlistValue.data(from: self)
        do {
            try data.write(to: url)
        } catch {
            throw ResignError("無法寫入 \(url.lastPathComponent)。")
        }
    }
}
