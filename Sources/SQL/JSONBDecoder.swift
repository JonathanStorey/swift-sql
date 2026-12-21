public import Foundation
import Versioning

/// Decodes `Decodable` values from SQLite JSONB: the binary JSON format SQLite stores and reads natively
/// (SQLite 3.45+). Read the column as a BLOB; no `json(col)` conversion is needed.
///
///     let user: User = try JSONBDecoder().decode(User.self, from: blob)
///
/// It reads what ``JSONBEncoder`` writes and anything SQLite's own `jsonb()` produces, including escaped text and
/// JSON5 numbers and strings. Values are read the way `JSONDecoder` reads them by default:
/// - `Date` from its `timeIntervalSinceReferenceDate` (`JSONDecoder.DateDecodingStrategy.deferredToDate`).
/// - `Data` from a base64 string; `URL` from its string; `Decimal` from a number, keeping every digit.
/// - A number decodes as any numeric type it fits exactly; one that does not fit throws.
/// - Keys may be asked for in any order. A lookup starts where the previous one matched, so the usual case,
///   keys asked for in the order they were written, finds each key on the first comparison.
///
/// Nothing is parsed up front: each value is located by hopping over headers when it is asked for.
public struct JSONBDecoder {
    public init() {}

    /// The folder a database copies its `@Asset` files into, which a decoded asset's name is resolved against.
    var assetsDirectory: URL?

    init(assetsDirectory: URL?) {
        self.assetsDirectory = assetsDirectory
    }

    public func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        try data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) throws -> T in try decode(type, from: bytes) }
    }

    /// Decodes `type` from JSONB read in place, such as SQLite's own buffer for a column, without copying it.
    /// The bytes must stay valid until it returns.
    func decode<T: Decodable>(_ type: T.Type, from bytes: UnsafeRawBufferPointer) throws -> T {
        let decoding: JSONBDecoding = JSONBDecoding(bytes: bytes.assumingMemoryBound(to: UInt8.self))
        decoding.assetsDirectory = assetsDirectory
        let root: JSONBElement = try decoding.element(at: 0, end: decoding.bytes.count, codingPath: [])
        guard root.payload.upperBound == decoding.bytes.count else {
            throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "The JSONB has \(decoding.bytes.count - root.payload.upperBound) bytes after its top-level value."))
        }
        return try decoding.read(type, from: root, at: [])
    }

    /// Decodes as ``decode(_:from:)`` does, and tells whether `type` read every key of every object in `data`.
    ///
    ///     let (person, readsEveryKey) = try JSONBDecoder().decode(Person.self, checking: blob)
    ///
    /// When it did not, the JSONB holds something the type would not write back, such as a field a newer version
    /// added. When it did, the type describes every field, whatever the key order or number spelling. Entries are
    /// counted by where they start, so a key read twice, or a container asked for twice, counts once.
    func decode<T: Decodable>(_ type: T.Type, checking data: Data) throws -> (value: T, readsEveryKey: Bool) {
        try data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) throws -> (value: T, readsEveryKey: Bool) in
            try decode(type, checking: bytes)
        }
    }

    /// Decodes as ``decode(_:checking:)`` does, from JSONB read in place.
    func decode<T: Decodable>(_ type: T.Type, checking bytes: UnsafeRawBufferPointer) throws -> (value: T, readsEveryKey: Bool) {
        let decoding: JSONBDecoding = JSONBDecoding(bytes: bytes.assumingMemoryBound(to: UInt8.self))
        decoding.counts = true
        decoding.assetsDirectory = assetsDirectory
        let root: JSONBElement = try decoding.element(at: 0, end: decoding.bytes.count, codingPath: [])
        guard root.payload.upperBound == decoding.bytes.count else {
            throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "The JSONB has \(decoding.bytes.count - root.payload.upperBound) bytes after its top-level value."))
        }
        let value: T = try decoding.read(type, from: root, at: [])
        return (value: value, readsEveryKey: decoding.reads == decoding.entries)
    }
}

/// One JSONB element: its type, and where its payload lies in the buffer.
typealias JSONBElement = (type: UInt8, payload: Range<Int>)

/// The decoder's whole state: the JSONB bytes, and the element being decoded.
///
/// It is also the single-value container: a value's `init(from:)` that asks for one reads the current element.
final class JSONBDecoding: Decoder, SingleValueDecodingContainer {
    /// The JSONB, borrowed for the length of one `decode`: read in place, never copied.
    let bytes: UnsafeBufferPointer<UInt8>
    /// The element the current `init(from:)` decodes.
    var element: JSONBElement
    var codingPath: [any CodingKey]
    /// The folder an ``Asset`` read here resolves its file's name against: see ``JSONBDecoder/assetsDirectory``.
    var assetsDirectory: URL?
    let userInfo: [CodingUserInfoKey: Any] = [:]

    /// Whether keyed containers count their entries and the keys read, for `decode(_:checking:)`.
    var counts: Bool = false
    /// The id of each `Identifiable` element read from an array, by the offset where it starts, while
    /// ``JSONBDecoder/complete(_:from:using:)`` matches elements by id; nil otherwise.
    var identities: [Int: AnyHashable]? = nil
    /// The offsets of the entries of every object a keyed container was made for, while counting.
    var entries: Set<Int> = []
    /// The offsets of the entries whose keys were read, while counting: a key read twice counts once.
    var reads: Set<Int> = []

