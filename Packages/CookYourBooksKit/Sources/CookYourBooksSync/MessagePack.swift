import Foundation

/// Zero-dependency, spec-compliant MessagePack value + encoder/decoder.
/// Used to decode columnar MessagePack payloads from `supabase/functions/library-snapshot`.
public enum MessagePackValue: Sendable {
    case null
    case bool(Bool)
    case int(Int64)
    case uint(UInt64)
    case double(Double)
    case string(String)
    case binary(Data)
    case array([MessagePackValue])
    case map([String: MessagePackValue])

    public var stringValue: String? {
        if case .string(let s) = self { return s }
        return nil
    }

    public var intValue: Int? {
        switch self {
        case .int(let i): Int(i)
        case .uint(let u): Int(exactly: u)
        case .double(let d) where d.rounded() == d: Int(d)
        default: nil
        }
    }

    public var int64Value: Int64? {
        switch self {
        case .int(let i): i
        case .uint(let u): Int64(exactly: u)
        case .double(let d) where d.rounded() == d: Int64(d)
        default: nil
        }
    }

    public var doubleValue: Double? {
        switch self {
        case .double(let d): d
        case .int(let i): Double(i)
        case .uint(let u): Double(u)
        default: nil
        }
    }

    public var boolValue: Bool? {
        switch self {
        case .bool(let b): b
        case .int(let i): i != 0
        case .uint(let u): u != 0
        default: nil
        }
    }

    public var arrayValue: [MessagePackValue]? {
        if case .array(let a) = self { return a }
        return nil
    }

    public var mapValue: [String: MessagePackValue]? {
        if case .map(let m) = self { return m }
        return nil
    }

    public func toJSONObject() -> Any {
        switch self {
        case .null: return NSNull()
        case .bool(let b): return b
        case .int(let i): return i
        case .uint(let u): return u
        case .double(let d): return d
        case .string(let s): return s
        case .binary(let d): return d.base64EncodedString()
        case .array(let a): return a.map { $0.toJSONObject() }
        case .map(let m): return m.mapValues { $0.toJSONObject() }
        }
    }

    public func toJSONString() -> String? {
        switch self {
        case .null: return nil
        case .string(let s): return s
        case .array, .map:
            let obj = toJSONObject()
            guard JSONSerialization.isValidJSONObject(obj),
                  let data = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]),
                  let str = String(data: data, encoding: .utf8)
            else { return nil }
            return str
        default:
            return nil
        }
    }
}

extension MessagePackValue: Equatable {
    public static func == (lhs: MessagePackValue, rhs: MessagePackValue) -> Bool {
        switch (lhs, rhs) {
        case (.null, .null): return true
        case (.bool(let a), .bool(let b)): return a == b
        case (.int(let a), .int(let b)): return a == b
        case (.uint(let a), .uint(let b)): return a == b
        case (.int(let a), .uint(let b)): return a >= 0 && UInt64(a) == b
        case (.uint(let a), .int(let b)): return b >= 0 && a == UInt64(b)
        case (.double(let a), .double(let b)): return a == b
        case (.string(let a), .string(let b)): return a == b
        case (.binary(let a), .binary(let b)): return a == b
        case (.array(let a), .array(let b)): return a == b
        case (.map(let a), .map(let b)): return a == b
        default: return false
        }
    }
}

public enum MessagePackError: Error, Sendable, Equatable {
    case unexpectedEOF
    case invalidTypeByte(UInt8)
    case invalidUTF8
    case nonStringMapKey
}

public enum MessagePackCodec {
    // MARK: - Decode

