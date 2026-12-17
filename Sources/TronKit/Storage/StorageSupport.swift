import Foundation
import GRDB
import HsToolKit

enum StorageError: Error {
    case invalidRow(column: String)
}

/// A `DatabaseError` reduced to the result code and SQLite's message: no SQL or arguments
struct DatabaseFailure: LocalizedError, CustomStringConvertible {
    let code: Int32
    let message: String

    init?(error: Error) {
        guard let error = error as? DatabaseError else {
            return nil
        }

        code = error.extendedResultCode.rawValue
        message = error.message ?? ""
    }

    var description: String {
        "SQLite error \(code): \(message)"
    }

    var errorDescription: String? {
        description
    }

    /// Runs `block`, replacing a database error thrown from it
    static func wrapping<T>(_ block: () throws -> T) throws -> T {
        do {
            return try block()
        } catch {
            throw DatabaseFailure(error: error) ?? error
        }
    }
}

extension DatabasePool {
    static func tronKitPool(path: String) throws -> DatabasePool {
        var configuration = Configuration()
        configuration.busyMode = .timeout(1)
        // The timeout does not apply when a deferred transaction upgrades from read to write
        configuration.defaultTransactionKind = .immediate
        return try DatabasePool(path: path, configuration: configuration)
    }
}

extension Row {
    /// Throws when the column is missing, NULL or not convertible, where the `row[...]` subscript traps
    func required<T: DatabaseValueConvertible>(_ column: some ColumnExpression) throws -> T {
        guard let value: T = try optional(column) else {
            throw StorageError.invalidRow(column: column.name)
        }

        return value
    }

    /// `nil` when the column is missing or NULL; throws when the value is not convertible
    func optional<T: DatabaseValueConvertible>(_ column: some ColumnExpression) throws -> T? {
        guard hasColumn(column.name) else {
            return nil
        }

        let databaseValue: DatabaseValue = self[column.name]

        guard !databaseValue.isNull else {
            return nil
        }

        guard let value = T.fromDatabaseValue(databaseValue) else {
            throw StorageError.invalidRow(column: column.name)
        }

        return value
    }
}

extension Logger {
    private static let storageErrorQueue = DispatchQueue(label: "io.horizontalsystems.tron-kit.storage-error", qos: .utility)

    /// Logs only the result code and SQLite's message: no SQL, arguments or row contents
    func storageError(_ error: Error, context: String) {
        let text = DatabaseFailure(error: error)?.description ?? String(describing: type(of: error))

        // `Logger` creates its date formatter lazily and without a lock, and storage errors come from several threads
        Self.storageErrorQueue.async {
            self.error(text, context: ["TronKit", context], save: true)
        }
    }
}
