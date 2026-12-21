extension Database {
    /// Why a row is stuck: a failure that outlives the call that met it, kept on the row so the app can show it
    /// beside that row. Stored by raw value in the row's `failure` column.
    ///
    /// Failures of the database itself, such as a disk error, are not about one row and are thrown as
    /// ``DatabaseError`` instead.
    public enum Failure: String, Error, Sendable {
        // MARK: Commit (draft to disk)

        /// The draft and the disk row both changed the same property, so swift-versioning could not merge them.
        case localMergeConflict

        // MARK: Reading the stored value

        /// The value, merged with the disk's, does not decode as the current type, so saving it would write data the
        /// app cannot read back.
        case schemaMismatch
        /// The stored value is broken whatever the app's type: an object with a key twice, an identified array with
        /// an element id twice, or a reference to a type that encloses nothing. An app update never reads it, so the
        /// app fetches the record again or writes a new value over it.
        case invalidData

        // MARK: Upload (disk to server)

        /// The server's newer version and the local change could not be merged.
        case serverMergeConflict
        /// The row was edited here but deleted on the server.
        case deletedOnServer
        /// The server allows no writes to this record, as in a read-only share.
        case permissionDenied
        /// The server rejected the value's contents.
        case serverValidationFailed
        /// The value exceeds the server's size limit for one record.
        case recordTooLarge
    }
}
