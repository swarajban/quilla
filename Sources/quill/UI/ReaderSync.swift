import SwiftUI

/// Whether this meeting has reached the user's own library server, in the
/// reader header. Shown only for meetings that were enrolled in sync; it
/// reads the receipt the sync worker leaves in the folder and changes nothing.
struct ReaderSync: View {
    enum Status: Equatable, Sendable {
        case synced
        case pending
        case waiting(String)

        var detail: String {
            switch self {
            case .synced: "In your Quilla library"
            case .pending: "This meeting hasn’t synced to your Quilla library yet."
            case .waiting(let reason): "\(reason). The meeting is safe on this Mac."
            }
        }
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
            if let status {
                Group {
                    switch status {
                    case .synced:
                        Image(systemName: "checkmark.icloud")
                    case .pending:
                        Label("Sync pending", systemImage: "arrow.triangle.2.circlepath.icloud")
                    case .waiting:
                        Label("Not synced", systemImage: "exclamationmark.icloud").foregroundStyle(Color.rust)
                    }
                }
                .help(Text(verbatim: status.detail)).accessibilityLabel(Text(verbatim: status.detail))
            } else {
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
