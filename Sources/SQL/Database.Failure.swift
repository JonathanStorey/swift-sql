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
        /// A unique property's value is already held by another row of the same type.
        case uniqueValueTaken

        // MARK: Reading the stored value

        /// A newer version of the app wrote the row, so this one does not know its schema.
        case unknownSchema
        /// The schema is known, but the value does not decode as the current type.
        case schemaMismatch
        /// swift-versioning could not migrate the value from an older schema.
        case migrationFailed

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
