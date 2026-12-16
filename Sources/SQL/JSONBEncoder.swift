public import Foundation

/// Encodes `Encodable` values as SQLite JSONB: the binary JSON format SQLite stores and reads natively
/// (SQLite 3.45+). Bind the result as a BLOB; SQLite's `json_*` functions read it without parsing text.
///
///     let blob: Data = try JSONBEncoder().encode(user)
///     // INSERT INTO User (profile) VALUES (?)   -- bound as a BLOB, no jsonb(?) conversion needed
///
/// Values are written the way `JSONEncoder` writes them by default, so `json(blob)` reads back as the JSON
/// `JSONEncoder` would produce and `JSONDecoder` decodes it to the same value:
/// - `Date` as its `timeIntervalSinceReferenceDate` (`JSONEncoder.DateEncodingStrategy.deferredToDate`).
/// - `Data` as a base64 string; `URL` as its `absoluteString`; `Decimal` as a number with every digit.
/// - NaN and infinity throw, as JSON has no representation for them.
/// - Object keys keep the order they were encoded in.
///
/// Format (https://sqlite.org/jsonb.html): each element is a header, whose first byte holds the element type in
/// its low four bits and the payload size in its high four bits (0–11 directly; 12, 13, 14 or 15 mean the size
/// follows in 1, 2, 4 or 8 big-endian bytes), then the payload. Numbers are stored as their JSON text. Arrays
/// and objects hold their elements back to back; an object alternates key and value.
///
/// Arrays and objects are written in a single pass with a 5-byte header (4-byte size), filled in when the
/// container is complete. SQLite permits headers larger than necessary, and does the same itself, so nothing
/// is ever moved; the cost is up to 4 extra bytes per array or object.
public struct JSONBEncoder {
    public init() {}

    public func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoding: JSONBEncoding = JSONBEncoding()
        // Closes every container the value opened; a value that writes nothing becomes an empty object.
        try encoding.write(value, at: [])
        return Data(encoding.bytes)
    }
}

/// The JSONB element types this encoder writes (the low four bits of a header).
private enum ElementType {
    static let null: UInt8 = 0
    static let `true`: UInt8 = 1
    static let `false`: UInt8 = 2
    /// An integer in canonical JSON form, as ASCII text.
    static let int: UInt8 = 3
    /// A floating-point number in canonical JSON form, as ASCII text.
    static let float: UInt8 = 5
    /// UTF-8 text that needs no escaping in JSON.
    static let text: UInt8 = 7
    /// UTF-8 text with characters (`"`, `\`, control characters) that SQLite escapes when rendering JSON.
    static let textRaw: UInt8 = 10
    static let array: UInt8 = 11
    static let object: UInt8 = 12
}

/// The encoder's whole state: one growing byte buffer, and the arrays and objects still open in it.
///
/// It is also the single-value container: a value's `encode(to:)` that asks for one writes straight into the
/// buffer. Arrays and objects are written in order, so a container can only be written while it is the innermost
/// one still open; writing to a container after a sibling or its parent has moved on throws (`JSONEncoder` builds
/// a tree and allows it, at the cost of an allocation per value).
private final class JSONBEncoding: Encoder, SingleValueEncodingContainer {
    var bytes: [UInt8] = []
    /// The header offsets of the arrays and objects still open, innermost last.
    var open: [Int] = []
    /// The container opened by the value being encoded, so asking for it again (as superclass encoding does)
    /// continues it rather than starting another.
    var levelContainer: (depth: Int, start: Int)? = nil

    var codingPath: [any CodingKey] = []
    let userInfo: [CodingUserInfoKey: Any] = [:]

    init() {
        bytes.reserveCapacity(256)
    }

    // MARK: Headers and containers

    /// Writes the smallest header for a payload of `size` bytes.
    func writeHeader(_ type: UInt8, size: Int) {
        switch size {
        case ..<12:
            bytes.append(UInt8(truncatingIfNeeded: size) << 4 | type)
        case ..<0x100:
            bytes.append(0xC0 | type)
            bytes.append(UInt8(truncatingIfNeeded: size))
        case ..<0x10000:
            bytes.append(0xD0 | type)
            bytes.append(UInt8(truncatingIfNeeded: size >> 8))
            bytes.append(UInt8(truncatingIfNeeded: size))
        default:
            bytes.append(0xE0 | type)
            for shift: Int in [24, 16, 8, 0] { bytes.append(UInt8(truncatingIfNeeded: size >> shift)) }
        }
    }