    /// Stands in for a missing value, as `superDecoder()` reads when there is no `"super"` key.
    static let null: JSONBElement = (ElementType.null, 0..<0)

    init(bytes: UnsafeBufferPointer<UInt8>, element: JSONBElement = JSONBDecoding.null, codingPath: [any CodingKey] = []) {
        self.bytes = bytes
        self.element = element
        self.codingPath = codingPath
    }

    /// Whether `left`, in these bytes, and `right`, in `other`'s, differ in a scalar at the same place: the same
    /// keys in the same order down to a number, text or boolean whose bytes differ. Only the first branch that
    /// differs is followed. True proves an edit; false proves nothing, as key order and number spelling are left
    /// to a comparison through the type.
    func changedScalar(_ left: JSONBElement, comparedWith other: JSONBDecoding, _ right: JSONBElement) throws -> Bool {
        switch (left.type, right.type) {
        case (ElementType.int, ElementType.int), (ElementType.text, ElementType.text):
            return !bytes[left.payload].elementsEqual(other.bytes[right.payload])
        case (ElementType.true, ElementType.false), (ElementType.false, ElementType.true):
            return true
        case (ElementType.object, ElementType.object), (ElementType.array, ElementType.array):
            var mine: Int = left.payload.lowerBound
            var theirs: Int = right.payload.lowerBound
            while mine < left.payload.upperBound, theirs < right.payload.upperBound {
                if left.type == ElementType.object {
                    // Another key at the same place: not a change of one scalar.
                    let key: JSONBElement = try element(at: mine, end: left.payload.upperBound, codingPath: [])
                    let otherKey: JSONBElement = try other.element(at: theirs, end: right.payload.upperBound, codingPath: [])
                    guard bytes[mine..<key.payload.upperBound].elementsEqual(other.bytes[theirs..<otherKey.payload.upperBound]) else { return false }
                    mine = key.payload.upperBound
                    theirs = otherKey.payload.upperBound
                }
                let value: JSONBElement = try element(at: mine, end: left.payload.upperBound, codingPath: [])
                let otherValue: JSONBElement = try other.element(at: theirs, end: right.payload.upperBound, codingPath: [])
                if !bytes[mine..<value.payload.upperBound].elementsEqual(other.bytes[theirs..<otherValue.payload.upperBound]) {
                    return try changedScalar(value, comparedWith: other, otherValue)
                }
                mine = value.payload.upperBound
                theirs = otherValue.payload.upperBound
            }
            return false
        default:
            return false
        }
    }

    // MARK: Elements

    /// Reads the header at `offset`. The element must end by `end`, the end of its parent's payload.
    func element(at offset: Int, end: Int, codingPath: @autoclosure () -> [any CodingKey]) throws -> JSONBElement {
        guard offset < end else {
            throw corrupted("The JSONB ends where a value was expected.", at: codingPath())
        }
        let first: UInt8 = bytes[offset]
        let nibble: UInt8 = first >> 4
        var size: Int = Int(nibble)
        var start: Int = offset + 1
        // 12, 13, 14 and 15 mean the size follows in 1, 2, 4 or 8 big-endian bytes.
        if nibble >= 12 {
            let width: Int = 1 << Int(nibble - 12)
            guard width <= end - start else {
                throw corrupted("The JSONB ends inside a header.", at: codingPath())
            }
            size = 0
            for index: Int in start..<start + width { size = size << 8 | Int(bytes[index]) }
            start += width
        }
        guard first & 0x0F <= ElementType.object, size >= 0, size <= end - start else {
            throw corrupted("The JSONB has an invalid header at offset \(offset).", at: codingPath())
        }
        return (first & 0x0F, start..<start + size)
    }

    // MARK: Errors

    func corrupted(_ description: String, at codingPath: [any CodingKey]) -> DecodingError {
        .dataCorrupted(.init(codingPath: codingPath, debugDescription: description))
    }

    /// The error for finding `element` where a `T` was expected: `valueNotFound` for null, else `typeMismatch`.
    func mismatch<T>(_ type: T.Type, _ element: JSONBElement, at codingPath: [any CodingKey]) -> DecodingError {
        let found: String
        switch element.type {
        case ElementType.null:
            return .valueNotFound(type, .init(codingPath: codingPath, debugDescription: "Expected \(type) value but found null instead."))
        case ElementType.true, ElementType.false: found = "a boolean"
        case ElementType.int...ElementType.float5: found = "a number"
        case ElementType.text...ElementType.textRaw: found = "a string"
        case ElementType.array: found = "an array"
        default: found = "an object"
        }
        return .typeMismatch(type, .init(codingPath: codingPath, debugDescription: "Expected to decode \(type) but found \(found) instead."))
    }

    // MARK: Scalars

    func bool(_ element: JSONBElement, at codingPath: @autoclosure () -> [any CodingKey]) throws -> Bool {
        switch element.type {
        case ElementType.true: return true
        case ElementType.false: return false
        default: throw mismatch(Bool.self, element, at: codingPath())
        }
    }

