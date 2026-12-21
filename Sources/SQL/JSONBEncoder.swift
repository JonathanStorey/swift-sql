public import Foundation
import Versioning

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
        if let error = encoding.containerError { throw error }
        if encoding.pendingSuper == encoding.bytes.count {
            throw EncodingError.invalidValue((), .init(codingPath: [], debugDescription: "An empty super encoder has no JSON value."))
        }
        return Data(encoding.bytes)
    }
}

/// The encoder's whole state: one growing byte buffer, and the arrays and objects still open in it.
///
/// It is also the single-value container: a value's `encode(to:)` that asks for one writes straight into the
/// buffer. Arrays and objects are written in order, so a container can only be written while it is the innermost
/// one still open; writing to a container after a sibling or its parent has moved on throws (`JSONEncoder` builds
/// a tree and allows it, at the cost of an allocation per value).
final class JSONBEncoding: Encoder, SingleValueEncodingContainer {
    var bytes: [UInt8] = []
    // Nested container factories cannot throw. Retain the first failed
    // preparation so even an unused child prevents returning malformed bytes.
    var containerError: EncodingError?
    var pendingSuper: Int = -1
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
        guard depth < open.count, open[depth] == start, pendingSuper != bytes.count else {
            if let containerError { throw containerError }
            let error = EncodingError.invalidValue((), .init(codingPath: codingPath, debugDescription: "JSONB containers must finish each child before writing a sibling or parent."))
            containerError = error
            throw error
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
        var magnitude: I.Magnitude = value.magnitude
        var digits: Int = 1
        var probe: I.Magnitude = magnitude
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

    /// Built-in integers cannot open nested containers or call back into the encoder.
    /// Write the entire array under one header without preparing a child per element.
    private func writeIntegers<I: FixedWidthInteger>(_ values: [I]) {
        let container = openContainer(ElementType.array)
        for value in values { writeInteger(value) }
        close(downTo: container.depth)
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
        case ObjectIdentifier(Int128.self): writeInteger(value as! Int128)
        case ObjectIdentifier(UInt128.self): writeInteger(value as! UInt128)
        case ObjectIdentifier(Double.self): try writeFloat(value as! Double, at: codingPath())
        case ObjectIdentifier(Float.self): try writeFloat(value as! Float, at: codingPath())
        case ObjectIdentifier([Int].self): writeIntegers(value as! [Int])
        case ObjectIdentifier([Int8].self): writeIntegers(value as! [Int8])
        case ObjectIdentifier([Int16].self): writeIntegers(value as! [Int16])
        case ObjectIdentifier([Int32].self): writeIntegers(value as! [Int32])
        case ObjectIdentifier([Int64].self): writeIntegers(value as! [Int64])
        case ObjectIdentifier([Int128].self): writeIntegers(value as! [Int128])
        case ObjectIdentifier([UInt].self): writeIntegers(value as! [UInt])
        case ObjectIdentifier([UInt8].self): writeIntegers(value as! [UInt8])
        case ObjectIdentifier([UInt16].self): writeIntegers(value as! [UInt16])
        case ObjectIdentifier([UInt32].self): writeIntegers(value as! [UInt32])
        case ObjectIdentifier([UInt64].self): writeIntegers(value as! [UInt64])
        case ObjectIdentifier([UInt128].self): writeIntegers(value as! [UInt128])
        // JSONEncoder's defaults: seconds since 2001, base64, the absolute string.
        case ObjectIdentifier(Date.self): try writeFloat((value as! Date).timeIntervalSinceReferenceDate, at: codingPath())
        case ObjectIdentifier(Data.self): writeText((value as! Data).base64EncodedString())
        case ObjectIdentifier(URL.self): writeText((value as! URL).absoluteString)
        case ObjectIdentifier(JSONRepresentation.self): try writeRepresentation(value as! JSONRepresentation)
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

    /// Writes a JSON tree, such as a merge's result, in a loop rather than through `encode(to:)` at every level, so
    /// how deep it nests is not bounded by the thread's stack: 512 levels, as SQLite allows, overflowed the 512 KiB of
    /// a secondary thread on Apple platforms, at about 1.4 KiB of stack a level in release and 4.9 KiB in debug. The
    /// bytes are those `encode(to:)` writes: every scalar still encodes itself, which nests nothing.
    func writeRepresentation(_ root: JSONRepresentation) throws {
        // The arrays and objects still being written, innermost last: each one's depth in `open`, the container, and
        // the index of its next element.
        var containers: [(depth: Int, container: JSONRepresentation, next: Int)] = []
        var value: JSONRepresentation = root
        while true {
            switch value {
            case .array:
                containers.append((depth: openContainer(ElementType.array).depth, container: value, next: 0))
            case .object:
                containers.append((depth: openContainer(ElementType.object).depth, container: value, next: 0))
            default:
                try value.encode(to: self)
            }
            // The next value is the next element of the innermost container with one left; finished ones close.
            var found: JSONRepresentation? = nil
            while found == nil, let innermost: (depth: Int, container: JSONRepresentation, next: Int) = containers.last {
                let index: Int = innermost.next
                switch innermost.container {
                case .array(let elements) where index < elements.count:
                    found = elements[index]
                case .object(let entries) where index < entries.count:
                    writeText(entries[index].key)
                    found = entries[index].value
                default:
                    close(downTo: innermost.depth)
                    containers.removeLast()
                    continue
                }
                containers[containers.count - 1].next = index + 1
            }
            guard let found else { return }
            value = found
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
    func encode(_ value: Int128) throws { writeInteger(value) }
    func encode(_ value: UInt128) throws { writeInteger(value) }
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
    mutating func encode(_ value: Int128, forKey key: Key) throws { try writeKey(key); encoding.writeInteger(value) }
    mutating func encode(_ value: UInt128, forKey key: Key) throws { try writeKey(key); encoding.writeInteger(value) }
    mutating func encode<T: Encodable>(_ value: T, forKey key: Key) throws {
        try writeKey(key)
        try encoding.write(value, at: codingPath + [key])
    }

    mutating func nestedContainer<NestedKey: CodingKey>(keyedBy keyType: NestedKey.Type, forKey key: Key) -> KeyedEncodingContainer<NestedKey> {
        // prepare retains any error for the outer encode call.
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
        encoding.pendingSuper = encoding.bytes.count
        return encoding
    }

    mutating func superEncoder(forKey key: Key) -> any Encoder {
        try? writeKey(key)
        encoding.levelContainer = nil
        encoding.pendingSuper = encoding.bytes.count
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
    mutating func encode(_ value: Int128) throws { try next(); encoding.writeInteger(value) }
    mutating func encode(_ value: UInt128) throws { try next(); encoding.writeInteger(value) }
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
        encoding.pendingSuper = encoding.bytes.count
        return encoding
    }
}

extension JSONBEncoder {
    /// The JSONB for the JSON text `json`: the same bytes as `encode(JSONRepresentation(parsing: json))`, written in
    /// one pass with no tree in between, as a server's records arrive.
    ///
    ///     let theirs: Data = try JSONBEncoder().encode(parsing: text)
    ///
    /// Numbers are written as `JSONRepresentation` reads them: an integer that fits `Int64` or `UInt64` as its
    /// digits, and a fraction already spelled as `Double` spells it as that text. Text read any other way, such as
    /// `1e2` or `2.50`, a non-ASCII key, nesting deeper than 512, or anything that is not JSON, takes the tree instead,
    /// so the bytes and the errors stay the same.
    /// - Throws: `DecodingError.dataCorrupted` when `json` is not one JSON value, as ``JSONRepresentation/init(parsing:)-(String)`` throws.
    func encode(parsing json: String) throws -> Data {
        var json: String = json
        let transcoded: [UInt8]? = json.withUTF8 { (text: UnsafeBufferPointer<UInt8>) -> [UInt8]? in
            var bytes: [UInt8] = []
            bytes.reserveCapacity(text.count)
            // The arrays and objects still open, innermost last: the header to fill in, and for an object where its
            // keys begin in `keys`, the payloads of every open object's keys, so a repeated key is caught.
            var open: [(start: Int, isArray: Bool, firstKey: Int)] = []
            var keys: [Range<Int>] = []
            var index: Int = 0

            /// The smallest header for a payload of `size` bytes, as `JSONBEncoding.writeHeader(_:size:)` writes it.
            func header(_ type: UInt8, size: Int) {
                switch size {
                case ..<12: bytes.append(UInt8(truncatingIfNeeded: size) << 4 | type)
                case ..<0x100: bytes.append(contentsOf: [0xC0 | type, UInt8(truncatingIfNeeded: size)])
                case ..<0x10000: bytes.append(contentsOf: [0xD0 | type, UInt8(truncatingIfNeeded: size >> 8), UInt8(truncatingIfNeeded: size)])
                default:
                    bytes.append(0xE0 | type)
                    for shift: Int in [24, 16, 8, 0] { bytes.append(UInt8(truncatingIfNeeded: size >> shift)) }
                }
            }
            func skipWhitespace() {
                while index < text.count, text[index] == 0x20 || text[index] == 0x0A || text[index] == 0x0D || text[index] == 0x09 { index += 1 }
            }
            /// Moves past `byte` when it is next.
            func next(is byte: UInt8) -> Bool {
                guard index < text.count, text[index] == byte else { return false }
                index += 1
                return true
            }
            /// Fills in the innermost container's 5-byte header, as `JSONBEncoding.close(downTo:)` does.
            func close() {
                let closed: (start: Int, isArray: Bool, firstKey: Int) = open.removeLast()
                let size: Int = bytes.count - closed.start - 5
                for offset: Int in 1...4 { bytes[closed.start + offset] = UInt8(truncatingIfNeeded: size >> (32 - 8 * offset)) }
                if !closed.isArray { keys.removeLast(keys.count - closed.firstKey) }
            }
            /// Writes the string whose opening quote is at `index`, unescaped, as TEXT, or TEXTRAW when it holds a
            /// character JSON must escape. Returns its payload's range in `bytes` and whether it is all ASCII, or nil
            /// when it is not a valid JSON string.
            func string() -> (payload: Range<Int>, isASCII: Bool)? {
                index += 1
                let start: Int = index
                var isASCII: Bool = true
                while index < text.count, text[index] != 0x22, text[index] != 0x5C {
                    guard text[index] >= 0x20 else { return nil }
                    if text[index] >= 0x80 { isASCII = false }
                    index += 1
                }
                guard index < text.count else { return nil }
                /// Writes `payload` as TEXT, or as TEXTRAW when it holds a character JSON must escape, which only
                /// unescaped text can.
                func write(_ payload: UnsafeBufferPointer<UInt8>, unescaped: Bool) -> (payload: Range<Int>, isASCII: Bool)? {
                    if !isASCII, String(validating: payload, as: UTF8.self) == nil { return nil }
                    let needsEscaping: Bool = unescaped && payload.contains { (byte: UInt8) -> Bool in byte < 0x20 || byte == 0x22 || byte == 0x5C }
                    header(needsEscaping ? ElementType.textRaw : ElementType.text, size: payload.count)
                    let begin: Int = bytes.count
                    bytes.append(contentsOf: payload)
                    return (begin..<bytes.count, isASCII)
                }
                guard text[index] == 0x5C else {
                    index += 1
                    return write(UnsafeBufferPointer(rebasing: text[start..<index - 1]), unescaped: false)
                }
                // An escape: the rest is decoded scalar by scalar.
                var decoded: [UInt8] = Array(text[start..<index])
                while true {
                    guard index < text.count else { return nil }
                    let byte: UInt8 = text[index]
                    index += 1
                    if byte == 0x22 { break }
                    guard byte >= 0x20 else { return nil }
                    guard byte == 0x5C else {
                        if byte >= 0x80 { isASCII = false }
                        decoded.append(byte)
                        continue
                    }
                    guard index < text.count else { return nil }
                    let escape: UInt8 = text[index]
                    index += 1
                    switch escape {
                    case 0x22, 0x5C, 0x2F: decoded.append(escape)
                    case UInt8(ascii: "b"): decoded.append(0x08)
                    case UInt8(ascii: "f"): decoded.append(0x0C)
                    case UInt8(ascii: "n"): decoded.append(0x0A)
                    case UInt8(ascii: "r"): decoded.append(0x0D)
                    case UInt8(ascii: "t"): decoded.append(0x09)
                    case UInt8(ascii: "u"):
                        /// The four hex digits after `\u`.
                        func hex() -> UInt32? {
                            guard index + 4 <= text.count else { return nil }
                            var value: UInt32 = 0
                            for byte: UInt8 in text[index..<index + 4] {
                                guard let digit: UInt32 = UInt32(String(UnicodeScalar(byte)), radix: 16) else { return nil }
                                value = value << 4 | digit
                            }
                            index += 4
                            return value
                        }
                        guard var scalar: UInt32 = hex() else { return nil }
                        // A high surrogate must be followed by a low one, which together name one scalar.
                        if (0xD800...0xDBFF).contains(scalar) {
                            guard next(is: 0x5C), next(is: UInt8(ascii: "u")), let low: UInt32 = hex(), (0xDC00...0xDFFF).contains(low) else { return nil }
                            scalar = 0x10000 + ((scalar - 0xD800) << 10) + (low - 0xDC00)
                        }
                        guard let unicode: Unicode.Scalar = Unicode.Scalar(scalar) else { return nil }
                        if !unicode.isASCII { isASCII = false }
                        UTF8.encode(unicode) { (unit: UInt8) -> Void in decoded.append(unit) }
                    default:
                        return nil
                    }
                }
                return decoded.withUnsafeBufferPointer { (payload: UnsafeBufferPointer<UInt8>) -> (payload: Range<Int>, isASCII: Bool)? in
                    write(payload, unescaped: true)
                }
            }
            /// Writes an object's key and moves past its colon, or returns false when there is none, or it is not
            /// ASCII, or the object already has it.
            func key() -> Bool {
                guard index < text.count, text[index] == 0x22, let written: (payload: Range<Int>, isASCII: Bool) = string(), written.isASCII else { return false }
                for earlier: Range<Int> in keys[open[open.count - 1].firstKey...] where earlier.count == written.payload.count {
                    if bytes[earlier].elementsEqual(bytes[written.payload]) { return false }
                }
                keys.append(written.payload)
                skipWhitespace()
                return next(is: UInt8(ascii: ":"))
            }

            while true {
                // A value, unless an opening bracket starts a container with something in it.
                skipWhitespace()
                guard index < text.count else { return nil }
                switch text[index] {
                case UInt8(ascii: "["), UInt8(ascii: "{"):
                    guard open.count < 512 else { return nil }
                    let isArray: Bool = text[index] == UInt8(ascii: "[")
                    index += 1
                    open.append((start: bytes.count, isArray: isArray, firstKey: keys.count))
                    bytes.append(contentsOf: [0xE0 | (isArray ? ElementType.array : ElementType.object), 0, 0, 0, 0])
                    skipWhitespace()
                    if next(is: isArray ? UInt8(ascii: "]") : UInt8(ascii: "}")) {
                        close()
                    } else {
                        if !isArray { guard key() else { return nil } }
                        continue
                    }
                case 0x22:
                    guard string() != nil else { return nil }
                case UInt8(ascii: "t"), UInt8(ascii: "f"), UInt8(ascii: "n"):
                    let literal: (word: StaticString, element: UInt8) = switch text[index] {
                    case UInt8(ascii: "t"): ("true", ElementType.true)
                    case UInt8(ascii: "f"): ("false", ElementType.false)
                    default: ("null", ElementType.null)
                    }
                    let count: Int = literal.word.utf8CodeUnitCount
                    guard text.count - index >= count,
                          literal.word.withUTF8Buffer({ (word: UnsafeBufferPointer<UInt8>) -> Bool in text[index..<index + count].elementsEqual(word) }) else { return nil }
                    index += count
                    bytes.append(literal.element)
                case UInt8(ascii: "-"), UInt8(ascii: "0")...UInt8(ascii: "9"):
                    // The JSON number grammar, then its text as JSONRepresentation keeps it.
                    let start: Int = index
                    var isInteger: Bool = true
                    func digits() -> Int {
                        let first: Int = index
                        while index < text.count, text[index] >= 0x30, text[index] <= 0x39 { index += 1 }
                        return index - first
                    }
                    _ = next(is: UInt8(ascii: "-"))
                    if !next(is: UInt8(ascii: "0")) { guard digits() > 0 else { return nil } }
                    if next(is: UInt8(ascii: ".")) {
                        isInteger = false
                        guard digits() > 0 else { return nil }
                    }
                    if next(is: UInt8(ascii: "e")) || next(is: UInt8(ascii: "E")) {
                        isInteger = false
                        _ = next(is: UInt8(ascii: "+")) || next(is: UInt8(ascii: "-"))
                        guard digits() > 0 else { return nil }
                    }
                    let number: String = String(decoding: UnsafeBufferPointer(rebasing: text[start..<index]), as: UTF8.self)
                    if isInteger, let value: Int64 = Int64(number) {
                        let canonical: String = String(value)
                        header(ElementType.int, size: canonical.utf8.count)
                        bytes.append(contentsOf: canonical.utf8)
                    } else if isInteger, let value: UInt64 = UInt64(number) {
                        let canonical: String = String(value)
                        header(ElementType.int, size: canonical.utf8.count)
                        bytes.append(contentsOf: canonical.utf8)
                    } else if !isInteger, let value: Double = Double(number), value.isFinite,
                              value.rounded(.towardZero) != value, value.description == number {
                        header(ElementType.float, size: number.utf8.count)
                        bytes.append(contentsOf: number.utf8)
                    } else {
                        return nil
                    }
                default:
                    return nil
                }

                // Hand the value to the innermost open container, closing each one that ends with it.
                closing: while true {
                    skipWhitespace()
                    guard let innermost: (start: Int, isArray: Bool, firstKey: Int) = open.last else {
                        return index == text.count ? bytes : nil
                    }
                    if next(is: UInt8(ascii: ",")) {
                        if !innermost.isArray {
                            skipWhitespace()
                            guard key() else { return nil }
                        }
                        break closing
                    }
                    guard next(is: innermost.isArray ? UInt8(ascii: "]") : UInt8(ascii: "}")) else { return nil }
                    close()
                }
            }
        }
        if let transcoded { return Data(transcoded) }
        return try encode(try JSONRepresentation(parsing: json))
    }
}