    /// Starts an array or object with a 5-byte header whose size ``close(downTo:)`` fills in.
    /// - Returns: Its position in `open` and its header offset, which together identify it while it is open.
    func openContainer(_ type: UInt8) -> (depth: Int, start: Int) {
        let start: Int = bytes.count
        bytes.append(contentsOf: [0xE0 | type, 0, 0, 0, 0])
        open.append(start)
        return (open.count - 1, start)
    }

    /// Completes every open container above `depth`, writing each one's payload size into its header.
    func close(downTo depth: Int) {
        while open.count > depth {
            let start: Int = open.removeLast()
            let size: Int = bytes.count - start - 5
            precondition(size <= Int(UInt32.max), "A JSONB container cannot exceed 4 GiB.")
            bytes[start + 1] = UInt8(truncatingIfNeeded: size >> 24)
            bytes[start + 2] = UInt8(truncatingIfNeeded: size >> 16)
            bytes[start + 3] = UInt8(truncatingIfNeeded: size >> 8)
            bytes[start + 4] = UInt8(truncatingIfNeeded: size)
        }
    }

    /// Makes the container at `depth` (with header at `start`) the innermost again, closing any nested container
    /// written before it, or throws if it was already closed.
    func prepare(depth: Int, start: Int, codingPath: [any CodingKey]) throws {
        guard depth < open.count, open[depth] == start else {
            throw EncodingError.invalidValue((), .init(codingPath: codingPath, debugDescription: "A container was written to after a later sibling or its parent; JSONB is written in order."))
        }
        close(downTo: depth + 1)
    }

    // MARK: Scalars

    func writeNull() {
        bytes.append(ElementType.null)
    }

    func writeBool(_ value: Bool) {
        bytes.append(value ? ElementType.true : ElementType.false)
    }

    /// Writes UTF-8 text as TEXT, or as TEXTRAW when it holds a character JSON must escape.
    func writeText(_ value: String) {
        var value: String = value
        value.withUTF8 { (utf8: UnsafeBufferPointer<UInt8>) -> Void in
            let needsEscaping: Bool = utf8.contains { (byte: UInt8) -> Bool in byte < 0x20 || byte == 0x22 || byte == 0x5C }
            writeHeader(needsEscaping ? ElementType.textRaw : ElementType.text, size: utf8.count)
            bytes.append(contentsOf: utf8)
        }
    }

    /// Writes an integer's decimal digits directly into the buffer, without an intermediate `String`.
    func writeInteger<I: BinaryInteger>(_ value: I) {
        let isNegative: Bool = value < 0
        var magnitude: UInt64 = UInt64(value.magnitude)
        var digits: Int = 1
        var probe: UInt64 = magnitude
        while probe >= 10 {
            probe /= 10
            digits += 1
        }
        let size: Int = digits + (isNegative ? 1 : 0)
        writeHeader(ElementType.int, size: size)
        let end: Int = bytes.count + size
        bytes.append(contentsOf: repeatElement(UInt8(ascii: "-"), count: size))
        bytes.withUnsafeMutableBufferPointer { (buffer: inout UnsafeMutableBufferPointer<UInt8>) -> Void in
            var index: Int = end
            repeat {
                index -= 1
                buffer[index] = UInt8(ascii: "0") + UInt8(truncatingIfNeeded: magnitude % 10)
                magnitude /= 10
            } while magnitude > 0
            // A negative number keeps the "-" already in its first byte.
        }
    }

    /// Writes a finite number's shortest round-tripping text, such as `0.1` or `1e-05`, which is valid JSON.
    func writeFloat<F: BinaryFloatingPoint & LosslessStringConvertible>(_ value: F, at codingPath: @autoclosure () -> [any CodingKey]) throws {
        guard value.isFinite else {
            throw EncodingError.invalidValue(value, .init(codingPath: codingPath(), debugDescription: "\(value) is not representable in JSON."))
        }
        let text: String = value.description
        writeHeader(ElementType.float, size: text.utf8.count)
        bytes.append(contentsOf: text.utf8)
    }

    // MARK: Values