    /// Reads an integer's digits directly from the buffer, with overflow checks, without an intermediate `String`.
    /// Other number forms decode when their value is a whole number that fits, as with `JSONDecoder`.
    func integer<I: FixedWidthInteger>(_ element: JSONBElement, at codingPath: @autoclosure () -> [any CodingKey]) throws -> I {
        switch element.type {
        case ElementType.int:
            var index: Int = element.payload.lowerBound
            let end: Int = element.payload.upperBound
            let isNegative: Bool = index < end && bytes[index] == UInt8(ascii: "-")
            if isNegative { index += 1 }
            guard index < end else {
                throw corrupted("The JSONB has an empty integer.", at: codingPath())
            }
            var value: I = 0
            while index < end {
                let digit: UInt8 = bytes[index] &- UInt8(ascii: "0")
                guard digit < 10 else {
                    throw corrupted("The JSONB has an invalid integer.", at: codingPath())
                }
                // Negative numbers accumulate downward, so the most negative value of `I` fits.
                let shifted: (partialValue: I, overflow: Bool) = value.multipliedReportingOverflow(by: 10)
                let next: (partialValue: I, overflow: Bool) = isNegative
                    ? shifted.partialValue.subtractingReportingOverflow(I(digit))
                    : shifted.partialValue.addingReportingOverflow(I(digit))
                guard !shifted.overflow, !next.overflow else {
                    throw corrupted("Number \(String(decoding: UnsafeBufferPointer(rebasing: bytes[element.payload]), as: UTF8.self)) does not fit in \(I.self).", at: codingPath())
                }
                value = next.partialValue
                index += 1
            }
            return value
        case ElementType.int5, ElementType.float, ElementType.float5:
            let number: String = String(decoding: bytes[element.payload], as: UTF8.self)
            guard let value: I = Self.exactInteger(number, hex: element.type == ElementType.int5) else {
                throw corrupted("Number \(number) does not fit in \(I.self).", at: codingPath())
            }
            return value
        default:
            throw mismatch(I.self, element, at: codingPath())
        }
    }

    /// The integer `text` spells, a JSON or JSON5 number such as `1.5e3` or `0x1F` when `hex`, or nil when it has a
    /// fraction or does not fit `I`. The decimal point is shifted in the digits themselves, as a `Double` on the way
    /// would round a fraction to an integer or change the low bits of a wide id.
    private static func exactInteger<I: FixedWidthInteger>(_ text: String, hex: Bool) -> I? {
        let sign: String = text.first == "-" ? "-" : ""
        let magnitude: Substring = text.dropFirst(text.first == "+" || text.first == "-" ? 1 : 0)
        if hex {
            guard magnitude.hasPrefix("0x") || magnitude.hasPrefix("0X") else { return nil }
            return I(sign + magnitude.dropFirst(2), radix: 16)
        }
        let isDigit: (UInt8) -> Bool = { (byte: UInt8) -> Bool in (48...57).contains(byte) }
        let parts: [Substring] = magnitude.split(maxSplits: 1, omittingEmptySubsequences: false) { (character: Character) -> Bool in character == "e" || character == "E" }
        guard let mantissa: Substring = parts.first else { return nil }
        let decimal: [Substring] = mantissa.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
        let digits: String = decimal.joined()
        guard !digits.isEmpty, digits.utf8.allSatisfy(isDigit) else { return nil }
        let significant: Substring = digits.drop { (character: Character) -> Bool in character == "0" }
        var exponent: Int = 0
        if parts.count == 2 {
            let power: Substring = parts[1]
            let unsigned: Substring = power.dropFirst(power.first == "-" || power.first == "+" ? 1 : 0)
            guard !unsigned.isEmpty, unsigned.utf8.allSatisfy(isDigit) else { return nil }
            guard let parsed: Int = Int(power) else { return significant.isEmpty ? 0 : nil }
            exponent = parsed
        }
        if significant.isEmpty { return 0 }
        let fraction: Int = decimal.count == 2 ? decimal[1].count : 0
        // Bounded first, so neither the subtraction nor the zeros appended can grow without limit.
        guard exponent >= fraction - significant.count, exponent <= fraction + I.bitWidth else { return nil }
        let shift: Int = exponent - fraction
        if shift < 0 {
            guard significant.suffix(-shift).allSatisfy({ (character: Character) -> Bool in character == "0" }) else { return nil }
            return I(sign + significant.dropLast(-shift))
        }
        return I(sign + String(significant) + String(repeating: "0", count: shift))
    }

    /// Parses any number form, including JSON5's hexadecimal integers and `.5`-style floats. SQLite stores
    /// infinity as `9e999`, which parses as infinity.
    func float<F: BinaryFloatingPoint & LosslessStringConvertible>(_ element: JSONBElement, at codingPath: @autoclosure () -> [any CodingKey]) throws -> F {
        guard (ElementType.int...ElementType.float5).contains(element.type) else {
            throw mismatch(F.self, element, at: codingPath())
        }
        // Up to 15 bytes, the usual case, makes a String without allocating.
        let text: String = String(decoding: UnsafeBufferPointer(rebasing: bytes[element.payload]), as: UTF8.self)
        guard let value: F = F(text) else {
            throw corrupted("The JSONB has an invalid number, \(text).", at: codingPath())
        }
        return value
    }

