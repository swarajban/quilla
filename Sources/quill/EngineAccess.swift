import Foundation
import Synchronization

/// Whether this process may record, process, mirror or sync at all.
/// `quill run --browse` turns it off once, before anything else starts, and
/// it never comes back on: the library can still be read, and every engine
/// entry point refuses instead of relying on nothing having been wired up.
enum EngineAccess {
    private static let browsing = Atomic(false)
    /// Lets a test put one task tree into browse-only mode.
    @TaskLocal static var scoped: Bool?

    static var browseOnly: Bool { scoped ?? browsing.load(ordering: .relaxed) }

    static func enterBrowseOnly() {
        browsing.store(true, ordering: .relaxed)
    }

    struct BrowseOnly: LocalizedError {
        var errorDescription: String? {
            "Quilla is open for browsing only. Quit and open it normally to record or process meetings."
        }
    }
}