    /// Writes any value. Common types are matched by metatype identity (a pointer comparison, as values often
    /// arrive generically) and written directly; anything else encodes itself through this encoder.
    func write<T: Encodable>(_ value: T, at codingPath: @autoclosure () -> [any CodingKey]) throws {
        switch ObjectIdentifier(T.self) {
        case ObjectIdentifier(String.self): writeText(value as! String)
        case ObjectIdentifier(Bool.self): writeBool(value as! Bool)
        case ObjectIdentifier(Int.self): writeInteger(value as! Int)
        case ObjectIdentifier(Int8.self): writeInteger(value as! Int8)
        case ObjectIdentifier(Int16.self): writeInteger(value as! Int16)
        case ObjectIdentifier(Int32.self): writeInteger(value as! Int32)
        case ObjectIdentifier(Int64.self): writeInteger(value as! Int64)
        case ObjectIdentifier(UInt.self): writeInteger(value as! UInt)
        case ObjectIdentifier(UInt8.self): writeInteger(value as! UInt8)
        case ObjectIdentifier(UInt16.self): writeInteger(value as! UInt16)
        case ObjectIdentifier(UInt32.self): writeInteger(value as! UInt32)
        case ObjectIdentifier(UInt64.self): writeInteger(value as! UInt64)
        case ObjectIdentifier(Double.self): try writeFloat(value as! Double, at: codingPath())
        case ObjectIdentifier(Float.self): try writeFloat(value as! Float, at: codingPath())
        // JSONEncoder's defaults: seconds since 2001, base64, the absolute string.
        case ObjectIdentifier(Date.self): try writeFloat((value as! Date).timeIntervalSinceReferenceDate, at: codingPath())
        case ObjectIdentifier(Data.self): writeText((value as! Data).base64EncodedString())
        case ObjectIdentifier(URL.self): writeText((value as! URL).absoluteString)
        case ObjectIdentifier(Decimal.self):
            let decimal: Decimal = value as! Decimal
            guard !decimal.isNaN else {
                throw EncodingError.invalidValue(decimal, .init(codingPath: codingPath(), debugDescription: "NaN is not representable in JSON."))
            }
            // Every digit, as a JSON number: an integer when it has no fraction.
            let text: String = decimal.description
            writeHeader(text.utf8.contains(UInt8(ascii: ".")) ? ElementType.float : ElementType.int, size: text.utf8.count)
            bytes.append(contentsOf: text.utf8)
        default:
            let depth: Int = open.count
            let mark: Int = bytes.count
            let savedPath: [any CodingKey] = self.codingPath
            let savedLevel: (depth: Int, start: Int)? = levelContainer
            self.codingPath = codingPath()
            levelContainer = nil
            defer {
                self.codingPath = savedPath
                levelContainer = savedLevel
            }
            try value.encode(to: self)
            // The value is complete: close what it opened. A value that wrote nothing is an empty object,
            // as with JSONEncoder.
            close(downTo: depth)
            if bytes.count == mark { bytes.append(ElementType.object) }
        }
    }

    // MARK: Encoder

    func container<Key: CodingKey>(keyedBy type: Key.Type) -> KeyedEncodingContainer<Key> {
        if let level: (depth: Int, start: Int) = levelContainer, level.depth < open.count, open[level.depth] == level.start {
            return KeyedEncodingContainer(JSONBKeyedContainer<Key>(encoding: self, depth: level.depth, start: level.start, codingPath: codingPath))
        }
        let opened: (depth: Int, start: Int) = openContainer(ElementType.object)
        levelContainer = opened
        return KeyedEncodingContainer(JSONBKeyedContainer<Key>(encoding: self, depth: opened.depth, start: opened.start, codingPath: codingPath))
    }

    func unkeyedContainer() -> any UnkeyedEncodingContainer {
        if let level: (depth: Int, start: Int) = levelContainer, level.depth < open.count, open[level.depth] == level.start {
            return JSONBUnkeyedContainer(encoding: self, depth: level.depth, start: level.start, codingPath: codingPath)
        }
        let opened: (depth: Int, start: Int) = openContainer(ElementType.array)
        levelContainer = opened
        return JSONBUnkeyedContainer(encoding: self, depth: opened.depth, start: opened.start, codingPath: codingPath)
    }

    func singleValueContainer() -> any SingleValueEncodingContainer {
        self
    }

    // MARK: SingleValueEncodingContainer