    /// Plain text is used as it is; escaped text (from SQLite's `jsonb()` of JSON text) is unescaped first.
    func string(_ element: JSONBElement, at codingPath: @autoclosure () -> [any CodingKey]) throws -> String {
        switch element.type {
        case ElementType.text, ElementType.textRaw:
            return String(decoding: UnsafeBufferPointer(rebasing: bytes[element.payload]), as: UTF8.self)
        case ElementType.textJ, ElementType.text5:
            return try String(decoding: unescape(element.payload, at: codingPath()), as: UTF8.self)
        default:
            throw mismatch(String.self, element, at: codingPath())
        }
    }

    /// Whether an object key equals `utf8`, compared byte for byte without making a `String`.
    func text(_ key: JSONBElement, equals utf8: UnsafeBufferPointer<UInt8>, at codingPath: @autoclosure () -> [any CodingKey]) throws -> Bool {
        switch key.type {
        case ElementType.text, ElementType.textRaw:
            return key.payload.count == utf8.count && bytes[key.payload].elementsEqual(utf8)
        case ElementType.textJ, ElementType.text5:
            return try unescape(key.payload, at: codingPath()).elementsEqual(utf8)
        default:
            throw corrupted("The JSONB has an object key that is not text.", at: codingPath())
        }
    }

    /// The UTF-8 of escaped text with its JSON and JSON5 escapes resolved.
    func unescape(_ payload: Range<Int>, at codingPath: @autoclosure () -> [any CodingKey]) throws -> [UInt8] {
        var result: [UInt8] = []
        result.reserveCapacity(payload.count)
        var index: Int = payload.lowerBound
        let end: Int = payload.upperBound

        /// Reads `count` hexadecimal digits, or nil when they are missing or invalid.
        func hex(_ count: Int) -> UInt32? {
            guard count <= end - index else { return nil }
            var value: UInt32 = 0
            for _ in 0..<count {
                let byte: UInt8 = bytes[index]
                let digit: UInt8
                switch byte {
                case UInt8(ascii: "0")...UInt8(ascii: "9"): digit = byte - UInt8(ascii: "0")
                case UInt8(ascii: "a")...UInt8(ascii: "f"): digit = byte - UInt8(ascii: "a") + 10
                case UInt8(ascii: "A")...UInt8(ascii: "F"): digit = byte - UInt8(ascii: "A") + 10
                default: return nil
                }
                value = value << 4 | UInt32(digit)
                index += 1
            }
            return value
        }

        while index < end {
            let byte: UInt8 = bytes[index]
            index += 1
            guard byte == UInt8(ascii: "\\") else {
                result.append(byte)
                continue
            }
            guard index < end else {
                throw corrupted("The JSONB has a truncated escape.", at: codingPath())
            }
            let escape: UInt8 = bytes[index]
            index += 1
            switch escape {
            case UInt8(ascii: "\""), UInt8(ascii: "\\"), UInt8(ascii: "/"), UInt8(ascii: "'"): result.append(escape)
            case UInt8(ascii: "b"): result.append(0x08)
            case UInt8(ascii: "f"): result.append(0x0C)
            case UInt8(ascii: "n"): result.append(0x0A)
            case UInt8(ascii: "r"): result.append(0x0D)
            case UInt8(ascii: "t"): result.append(0x09)
            case UInt8(ascii: "v"): result.append(0x0B)
            case UInt8(ascii: "0"): result.append(0x00)
            case UInt8(ascii: "x"):
                guard let code: UInt32 = hex(2) else {
                    throw corrupted("The JSONB has an invalid hexadecimal escape.", at: codingPath())
                }
                UTF8.encode(Unicode.Scalar(UInt8(code))) { (unit: UInt8) -> Void in result.append(unit) }
            case UInt8(ascii: "u"):
                guard var code: UInt32 = hex(4) else {
                    throw corrupted("The JSONB has an invalid unicode escape.", at: codingPath())
                }
                // A high surrogate followed by an escaped low surrogate is one character beyond U+FFFF.
                if (0xD800...0xDBFF).contains(code), end - index >= 6, bytes[index] == UInt8(ascii: "\\"), bytes[index + 1] == UInt8(ascii: "u") {
                    let mark: Int = index
                    index += 2
                    if let low: UInt32 = hex(4), (0xDC00...0xDFFF).contains(low) {
                        code = 0x10000 + (code - 0xD800) << 10 + (low - 0xDC00)
                    } else {
                        index = mark
                    }
                }
                UTF8.encode(Unicode.Scalar(code) ?? "\u{FFFD}") { (unit: UInt8) -> Void in result.append(unit) }
            // JSON5 line continuations: a backslash before a line break removes both.
            case 0x0A:
                break
            case 0x0D:
                if index < end, bytes[index] == 0x0A { index += 1 }
            case 0xE2 where end - index >= 2 && bytes[index] == 0x80 && (bytes[index + 1] == 0xA8 || bytes[index + 1] == 0xA9):
                index += 2
            default:
                throw corrupted("The JSONB has an invalid escape.", at: codingPath())
            }
        }
        return result
    }

    // MARK: Values

