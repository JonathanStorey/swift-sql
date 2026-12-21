public import Foundation
public import Versioning

/// A file stored beside a value rather than inside its JSON, read as `Data`, or as your own type holding `Data`, and
/// located by its URL.
///
/// ```swift
/// struct Drawing: RawRepresentable, Mergeable {
///     var rawValue: Data
///     func merging(with theirs: Drawing, from base: Drawing) throws(MergeConflict) -> Drawing { ... }
/// }
///
/// struct Note: Codable {
///     @Asset var attachment: Data? = nil
///     @Asset var drawing: Drawing? = nil
/// }
///
/// note.attachment = bytes           // writes a temporary file
/// note.$attachment = fileURL        // points at a file you own
/// ```
///
/// The file's URL is the stored value and the projected value. Reading the wrapped value maps the file into memory,
/// so the bytes are paged in only as they are used, and a missing or unreadable file reads as `nil`. Setting the
/// wrapped value writes the bytes to a file in the temporary directory named for them, `<checksum>.asset`, and points
/// at it, and a failed write leaves the asset `nil`. Saving copies the file into the database's own folder.
///
/// It encodes the URL, not the bytes, so encoding and decoding never touch the disk, and its schema carries
/// `"x-asset": true` so a server can send the file itself. Equality compares URLs, so the same bytes in two files are
/// not equal. A `nil` asset is left out of a keyed container, and a missing key decodes as `nil`.
@propertyWrapper
public struct Asset<Value>: Hashable, Sendable, JSONAnnotatable {
    /// The file holding the asset's bytes.
    public var projectedValue: URL?

    public init(wrappedValue: Data? = nil) where Value == Data {
        projectedValue = wrappedValue.flatMap { try? $0.writtenToTemporaryFile() }
    }

    public init(wrappedValue: Value? = nil) where Value: RawRepresentable, Value.RawValue == Data {
        projectedValue = wrappedValue.flatMap { try? $0.rawValue.writtenToTemporaryFile() }
    }

    public var wrappedValue: Value? {
        get { bytes.flatMap(Self.value(from:)) }
        set { projectedValue = newValue.flatMap(Self.bytes(of:)).flatMap { try? $0.writtenToTemporaryFile() } }
    }

    public static var annotations: Set<JSONAnnotation> { [.keyword("asset")] }
}

extension Asset {
    /// An asset pointing at `file`.
    init(file: URL?) {
        projectedValue = file
    }

    /// The file's bytes, mapped into memory, or `nil` when there is no readable file.
    var bytes: Data? {
        guard let projectedValue, projectedValue.isFileURL else { return nil }
        return try? Data(contentsOf: projectedValue, options: .alwaysMapped)
    }

    /// `data` as the value: the bytes themselves, or the `RawRepresentable` holding them.
    ///
    /// Decoding builds an asset without knowing which initializer made it, so the value type is checked here, at run
    /// time.
    static func value(from data: Data) -> Value? {
        if let value = data as? Value { return value }
        guard let type = Value.self as? any RawRepresentable.Type else { return nil }
        return type.value(fromRawValue: data) as? Value
    }

    /// The bytes of `value`: the value itself, or its raw value.
    static func bytes(of value: Value) -> Data? {
        if let data = value as? Data { return data }
        return (value as? any RawRepresentable)?.rawValue as? Data
    }
}

private extension RawRepresentable {
    /// A value from `rawValue`, when it is this type's raw value and a valid one.
    static func value(fromRawValue rawValue: Any) -> Self? {
        (rawValue as? RawValue).flatMap(Self.init(rawValue:))
    }
}

