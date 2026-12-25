import SwiftUI

/// What people agreed to do, across every meeting, in place of the reader.
/// Ticking an item is remembered in that meeting's user.json; summaries are never edited.
struct ActionItemsView: View {
    let library: MeetingLibrary
    @State private var mineOnly = false
    @State private var showDone = false

    private var groups: [(meeting: LocalMeeting, items: [ActionItem])] {
        var result = [(meeting: LocalMeeting, items: [ActionItem])]()
        for item in library.actionItems where (showDone || !item.done) && (!mineOnly || item.mine) {
            if result.last?.meeting.id.lastPathComponent == item.folder {
                result[result.count - 1].items.append(item)
            } else if let meeting = library.meeting(inFolder: item.folder) {
                result.append((meeting, [item]))
            }
        }
        return result
    }

    var body: some View {
        let shown = groups
        return GeometryReader { geometry in
            let inset = max(26, min(64, (geometry.size.width - 540) / 4))
            VStack(alignment: .leading, spacing: 0) {
                heading.padding(.top, geometry.size.height < 620 ? 10 : 27)
                Divider().padding(.top, 18)
                if shown.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "checkmark.circle").font(.title).foregroundStyle(Color.sage)
                        Text(mineOnly ? "Nothing open for you" : "Nothing open").fontWeight(.medium)
                        Text("Action items from your meeting summaries appear here.")
                            .font(.system(size: 13)).foregroundStyle(Color.muted)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(shown, id: \.meeting.id) { group in
                                section(group.meeting, group.items)
                            }
                        }.padding(.top, 8).padding(.bottom, 50)
                    }
                }
            }
            .padding(.horizontal, inset)
            .frame(maxWidth: 822, maxHeight: .infinity, alignment: .topLeading)
            .frame(maxWidth: .infinity)
        }
    }

    private var heading: some View {
        let open = library.actionItems.filter { !$0.done }
        return VStack(alignment: .leading, spacing: 11) {
            Text("ACROSS YOUR MEETINGS").tracking(1.15)
                .font(.system(size: 11, weight: .semibold)).foregroundStyle(Color.rust)
            Text("Action items")
                .font(.system(size: 37, weight: .semibold, design: .serif))
                .accessibilityAddTraits(.isHeader)
            HStack(spacing: 17) {
                Text(open.count == 1 ? "1 open" : "\(open.count) open")
                if open.contains(where: \.mine) {
                    Text("\(open.filter(\.mine).count) yours")
                }
                Spacer(minLength: 0)
                if library.actionItems.contains(where: \.mine) {
                    Toggle("Only mine", isOn: $mineOnly).toggleStyle(.checkbox)
                }
                Toggle("Show completed", isOn: $showDone).toggleStyle(.checkbox)
            }.font(.system(size: 13)).foregroundStyle(Color.muted).lineLimit(1)
        }
    }

    private func section(_ meeting: LocalMeeting, _ items: [ActionItem]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Button { library.select(meeting.id) } label: {
                HStack(spacing: 8) {
                    Text(meeting.title).font(.system(size: 15, weight: .semibold)).lineLimit(1)
                    Text(meeting.when(dated: true)).font(.system(size: 12)).foregroundStyle(Color.muted).lineLimit(1)
                    Image(systemName: "chevron.right").font(.caption2).foregroundStyle(Color.muted).accessibilityHidden(true)
                }.contentShape(Rectangle())
            }
            .buttonStyle(.plain).pointingHand().help("Open this meeting")
            .padding(.top, 18).padding(.bottom, 4)
            .accessibilityAddTraits(.isHeader)
            ForEach(items) { item in
                Toggle(isOn: Binding(get: { item.done }, set: { library.setDone(item, $0) })) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.text).strikethrough(item.done)
                            .foregroundStyle(item.done ? Color.muted : Color.type)
                            .fixedSize(horizontal: false, vertical: true)
                        if let note = Self.note(item) {
                            Text(note).font(.system(size: 12)).foregroundStyle(item.mine && !item.done ? Color.rust : Color.muted)
                        }
                    }.padding(.leading, 4)
                }
                .toggleStyle(.checkbox).font(.system(size: 14)).padding(.vertical, 5)
                .disabled(library.readOnly)
            }
        }
    }

    /// Who took it and by when, when the summary said.
    static func note(_ item: ActionItem) -> String? {
        let parts = [item.owner, item.due.map { "due \($0)" }].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}