    /// Reads any value. Common types are matched by metatype identity (a pointer comparison, as values often
    /// arrive generically) and read directly; anything else decodes itself through this decoder.
    func read<T: Decodable>(_ type: T.Type, from element: JSONBElement, at codingPath: @autoclosure () -> [any CodingKey]) throws -> T {
        switch ObjectIdentifier(type) {
        case ObjectIdentifier(String.self): return try string(element, at: codingPath()) as! T
        case ObjectIdentifier(Bool.self): return try bool(element, at: codingPath()) as! T
        case ObjectIdentifier(Int.self): return try integer(element, at: codingPath()) as Int as! T
        case ObjectIdentifier(Int8.self): return try integer(element, at: codingPath()) as Int8 as! T
        case ObjectIdentifier(Int16.self): return try integer(element, at: codingPath()) as Int16 as! T
        case ObjectIdentifier(Int32.self): return try integer(element, at: codingPath()) as Int32 as! T
        case ObjectIdentifier(Int64.self): return try integer(element, at: codingPath()) as Int64 as! T
        case ObjectIdentifier(UInt.self): return try integer(element, at: codingPath()) as UInt as! T
        case ObjectIdentifier(UInt8.self): return try integer(element, at: codingPath()) as UInt8 as! T
        case ObjectIdentifier(UInt16.self): return try integer(element, at: codingPath()) as UInt16 as! T
        case ObjectIdentifier(UInt32.self): return try integer(element, at: codingPath()) as UInt32 as! T
        case ObjectIdentifier(UInt64.self): return try integer(element, at: codingPath()) as UInt64 as! T
        case ObjectIdentifier(Int128.self): return try integer(element, at: codingPath()) as Int128 as! T
        case ObjectIdentifier(UInt128.self): return try integer(element, at: codingPath()) as UInt128 as! T
        case ObjectIdentifier(Double.self): return try float(element, at: codingPath()) as Double as! T
        case ObjectIdentifier(Float.self): return try float(element, at: codingPath()) as Float as! T
        // JSONDecoder's defaults: seconds since 2001, base64, a URL string.
        case ObjectIdentifier(Date.self):
            return try Date(timeIntervalSinceReferenceDate: float(element, at: codingPath())) as! T
        case ObjectIdentifier(Data.self):
            guard let data: Data = try Data(base64Encoded: string(element, at: codingPath())) else {
                throw corrupted("Encountered Data is not valid Base64.", at: codingPath())
            }
            return data as! T
        case ObjectIdentifier(URL.self):
            guard let url: URL = try URL(string: string(element, at: codingPath())) else {
                throw corrupted("Invalid URL string.", at: codingPath())
            }
            return url as! T
        case ObjectIdentifier(Decimal.self):
            guard (ElementType.int...ElementType.float5).contains(element.type) else {
                throw mismatch(Decimal.self, element, at: codingPath())
            }
            // Every digit, read from the number's text rather than through Double.
            guard let decimal: Decimal = Decimal(string: String(decoding: UnsafeBufferPointer(rebasing: bytes[element.payload]), as: UTF8.self)) else {
                throw corrupted("The JSONB has a number Decimal cannot represent.", at: codingPath())
            }
            return decimal as! T
        case ObjectIdentifier(JSONRepresentation.self): return try representation(element, at: codingPath()) as! T
        default:
            let savedElement: JSONBElement = self.element
            let savedPath: [any CodingKey] = self.codingPath
            self.element = element
            self.codingPath = codingPath()
            defer {
                self.element = savedElement
                self.codingPath = savedPath
            }
            return try T(from: self)
        }
    }

    /// Reads any value as a `JSONRepresentation`, walking the JSONB directly. It reads what
    /// `JSONRepresentation.init(from:)` reads, number spelling included, as merges compare numbers by their text:
    /// a whole number that fits `Int64` or `UInt64` is written as one, and a fraction already in `Double`'s own spelling is
    /// kept.
    /// Any other number, such as `1e2`, `2.50` or a JSON5 form, is rare, and reads through `init(from:)` itself.
    ///
    /// `init(from:)` alone costs about 100 times as much: it finds each value's kind by trying containers and types
    /// in turn, and every wrong try throws.
    func representation(_ element: JSONBElement, at codingPath: @autoclosure () -> [any CodingKey]) throws -> JSONRepresentation {
        switch element.type {
        case ElementType.null:
            return .null
        case ElementType.true:
            return .bool(true)
        case ElementType.false:
            return .bool(false)
        case ElementType.int, ElementType.float:
            // Up to 15 bytes, the usual case, makes a String without allocating.
            let text: String = String(decoding: UnsafeBufferPointer(rebasing: bytes[element.payload]), as: UTF8.self)
            if let value: Int64 = Int64(text) { return .number(String(value)) }
            if let value: UInt64 = UInt64(text) { return .number(String(value)) }
            // A fraction never ends in `.0`, so its `description` is the text `JSONEncoder` writes.
            if let value: Double = Double(text), value.isFinite, value.rounded(.towardZero) != value, value.description == text {
                return .number(text)
            }
        case ElementType.text...ElementType.textRaw:
            return .string(try string(element, at: codingPath()))
        case ElementType.array:
            var elements: [JSONRepresentation] = []
            var offset: Int = element.payload.lowerBound
            while offset < element.payload.upperBound {
                let index: Int = elements.count
                let item: JSONBElement = try self.element(at: offset, end: element.payload.upperBound, codingPath: codingPath() + [JSONBIndexKey(intValue: index)])
                elements.append(try representation(item, at: codingPath() + [JSONBIndexKey(intValue: index)]))
                offset = item.payload.upperBound
            }
            return .array(elements)
        case ElementType.object:
            var object: JSONRepresentation.Object = []
            var offset: Int = element.payload.lowerBound
            while offset < element.payload.upperBound {
                let key: JSONBElement = try self.element(at: offset, end: element.payload.upperBound, codingPath: codingPath())
                let name: String = try string(key, at: codingPath())
                let value: JSONBElement = try self.element(at: key.payload.upperBound, end: element.payload.upperBound, codingPath: codingPath() + [JSONRepresentation.Path.Segment.key(name)])
                object.append((key: name, value: try representation(value, at: codingPath() + [JSONRepresentation.Path.Segment.key(name)])))
                offset = value.payload.upperBound
            }
            return .object(object)
        default:
            break
        }
        // Any other number, as `init(from:)` reads it from this element.
        let savedElement: JSONBElement = self.element
        let savedPath: [any CodingKey] = self.codingPath
        self.element = element
        self.codingPath = codingPath()
        defer {
            self.element = savedElement
            self.codingPath = savedPath
        }
        return try JSONRepresentation(from: self)
    }