    func encodeNil() throws { writeNull() }
    func encode(_ value: Bool) throws { writeBool(value) }
    func encode(_ value: String) throws { writeText(value) }
    func encode(_ value: Double) throws { try writeFloat(value, at: codingPath) }
    func encode(_ value: Float) throws { try writeFloat(value, at: codingPath) }
    func encode(_ value: Int) throws { writeInteger(value) }
    func encode(_ value: Int8) throws { writeInteger(value) }
    func encode(_ value: Int16) throws { writeInteger(value) }
    func encode(_ value: Int32) throws { writeInteger(value) }
    func encode(_ value: Int64) throws { writeInteger(value) }
    func encode(_ value: UInt) throws { writeInteger(value) }
    func encode(_ value: UInt8) throws { writeInteger(value) }
    func encode(_ value: UInt16) throws { writeInteger(value) }
    func encode(_ value: UInt32) throws { writeInteger(value) }
    func encode(_ value: UInt64) throws { writeInteger(value) }
    func encode<T: Encodable>(_ value: T) throws { try write(value, at: codingPath) }
}

/// An object: each entry writes its key, then its value.
private struct JSONBKeyedContainer<Key: CodingKey>: KeyedEncodingContainerProtocol {
    let encoding: JSONBEncoding
    let depth: Int
    let start: Int
    let codingPath: [any CodingKey]

    /// Makes this object the innermost open container and writes `key`; the caller then writes the value.
    private func writeKey(_ key: Key) throws {
        try encoding.prepare(depth: depth, start: start, codingPath: codingPath)
        encoding.writeText(key.stringValue)
    }

    mutating func encodeNil(forKey key: Key) throws { try writeKey(key); encoding.writeNull() }
    mutating func encode(_ value: Bool, forKey key: Key) throws { try writeKey(key); encoding.writeBool(value) }
    mutating func encode(_ value: String, forKey key: Key) throws { try writeKey(key); encoding.writeText(value) }
    mutating func encode(_ value: Double, forKey key: Key) throws { try writeKey(key); try encoding.writeFloat(value, at: codingPath + [key]) }
    mutating func encode(_ value: Float, forKey key: Key) throws { try writeKey(key); try encoding.writeFloat(value, at: codingPath + [key]) }
    mutating func encode(_ value: Int, forKey key: Key) throws { try writeKey(key); encoding.writeInteger(value) }
    mutating func encode(_ value: Int8, forKey key: Key) throws { try writeKey(key); encoding.writeInteger(value) }
    mutating func encode(_ value: Int16, forKey key: Key) throws { try writeKey(key); encoding.writeInteger(value) }
    mutating func encode(_ value: Int32, forKey key: Key) throws { try writeKey(key); encoding.writeInteger(value) }
    mutating func encode(_ value: Int64, forKey key: Key) throws { try writeKey(key); encoding.writeInteger(value) }
    mutating func encode(_ value: UInt, forKey key: Key) throws { try writeKey(key); encoding.writeInteger(value) }
    mutating func encode(_ value: UInt8, forKey key: Key) throws { try writeKey(key); encoding.writeInteger(value) }
    mutating func encode(_ value: UInt16, forKey key: Key) throws { try writeKey(key); encoding.writeInteger(value) }
    mutating func encode(_ value: UInt32, forKey key: Key) throws { try writeKey(key); encoding.writeInteger(value) }
    mutating func encode(_ value: UInt64, forKey key: Key) throws { try writeKey(key); encoding.writeInteger(value) }
    mutating func encode<T: Encodable>(_ value: T, forKey key: Key) throws {
        try writeKey(key)
        try encoding.write(value, at: codingPath + [key])
    }

    mutating func nestedContainer<NestedKey: CodingKey>(keyedBy keyType: NestedKey.Type, forKey key: Key) -> KeyedEncodingContainer<NestedKey> {
        // Not throwing by protocol; an out-of-order write surfaces on the nested container's first use instead.
        try? writeKey(key)
        let opened: (depth: Int, start: Int) = encoding.openContainer(ElementType.object)
        return KeyedEncodingContainer(JSONBKeyedContainer<NestedKey>(encoding: encoding, depth: opened.depth, start: opened.start, codingPath: codingPath + [key]))
    }