    public static func decode(_ data: Data) throws -> MessagePackValue {
        var offset = 0
        return try data.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            return try decodeValue(bytes: bytes, offset: &offset)
        }
    }

    private static func decodeValue(bytes: UnsafeBufferPointer<UInt8>, offset: inout Int) throws -> MessagePackValue {
        guard offset < bytes.count else { throw MessagePackError.unexpectedEOF }
        let tag = bytes[offset]
        offset += 1

        // Positive fixint (0x00 - 0x7f)
        if tag <= 0x7f { return .uint(UInt64(tag)) }
        // Fixmap (0x80 - 0x8f)
        if tag >= 0x80 && tag <= 0x8f { return try decodeMap(count: Int(tag & 0x0f), bytes: bytes, offset: &offset) }
        // Fixarray (0x90 - 0x9f)
        if tag >= 0x90 && tag <= 0x9f { return try decodeArray(count: Int(tag & 0x0f), bytes: bytes, offset: &offset) }
        // Fixstr (0xa0 - 0xbf)
        if tag >= 0xa0 && tag <= 0xbf { return try decodeString(length: Int(tag & 0x1f), bytes: bytes, offset: &offset) }
        // Negative fixint (0xe0 - 0xff)
        if tag >= 0xe0 { return .int(Int64(Int8(bitPattern: tag))) }

        switch tag {
        case 0xc0: return .null
        case 0xc2: return .bool(false)
        case 0xc3: return .bool(true)
        case 0xc4: return try decodeBinary(length: Int(try readUInt8(bytes, &offset)), bytes: bytes, offset: &offset)
        case 0xc5: return try decodeBinary(length: Int(try readUInt16(bytes, &offset)), bytes: bytes, offset: &offset)
        case 0xc6: return try decodeBinary(length: Int(try readUInt32(bytes, &offset)), bytes: bytes, offset: &offset)
        case 0xca:
            let bits = try readUInt32(bytes, &offset)
            return .double(Double(Float(bitPattern: bits)))
        case 0xcb:
            let bits = try readUInt64(bytes, &offset)
            return .double(Double(bitPattern: bits))
        case 0xcc: return .uint(UInt64(try readUInt8(bytes, &offset)))
        case 0xcd: return .uint(UInt64(try readUInt16(bytes, &offset)))
        case 0xce: return .uint(UInt64(try readUInt32(bytes, &offset)))
        case 0xcf: return .uint(try readUInt64(bytes, &offset))
        case 0xd0: return .int(Int64(Int8(bitPattern: try readUInt8(bytes, &offset))))
        case 0xd1: return .int(Int64(Int16(bitPattern: try readUInt16(bytes, &offset))))
        case 0xd2: return .int(Int64(Int32(bitPattern: try readUInt32(bytes, &offset))))
        case 0xd3: return .int(Int64(bitPattern: try readUInt64(bytes, &offset)))
        case 0xd9: return try decodeString(length: Int(try readUInt8(bytes, &offset)), bytes: bytes, offset: &offset)
        case 0xda: return try decodeString(length: Int(try readUInt16(bytes, &offset)), bytes: bytes, offset: &offset)
        case 0xdb: return try decodeString(length: Int(try readUInt32(bytes, &offset)), bytes: bytes, offset: &offset)
        case 0xdc: return try decodeArray(count: Int(try readUInt16(bytes, &offset)), bytes: bytes, offset: &offset)
        case 0xdd: return try decodeArray(count: Int(try readUInt32(bytes, &offset)), bytes: bytes, offset: &offset)
        case 0xde: return try decodeMap(count: Int(try readUInt16(bytes, &offset)), bytes: bytes, offset: &offset)
        case 0xdf: return try decodeMap(count: Int(try readUInt32(bytes, &offset)), bytes: bytes, offset: &offset)
        // Ext types (skip gracefully -> binary)
        case 0xd4: _ = try readUInt8(bytes, &offset); return try decodeBinary(length: 1, bytes: bytes, offset: &offset)
        case 0xd5: _ = try readUInt8(bytes, &offset); return try decodeBinary(length: 2, bytes: bytes, offset: &offset)
        case 0xd6: _ = try readUInt8(bytes, &offset); return try decodeBinary(length: 4, bytes: bytes, offset: &offset)
        case 0xd7: _ = try readUInt8(bytes, &offset); return try decodeBinary(length: 8, bytes: bytes, offset: &offset)
        case 0xd8: _ = try readUInt8(bytes, &offset); return try decodeBinary(length: 16, bytes: bytes, offset: &offset)
        case 0xc7:
            let len = Int(try readUInt8(bytes, &offset))
            _ = try readUInt8(bytes, &offset)
            return try decodeBinary(length: len, bytes: bytes, offset: &offset)
        case 0xc8:
            let len = Int(try readUInt16(bytes, &offset))
            _ = try readUInt8(bytes, &offset)
            return try decodeBinary(length: len, bytes: bytes, offset: &offset)
        case 0xc9:
            let len = Int(try readUInt32(bytes, &offset))
            _ = try readUInt8(bytes, &offset)
            return try decodeBinary(length: len, bytes: bytes, offset: &offset)
        default:
            throw MessagePackError.invalidTypeByte(tag)
        }
    }

    private static func readUInt8(_ b: UnsafeBufferPointer<UInt8>, _ o: inout Int) throws -> UInt8 {
        guard o < b.count else { throw MessagePackError.unexpectedEOF }
        defer { o += 1 }
        return b[o]
    }

    private static func readUInt16(_ b: UnsafeBufferPointer<UInt8>, _ o: inout Int) throws -> UInt16 {
        guard o + 2 <= b.count else { throw MessagePackError.unexpectedEOF }
        defer { o += 2 }
        return (UInt16(b[o]) << 8) | UInt16(b[o + 1])
    }

    private static func readUInt32(_ b: UnsafeBufferPointer<UInt8>, _ o: inout Int) throws -> UInt32 {
        guard o + 4 <= b.count else { throw MessagePackError.unexpectedEOF }
        defer { o += 4 }
        return (UInt32(b[o]) << 24) | (UInt32(b[o + 1]) << 16) | (UInt32(b[o + 2]) << 8) | UInt32(b[o + 3])
    }

    private static func readUInt64(_ b: UnsafeBufferPointer<UInt8>, _ o: inout Int) throws -> UInt64 {
        guard o + 8 <= b.count else { throw MessagePackError.unexpectedEOF }
        defer { o += 8 }
        var v: UInt64 = 0
        for i in 0..<8 { v = (v << 8) | UInt64(b[o + i]) }
        return v
    }

    private static func decodeString(length: Int, bytes: UnsafeBufferPointer<UInt8>, offset: inout Int) throws -> MessagePackValue {
        guard offset + length <= bytes.count else { throw MessagePackError.unexpectedEOF }
        let slice = UnsafeBufferPointer(rebasing: bytes[offset..<(offset + length)])
        offset += length
        guard let str = String(bytes: slice, encoding: .utf8) else { throw MessagePackError.invalidUTF8 }
        return .string(str)
    }

    private static func decodeBinary(length: Int, bytes: UnsafeBufferPointer<UInt8>, offset: inout Int) throws -> MessagePackValue {
        guard offset + length <= bytes.count else { throw MessagePackError.unexpectedEOF }
        let data = Data(bytes[offset..<(offset + length)])
        offset += length
        return .binary(data)
    }

    private static func decodeArray(count: Int, bytes: UnsafeBufferPointer<UInt8>, offset: inout Int) throws -> MessagePackValue {
        var out: [MessagePackValue] = []
        out.reserveCapacity(count)
        for _ in 0..<count {
            out.append(try decodeValue(bytes: bytes, offset: &offset))
        }
        return .array(out)
    }

    private static func decodeMap(count: Int, bytes: UnsafeBufferPointer<UInt8>, offset: inout Int) throws -> MessagePackValue {
        var out: [String: MessagePackValue] = [:]
        out.reserveCapacity(count)
        for _ in 0..<count {
            let keyVal = try decodeValue(bytes: bytes, offset: &offset)
            guard case .string(let key) = keyVal else { throw MessagePackError.nonStringMapKey }
            let val = try decodeValue(bytes: bytes, offset: &offset)
            out[key] = val
        }
        return .map(out)
    }

    // MARK: - Encode (used in tests and snapshot fixture builders)

    public static func encode(_ value: MessagePackValue) -> Data {
        var out = Data()
        encodeValue(value, into: &out)
        return out
    }

    private static func encodeValue(_ value: MessagePackValue, into out: inout Data) {
        switch value {
        case .null:
            out.append(0xc0)
        case .bool(let b):
            out.append(b ? 0xc3 : 0xc2)
        case .uint(let u):
            if u <= 0x7f {
                out.append(UInt8(u))
            } else if u <= UInt64(UInt8.max) {
                out.append(0xcc); out.append(UInt8(u))
            } else if u <= UInt64(UInt16.max) {
                out.append(0xcd); appendBigEndian(UInt16(u), into: &out)
            } else if u <= UInt64(UInt32.max) {
                out.append(0xce); appendBigEndian(UInt32(u), into: &out)
            } else {
                out.append(0xcf); appendBigEndian(u, into: &out)
            }
        case .int(let i):
            if i >= 0 {
                encodeValue(.uint(UInt64(i)), into: &out)
            } else if i >= -32 {
                out.append(UInt8(bitPattern: Int8(i)))
            } else if i >= Int64(Int8.min) {
                out.append(0xd0); out.append(UInt8(bitPattern: Int8(i)))
            } else if i >= Int64(Int16.min) {
                out.append(0xd1); appendBigEndian(UInt16(bitPattern: Int16(i)), into: &out)
            } else if i >= Int64(Int32.min) {
                out.append(0xd2); appendBigEndian(UInt32(bitPattern: Int32(i)), into: &out)
            } else {
                out.append(0xd3); appendBigEndian(UInt64(bitPattern: i), into: &out)
            }
        case .double(let d):
            out.append(0xcb)
            appendBigEndian(d.bitPattern, into: &out)
        case .string(let s):
            let utf8 = Data(s.utf8)
            if utf8.count <= 31 {
                out.append(0xa0 | UInt8(utf8.count))
            } else if utf8.count <= Int(UInt8.max) {
                out.append(0xd9); out.append(UInt8(utf8.count))
            } else if utf8.count <= Int(UInt16.max) {
                out.append(0xda); appendBigEndian(UInt16(utf8.count), into: &out)
            } else {
                out.append(0xdb); appendBigEndian(UInt32(utf8.count), into: &out)
            }
            out.append(utf8)
        case .binary(let data):
            if data.count <= Int(UInt8.max) {
                out.append(0xc4); out.append(UInt8(data.count))
            } else if data.count <= Int(UInt16.max) {
                out.append(0xc5); appendBigEndian(UInt16(data.count), into: &out)
            } else {
                out.append(0xc6); appendBigEndian(UInt32(data.count), into: &out)
            }
            out.append(data)
        case .array(let arr):
            if arr.count <= 15 {
                out.append(0x90 | UInt8(arr.count))
            } else if arr.count <= Int(UInt16.max) {
                out.append(0xdc); appendBigEndian(UInt16(arr.count), into: &out)
            } else {
                out.append(0xdd); appendBigEndian(UInt32(arr.count), into: &out)
            }
            for elem in arr { encodeValue(elem, into: &out) }
        case .map(let map):
            if map.count <= 15 {
                out.append(0x80 | UInt8(map.count))
            } else if map.count <= Int(UInt16.max) {
                out.append(0xde); appendBigEndian(UInt16(map.count), into: &out)
            } else {
                out.append(0xdf); appendBigEndian(UInt32(map.count), into: &out)
            }
            for (k, v) in map {
                encodeValue(.string(k), into: &out)
                encodeValue(v, into: &out)
            }
        }
    }

    private static func appendBigEndian<T: FixedWidthInteger>(_ val: T, into out: inout Data) {
        var be = val.bigEndian
        withUnsafeBytes(of: &be) { out.append(contentsOf: $0) }
    }
}

// MARK: - Columnar Table Decoder (matches supabase/functions/library-snapshot)

public struct ColumnarTable: Sendable {
    public let cols: [String]
    public let rows: [[MessagePackValue]]

    public init(cols: [String], rows: [[MessagePackValue]]) {
        self.cols = cols
        self.rows = rows
    }

    public init?(from value: MessagePackValue?) {
        guard let map = value?.mapValue,
              let colsArr = map["cols"]?.arrayValue,
              let rowsArr = map["rows"]?.arrayValue
        else { return nil }
        self.cols = colsArr.compactMap(\.stringValue)
        self.rows = rowsArr.compactMap(\.arrayValue)
    }

    /// Reconstruct row dictionaries lazily / compactly.
    public func decodedRows() -> [[String: MessagePackValue]] {
        var out: [[String: MessagePackValue]] = []
        out.reserveCapacity(rows.count)
        for row in rows {
            var dict: [String: MessagePackValue] = [:]
            dict.reserveCapacity(cols.count)
            for (idx, col) in cols.enumerated() where idx < row.count {
                dict[col] = row[idx]
            }
            out.append(dict)
        }
        return out
    }
}