    // MARK: Decoder

    func container<Key: CodingKey>(keyedBy type: Key.Type) throws -> KeyedDecodingContainer<Key> {
        guard element.type == ElementType.object else {
            throw mismatch([String: Any].self, element, at: codingPath)
        }
        return KeyedDecodingContainer(JSONBKeyedContainer<Key>(decoding: self, object: element.payload, codingPath: codingPath))
    }

    func unkeyedContainer() throws -> any UnkeyedDecodingContainer {
        guard element.type == ElementType.array else {
            throw mismatch([Any].self, element, at: codingPath)
        }
        return JSONBUnkeyedContainer(decoding: self, array: element.payload, codingPath: codingPath)
    }

    func singleValueContainer() throws -> any SingleValueDecodingContainer {
        self
    }

    // MARK: SingleValueDecodingContainer

    func decodeNil() -> Bool { element.type == ElementType.null }
    func decode(_ type: Bool.Type) throws -> Bool { try read(type, from: element, at: codingPath) }
    func decode(_ type: String.Type) throws -> String { try read(type, from: element, at: codingPath) }
    func decode(_ type: Double.Type) throws -> Double { try read(type, from: element, at: codingPath) }
    func decode(_ type: Float.Type) throws -> Float { try read(type, from: element, at: codingPath) }
    func decode(_ type: Int.Type) throws -> Int { try read(type, from: element, at: codingPath) }
    func decode(_ type: Int8.Type) throws -> Int8 { try read(type, from: element, at: codingPath) }
    func decode(_ type: Int16.Type) throws -> Int16 { try read(type, from: element, at: codingPath) }
    func decode(_ type: Int32.Type) throws -> Int32 { try read(type, from: element, at: codingPath) }
    func decode(_ type: Int64.Type) throws -> Int64 { try read(type, from: element, at: codingPath) }
    func decode(_ type: UInt.Type) throws -> UInt { try read(type, from: element, at: codingPath) }
    func decode(_ type: UInt8.Type) throws -> UInt8 { try read(type, from: element, at: codingPath) }
    func decode(_ type: UInt16.Type) throws -> UInt16 { try read(type, from: element, at: codingPath) }
    func decode(_ type: UInt32.Type) throws -> UInt32 { try read(type, from: element, at: codingPath) }
    func decode(_ type: UInt64.Type) throws -> UInt64 { try read(type, from: element, at: codingPath) }
    func decode(_ type: Int128.Type) throws -> Int128 { try read(type, from: element, at: codingPath) }
    func decode(_ type: UInt128.Type) throws -> UInt128 { try read(type, from: element, at: codingPath) }
    func decode<T: Decodable>(_ type: T.Type) throws -> T { try read(type, from: element, at: codingPath) }
}

/// An object, searched for each key as it is asked for.
///
/// A class, as lookups move the search's starting point and the protocol's methods do not mutate.
private final class JSONBKeyedContainer<Key: CodingKey>: KeyedDecodingContainerProtocol {
    let decoding: JSONBDecoding
    let object: Range<Int>
    let codingPath: [any CodingKey]
    /// The offset of the entry matched last, where the next search starts.
    private var cursor: Int

    init(decoding: JSONBDecoding, object: Range<Int>, codingPath: [any CodingKey]) {
        self.decoding = decoding
        self.object = object
        self.codingPath = codingPath
        self.cursor = object.lowerBound
        guard decoding.counts else { return }
        // Every entry, so a key the type never asks for shows as unread. A corrupt entry stops the count; reading
        // it reports the corruption.
        var offset: Int = object.lowerBound
        while offset < object.upperBound,
              let key: JSONBElement = try? decoding.element(at: offset, end: object.upperBound, codingPath: codingPath),
              let value: JSONBElement = try? decoding.element(at: key.payload.upperBound, end: object.upperBound, codingPath: codingPath) {
            decoding.entries.insert(offset)
            offset = value.payload.upperBound
        }
    }

