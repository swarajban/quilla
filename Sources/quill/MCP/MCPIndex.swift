import Foundation
import SQLite3

enum MCPIndex {
    static func exclusions(at index: URL?, needles: [String]) -> [String: String] {
        guard let index,
              let term = needles.filter({ $0.count >= 3 && $0.utf8.allSatisfy { (97...122).contains($0) } })
                .max(by: { $0.count < $1.count }),
              let expression = LibraryIndex.expression(term) else { return [:] }
        var database: OpaquePointer?
        defer { sqlite3_close_v2(database) }
        guard sqlite3_open_v2(index.path, &database, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOFOLLOW, nil) == SQLITE_OK else {
            return [:]
        }
        let sql = """
            SELECT folder, stamp FROM meeting
            WHERE (SELECT user_version FROM pragma_user_version) = \(LibraryIndex.schema)
              AND id NOT IN (SELECT rowid / \(LibraryPassage.Kind.span) FROM passage WHERE passage MATCH ?)
            """
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK,
              sqlite3_bind_text(statement, 1, expression, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) == SQLITE_OK
        else { return [:] }
        var result = [String: String]()
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW:
                guard let folder = sqlite3_column_text(statement, 0), let stamp = sqlite3_column_text(statement, 1)
                else { return [:] }
                result[String(cString: folder)] = String(cString: stamp)
            case SQLITE_DONE: return result
            default: return [:]
            }
        }
    }
}