extension Asset: Codable {
    /// The file's URL, or, from a database's row, a name in its ``Database/assetsDirectory`` resolved to the file
    /// there. Decoded as a `URL`, so the schema gives the field the `uri-reference` format.
    public init(from decoder: any Decoder) throws {
        let container: any SingleValueDecodingContainer = try decoder.singleValueContainer()
        projectedValue = container.decodeNil() ? nil : try container.decode(URL.self)
        if let directory: URL = (decoder as? JSONBDecoding)?.assetsDirectory,
           let name: String = projectedValue?.relativeString, name.isAssetName {
            projectedValue = directory.appending(path: name)
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container: any SingleValueEncodingContainer = encoder.singleValueContainer()
        if let projectedValue {
            try container.encode(projectedValue)
        } else {
            try container.encodeNil()
        }
    }
}

extension Asset: Mergeable {
    /// The side that changed the file. Two files with the same bytes are the same asset, so both sides saving the same
    /// bytes does not conflict.
    ///
    /// When both sides changed it, a `Mergeable` value merges by its own rule: the bytes of all three files are read
    /// as values, merged, and written to a new file. Any other two different files conflict.
    public func merging(with theirs: Asset, from base: Asset) throws(MergeConflict) -> Asset {
        if theirs.holdsSameBytes(as: base) || holdsSameBytes(as: theirs) { return self }
        if holdsSameBytes(as: base) { return theirs }
        guard let ours = bytes.flatMap(Self.value(from:)) as? any Mergeable,
              let theirs = theirs.bytes.flatMap(Self.value(from:)),
              let base = base.bytes.flatMap(Self.value(from:)),
              let merged = try ours.merged(with: theirs, from: base) as? Value,
              let data = Self.bytes(of: merged),
              let file = try? data.writtenToTemporaryFile()
        else { throw MergeConflict() }
        return Asset(file: file)
    }

    /// This asset, when both hold the same bytes.
    public func merging(with theirs: Asset) throws(MergeConflict) -> Asset {
        guard holdsSameBytes(as: theirs) else { throw MergeConflict() }
        return self
    }
}

private extension Mergeable {
    /// This value merged with `theirs` from `base`, which must be values of this type, generic so an existential
    /// `Mergeable` opens here.
    func merged(with theirs: Any, from base: Any) throws(MergeConflict) -> Self {
        guard let theirs = theirs as? Self, let base = base as? Self else { throw MergeConflict() }
        return try merging(with: theirs, from: base)
    }
}

private extension Asset {
    /// Whether both point at the same file, or at files with the same bytes.
    ///
    /// Two files named `<checksum>.asset`, as the database and the wrapped value's setter name them, compare by name
    /// alone: no file is read, and a server version whose file has not arrived yet still compares.
    func holdsSameBytes(as other: Asset) -> Bool {
        if projectedValue == other.projectedValue { return true }
        guard let url: URL = projectedValue, let otherURL: URL = other.projectedValue else { return false }
        let name: String = url.lastPathComponent
        let otherName: String = otherURL.lastPathComponent
        if name.isAssetName, otherName.isAssetName { return name == otherName }
        guard let bytes else { return false }
        return bytes == other.bytes
    }
}

// Synthesized `Codable` calls these instead of the generic methods, so a `nil` asset behaves like an optional property.
extension KeyedDecodingContainer {
    @_documentation(visibility: internal)
    public func decode<Value>(_ type: Asset<Value>.Type, forKey key: Key) throws -> Asset<Value> {
        try decodeIfPresent(type, forKey: key) ?? Asset(file: nil)
    }
}

extension KeyedEncodingContainer {
    @_documentation(visibility: internal)
    public mutating func encode<Value>(_ value: Asset<Value>, forKey key: Key) throws {
        guard value.projectedValue != nil else { return }
        try encodeIfPresent(Optional(value), forKey: key)
    }
}

extension Data {
    /// A file in the temporary directory holding these bytes, named for them as the database names its own, so the
    /// same bytes set twice share one file.
    func writtenToTemporaryFile() throws -> URL {
        let url: URL = URL.temporaryDirectory.appending(path: assetName)
        if !FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) {
            try write(to: url, options: .atomic)
        }
        return url
    }
}