    /// The value for `name`, or nil when the object has no such key. The search starts at the entry matched last
    /// and wraps around once.
    private func find(_ name: String) throws -> JSONBElement? {
        guard !object.isEmpty else { return nil }
        var name: String = name
        return try name.withUTF8 { (utf8: UnsafeBufferPointer<UInt8>) -> JSONBElement? in
            var offset: Int = cursor
            repeat {
                let key: JSONBElement = try decoding.element(at: offset, end: object.upperBound, codingPath: codingPath)
                let value: JSONBElement = try decoding.element(at: key.payload.upperBound, end: object.upperBound, codingPath: codingPath)
                if try decoding.text(key, equals: utf8, at: codingPath) {
                    cursor = offset
                    if decoding.counts { decoding.reads.insert(offset) }
                    return value
                }
                offset = value.payload.upperBound
                if offset == object.upperBound { offset = object.lowerBound }
            } while offset != cursor
            return nil
        }
    }

    /// The value for `key`, which must be present.
    private func value(for key: Key) throws -> JSONBElement {
        guard let value: JSONBElement = try find(key.stringValue) else {
            throw DecodingError.keyNotFound(key, .init(codingPath: codingPath, debugDescription: "No value associated with key \(key.stringValue)."))
        }
        return value
    }

    /// Every overload reads through the decoder's `read`, which the compiler specializes for each type.
    private func read<T: Decodable>(_ type: T.Type, forKey key: Key) throws -> T {
        try decoding.read(type, from: value(for: key), at: codingPath + [key])
    }

    var allKeys: [Key] {
        var keys: [Key] = []
        var offset: Int = object.lowerBound
        while offset < object.upperBound,
              let key: JSONBElement = try? decoding.element(at: offset, end: object.upperBound, codingPath: codingPath),
              let value: JSONBElement = try? decoding.element(at: key.payload.upperBound, end: object.upperBound, codingPath: codingPath),
              let name: String = try? decoding.string(key, at: codingPath) {
            if let key: Key = Key(stringValue: name) { keys.append(key) }
            offset = value.payload.upperBound
        }
        return keys
    }

    func contains(_ key: Key) -> Bool {
        (try? find(key.stringValue)) != nil
    }

    func decodeNil(forKey key: Key) throws -> Bool { try value(for: key).type == ElementType.null }
    func decode(_ type: Bool.Type, forKey key: Key) throws -> Bool { try read(type, forKey: key) }
    func decode(_ type: String.Type, forKey key: Key) throws -> String { try read(type, forKey: key) }
    func decode(_ type: Double.Type, forKey key: Key) throws -> Double { try read(type, forKey: key) }
    func decode(_ type: Float.Type, forKey key: Key) throws -> Float { try read(type, forKey: key) }
    func decode(_ type: Int.Type, forKey key: Key) throws -> Int { try read(type, forKey: key) }
    func decode(_ type: Int8.Type, forKey key: Key) throws -> Int8 { try read(type, forKey: key) }
    func decode(_ type: Int16.Type, forKey key: Key) throws -> Int16 { try read(type, forKey: key) }
    func decode(_ type: Int32.Type, forKey key: Key) throws -> Int32 { try read(type, forKey: key) }
    func decode(_ type: Int64.Type, forKey key: Key) throws -> Int64 { try read(type, forKey: key) }
    func decode(_ type: UInt.Type, forKey key: Key) throws -> UInt { try read(type, forKey: key) }
    func decode(_ type: UInt8.Type, forKey key: Key) throws -> UInt8 { try read(type, forKey: key) }
    func decode(_ type: UInt16.Type, forKey key: Key) throws -> UInt16 { try read(type, forKey: key) }
    func decode(_ type: UInt32.Type, forKey key: Key) throws -> UInt32 { try read(type, forKey: key) }
    func decode(_ type: UInt64.Type, forKey key: Key) throws -> UInt64 { try read(type, forKey: key) }
    func decode(_ type: Int128.Type, forKey key: Key) throws -> Int128 { try read(type, forKey: key) }
    func decode(_ type: UInt128.Type, forKey key: Key) throws -> UInt128 { try read(type, forKey: key) }
    func decode<T: Decodable>(_ type: T.Type, forKey key: Key) throws -> T { try read(type, forKey: key) }

    func nestedContainer<NestedKey: CodingKey>(keyedBy type: NestedKey.Type, forKey key: Key) throws -> KeyedDecodingContainer<NestedKey> {
        let element: JSONBElement = try value(for: key)
        guard element.type == ElementType.object else {
            throw decoding.mismatch([String: Any].self, element, at: codingPath + [key])
        }
        return KeyedDecodingContainer(JSONBKeyedContainer<NestedKey>(decoding: decoding, object: element.payload, codingPath: codingPath + [key]))
    }

    func nestedUnkeyedContainer(forKey key: Key) throws -> any UnkeyedDecodingContainer {
        let element: JSONBElement = try value(for: key)
        guard element.type == ElementType.array else {
            throw decoding.mismatch([Any].self, element, at: codingPath + [key])
        }
        return JSONBUnkeyedContainer(decoding: decoding, array: element.payload, codingPath: codingPath + [key])
    }

    /// A decoder for the `"super"` entry, or for null when there is none, as with `JSONDecoder`.
    func superDecoder() throws -> any Decoder {
        JSONBDecoding(bytes: decoding.bytes, element: try find("super") ?? JSONBDecoding.null, codingPath: codingPath)
    }

    func superDecoder(forKey key: Key) throws -> any Decoder {
        JSONBDecoding(bytes: decoding.bytes, element: try find(key.stringValue) ?? JSONBDecoding.null, codingPath: codingPath + [key])
    }
}