    mutating func nestedUnkeyedContainer(forKey key: Key) -> any UnkeyedEncodingContainer {
        try? writeKey(key)
        let opened: (depth: Int, start: Int) = encoding.openContainer(ElementType.array)
        return JSONBUnkeyedContainer(encoding: encoding, depth: opened.depth, start: opened.start, codingPath: codingPath + [key])
    }

    /// The value written through the returned encoder becomes the entry for `"super"`. It must write exactly one
    /// value before this object is written to again.
    mutating func superEncoder() -> any Encoder {
        try? encoding.prepare(depth: depth, start: start, codingPath: codingPath)
        encoding.writeText("super")
        encoding.levelContainer = nil
        return encoding
    }

    mutating func superEncoder(forKey key: Key) -> any Encoder {
        try? writeKey(key)
        encoding.levelContainer = nil
        return encoding
    }
}

/// An array: each element is written in turn.
private struct JSONBUnkeyedContainer: UnkeyedEncodingContainer {
    let encoding: JSONBEncoding
    let depth: Int
    let start: Int
    let codingPath: [any CodingKey]
    private(set) var count: Int = 0

    init(encoding: JSONBEncoding, depth: Int, start: Int, codingPath: [any CodingKey]) {
        self.encoding = encoding
        self.depth = depth
        self.start = start
        self.codingPath = codingPath
    }

    /// Makes this array the innermost open container before an element is written.
    private mutating func next() throws {
        try encoding.prepare(depth: depth, start: start, codingPath: codingPath)
        count += 1
    }

    /// The path of the element being written, for errors and nested values.
    private var elementPath: [any CodingKey] { codingPath + [JSONBIndexKey(intValue: count - 1)] }

    mutating func encodeNil() throws { try next(); encoding.writeNull() }
    mutating func encode(_ value: Bool) throws { try next(); encoding.writeBool(value) }
    mutating func encode(_ value: String) throws { try next(); encoding.writeText(value) }
    mutating func encode(_ value: Double) throws { try next(); try encoding.writeFloat(value, at: elementPath) }
    mutating func encode(_ value: Float) throws { try next(); try encoding.writeFloat(value, at: elementPath) }
    mutating func encode(_ value: Int) throws { try next(); encoding.writeInteger(value) }
    mutating func encode(_ value: Int8) throws { try next(); encoding.writeInteger(value) }
    mutating func encode(_ value: Int16) throws { try next(); encoding.writeInteger(value) }
    mutating func encode(_ value: Int32) throws { try next(); encoding.writeInteger(value) }
    mutating func encode(_ value: Int64) throws { try next(); encoding.writeInteger(value) }
    mutating func encode(_ value: UInt) throws { try next(); encoding.writeInteger(value) }
    mutating func encode(_ value: UInt8) throws { try next(); encoding.writeInteger(value) }
    mutating func encode(_ value: UInt16) throws { try next(); encoding.writeInteger(value) }
    mutating func encode(_ value: UInt32) throws { try next(); encoding.writeInteger(value) }
    mutating func encode(_ value: UInt64) throws { try next(); encoding.writeInteger(value) }
    mutating func encode<T: Encodable>(_ value: T) throws {
        try next()
        try encoding.write(value, at: elementPath)
    }

    mutating func nestedContainer<NestedKey: CodingKey>(keyedBy keyType: NestedKey.Type) -> KeyedEncodingContainer<NestedKey> {
        try? next()
        let opened: (depth: Int, start: Int) = encoding.openContainer(ElementType.object)
        return KeyedEncodingContainer(JSONBKeyedContainer<NestedKey>(encoding: encoding, depth: opened.depth, start: opened.start, codingPath: elementPath))
    }

    mutating func nestedUnkeyedContainer() -> any UnkeyedEncodingContainer {
        try? next()
        let opened: (depth: Int, start: Int) = encoding.openContainer(ElementType.array)
        return JSONBUnkeyedContainer(encoding: encoding, depth: opened.depth, start: opened.start, codingPath: elementPath)
    }

    mutating func superEncoder() -> any Encoder {
        try? next()
        encoding.levelContainer = nil
        return encoding
    }
}

/// An array index in a coding path, for errors.
private struct JSONBIndexKey: CodingKey {
    let intValue: Int?
    var stringValue: String { "Index \(intValue ?? 0)" }

    init(intValue: Int) { self.intValue = intValue }
    init?(stringValue: String) { nil }
}
