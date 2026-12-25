import SwiftUI

/// Whether this meeting has reached the user's own library server, in the
/// reader header. Shown only for meetings that were enrolled in sync; it
/// reads the receipt the sync worker leaves in the folder and changes nothing.
struct ReaderSync: View {
    enum Status: Equatable, Sendable {
        case synced
        case pending
        /// Waiting to retry, with the worker's short reason.
        case waiting(String)
    }

    let dir: URL
    /// Changes when the meeting's files may have changed, so the receipt is read again.
    let stamp: Int
    let spacing: CGFloat
    @State private var status: Status?

    /// The receipt's state. Missing, unreadable, oversized or unknown receipts and
    /// meetings with nothing to send read as nil, which shows nothing.
    nonisolated static func read(_ dir: URL) -> Status? {
        guard let receipt = MeetingSidecar.object("library-sync.json", in: dir, limit: 65_536) else { return nil }
        switch receipt["state"] as? String {
        case "synced": return .synced
        case "pending":
            let reason = (receipt["failure"] as? String).flatMap(MeetingTitle.clean)
            return reason.map { Status.waiting($0) } ?? .pending
        default: return nil
        }
    }

    var body: some View {
        ZStack {
            switch status {
            case .synced:
                Image(systemName: "checkmark.icloud")
                    .help("In your Quilla library").accessibilityLabel("In your Quilla library")
            case .pending:
                Label("Syncing", systemImage: "arrow.triangle.2.circlepath.icloud")
                    .help("Sending this meeting to your Quilla library")
            case .waiting(let reason):
                Label("Sync waiting", systemImage: "exclamationmark.icloud").foregroundStyle(Color.rust)
                    .help("\(reason). Quilla tries again every five minutes; the meeting is safe on this Mac.")
            case nil:
                Color.clear.frame(width: 0, height: 0).padding(.leading, -spacing).accessibilityHidden(true)
            }
        }
        .task(id: stamp) {
            // While an upload is outstanding the receipt changes without the library hearing of it.
            for _ in 0..<120 {
                let read = await Task.detached { [dir] in Self.read(dir) }.value
                if Task.isCancelled { return }
                status = read
                guard read != nil, read != .synced else { return }
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }
}
