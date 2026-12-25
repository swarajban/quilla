import SwiftUI

/// Who was invited, in the meeting's header, when the meeting has calendar
/// context. Display only: the names are read from the local sidecar and go
/// nowhere else.
struct ReaderPeople: View {
    let dir: URL
    /// The spacing of the row this sits in, given back while there is nobody to show.
    let spacing: CGFloat
    @State private var people: [String] = []

    /// A short line for the header: the first two names, then how many more.
    nonisolated static func line(_ people: [String]) -> String {
        let shown = people.prefix(2).joined(separator: ", ")
        return people.count > 2 ? "\(shown) +\(people.count - 2)" : shown
    }

    nonisolated static func read(_ dir: URL) async -> [String] {
        MeetingContext.read(in: dir)?.participants ?? []
    }

    var body: some View {
        ZStack {
            if people.isEmpty {
                Color.clear.frame(width: 0, height: 0).padding(.leading, -spacing).accessibilityHidden(true)
            } else {
                Label(Self.line(people), systemImage: "person.2")
                    .help(people.joined(separator: ", "))
                    .accessibilityLabel("Invited: \(people.joined(separator: ", "))")
            }
        }
        .task(id: dir) { people = await Self.read(dir) }
    }
}