/// An array, read element by element. As with `JSONDecoder`, `currentIndex` moves on only when an element
/// decodes, so a failed attempt can be retried as another type.
private struct JSONBUnkeyedContainer: UnkeyedDecodingContainer {
    let decoding: JSONBDecoding
    let array: Range<Int>
    let codingPath: [any CodingKey]
    private(set) var currentIndex: Int = 0
    /// The offset of the element at `currentIndex`.
    private var offset: Int

    init(decoding: JSONBDecoding, array: Range<Int>, codingPath: [any CodingKey]) {
        self.decoding = decoding
        self.array = array
        self.codingPath = codingPath
        self.offset = array.lowerBound
    }

    var count: Int? {
        var count: Int = 0
        var offset: Int = array.lowerBound
        while offset < array.upperBound {
            guard let element: JSONBElement = try? decoding.element(at: offset, end: array.upperBound, codingPath: codingPath) else { return nil }
            offset = element.payload.upperBound
            count += 1
        }
        return count
    }

    var isAtEnd: Bool { offset >= array.upperBound }

    /// The path of the element at `currentIndex`, for errors and nested values.
    private var path: [any CodingKey] { codingPath + [JSONBIndexKey(intValue: currentIndex)] }

    /// The element at `currentIndex`, without moving past it.
    private func peek<T>(_ type: T.Type) throws -> JSONBElement {
        guard !isAtEnd else {
            throw DecodingError.valueNotFound(type, .init(codingPath: path, debugDescription: "Unkeyed container is at end."))
        }
        return try decoding.element(at: offset, end: array.upperBound, codingPath: path)
    }

    private mutating func advance(past element: JSONBElement) {
        offset = element.payload.upperBound
        currentIndex += 1
    }

    /// Every overload reads through the decoder's `read`, which the compiler specializes for each type.
    private mutating func next<T: Decodable>(_ type: T.Type) throws -> T {
        let element: JSONBElement = try peek(type)
        let value: T = try decoding.read(type, from: element, at: path)
        if decoding.identities != nil, let item: any Identifiable = value as? any Identifiable {
            // Opened, as only a concrete `Identifiable` names its `ID`.
            func identity<I: Identifiable>(_ item: I) -> AnyHashable { AnyHashable(item.id) }
            decoding.identities?[offset] = identity(item)
        }
        advance(past: element)
        return value
    }

    mutating func decodeNil() throws -> Bool {
        let element: JSONBElement = try peek(Any?.self)
        guard element.type == ElementType.null else { return false }
        advance(past: element)
        return true
    }

    mutating func decode(_ type: Bool.Type) throws -> Bool { try next(type) }
    mutating func decode(_ type: String.Type) throws -> String { try next(type) }
    mutating func decode(_ type: Double.Type) throws -> Double { try next(type) }
    mutating func decode(_ type: Float.Type) throws -> Float { try next(type) }
    mutating func decode(_ type: Int.Type) throws -> Int { try next(type) }
    mutating func decode(_ type: Int8.Type) throws -> Int8 { try next(type) }
    mutating func decode(_ type: Int16.Type) throws -> Int16 { try next(type) }
    mutating func decode(_ type: Int32.Type) throws -> Int32 { try next(type) }
    mutating func decode(_ type: Int64.Type) throws -> Int64 { try next(type) }
    mutating func decode(_ type: UInt.Type) throws -> UInt { try next(type) }
    mutating func decode(_ type: UInt8.Type) throws -> UInt8 { try next(type) }
    mutating func decode(_ type: UInt16.Type) throws -> UInt16 { try next(type) }
    mutating func decode(_ type: UInt32.Type) throws -> UInt32 { try next(type) }
    mutating func decode(_ type: UInt64.Type) throws -> UInt64 { try next(type) }
    mutating func decode(_ type: Int128.Type) throws -> Int128 { try next(type) }
    mutating func decode(_ type: UInt128.Type) throws -> UInt128 { try next(type) }
    mutating func decode<T: Decodable>(_ type: T.Type) throws -> T { try next(type) }

    mutating func nestedContainer<NestedKey: CodingKey>(keyedBy type: NestedKey.Type) throws -> KeyedDecodingContainer<NestedKey> {
        let element: JSONBElement = try peek([String: Any].self)
        guard element.type == ElementType.object else {
            throw decoding.mismatch([String: Any].self, element, at: path)
        }
        let container: JSONBKeyedContainer<NestedKey> = JSONBKeyedContainer<NestedKey>(decoding: decoding, object: element.payload, codingPath: path)
        advance(past: element)
        return KeyedDecodingContainer(container)
    }

    mutating func nestedUnkeyedContainer() throws -> any UnkeyedDecodingContainer {
        let element: JSONBElement = try peek([Any].self)
        guard element.type == ElementType.array else {
            throw decoding.mismatch([Any].self, element, at: path)
        }
        let container: JSONBUnkeyedContainer = JSONBUnkeyedContainer(decoding: decoding, array: element.payload, codingPath: path)
        advance(past: element)
        return container
    }

    mutating func superDecoder() throws -> any Decoder {
        let element: JSONBElement = try peek((any Decoder).self)
        let decoder: JSONBDecoding = JSONBDecoding(bytes: decoding.bytes, element: element, codingPath: path)
        advance(past: element)
        return decoder
    }
}
