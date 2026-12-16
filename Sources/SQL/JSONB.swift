/// The JSONB element types (the low four bits of a header), shared by ``JSONBEncoder`` and ``JSONBDecoder``.
///
/// The encoder writes only the canonical types. The decoder also reads the JSON5 and escaped forms that SQLite's
/// own `jsonb()` produces from text.
enum ElementType {
    static let null: UInt8 = 0
    static let `true`: UInt8 = 1
    static let `false`: UInt8 = 2
    /// An integer in canonical JSON form, as ASCII text.
    static let int: UInt8 = 3
    /// A JSON5 integer: hexadecimal, such as `0x1F`.
    static let int5: UInt8 = 4
    /// A floating-point number in canonical JSON form, as ASCII text.
    static let float: UInt8 = 5
    /// A JSON5 floating-point number, such as `.5` or `5.`.
    static let float5: UInt8 = 6
    /// UTF-8 text that needs no escaping in JSON.
    static let text: UInt8 = 7
    /// UTF-8 text holding JSON escapes, such as `\n` or `é`, stored escaped.
    static let textJ: UInt8 = 8
    /// UTF-8 text holding JSON5 escapes, such as `\x41` or `\'`, stored escaped.
    static let text5: UInt8 = 9
    /// UTF-8 text with characters (`"`, `\`, control characters) that SQLite escapes when rendering JSON.
    static let textRaw: UInt8 = 10
    static let array: UInt8 = 11
    static let object: UInt8 = 12
}

/// An array index in a coding path, for errors.
struct JSONBIndexKey: CodingKey {
    let intValue: Int?
    var stringValue: String { "Index \(intValue ?? 0)" }

    init(intValue: Int) { self.intValue = intValue }
    init?(stringValue: String) { nil }
}
