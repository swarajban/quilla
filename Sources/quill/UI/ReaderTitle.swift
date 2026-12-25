import SwiftUI

/// The open meeting's title. It can be renamed in place: the name is the
/// user's own (user.json), the folder and recording are never touched, and
/// clearing it returns to the automatic title.
struct ReaderTitle: View {
    let library: MeetingLibrary
    let meeting: LocalMeeting
    let editable: Bool
    @State private var editing: Bool
    @State private var draft: String
    @State private var hovered = false
    @FocusState private var focused: Bool
    @FocusState private var pencil: Bool

    init(library: MeetingLibrary, meeting: LocalMeeting, editable: Bool, editing: Bool = false) {
        self.library = library
        self.meeting = meeting
        self.editable = editable
        _editing = State(initialValue: editing && editable)
        _draft = State(initialValue: meeting.title)
    }

    /// What saving `draft` should store: nil when nothing changes, else the
    /// new name, which is empty to return to the automatic title.
    static func change(from current: String, to draft: String) -> String? {
        let title = MeetingTitle.clean(draft) ?? ""
        return title == current ? nil : title
    }

    var body: some View {
        if editing {
            VStack(alignment: .leading, spacing: 5) {
                TextField("Meeting title", text: $draft, axis: .vertical)
                    .textFieldStyle(.plain).lineLimit(1...2)
                    .font(.system(size: 37, weight: .semibold, design: .serif))
                    .focused($focused)
                    .onSubmit { finish(saving: true) }
                    .onExitCommand { finish(saving: false) }
                    .onChange(of: focused) { if !focused { finish(saving: true) } }
                    .onChange(of: library.renaming) {
                        if library.renaming == meeting.id { finish(saving: false) }
                    }
                    .onChange(of: draft) {
                        if draft.count > MeetingTitle.limit { draft = String(draft.prefix(MeetingTitle.limit)) }
                    }
                    .onAppear { focused = true }
                    .onDisappear { finish(saving: true) }
                    .accessibilityLabel("Meeting title")
                    .overlay(alignment: .bottom) { Color.rust.opacity(0.55).frame(height: 1.5).offset(y: 3) }
                Text("Return saves, Esc cancels. Leave it empty to use the automatic title. The folder keeps its name.")
                    .font(.system(size: 11)).foregroundStyle(Color.muted).lineLimit(1)
            }
        } else {
            Text(meeting.title)
                .font(.system(size: 37, weight: .semibold, design: .serif))
                .lineLimit(2).minimumScaleFactor(0.7).textSelection(.enabled)
                .help(meeting.title)
                .accessibilityAddTraits(.isHeader)
                .padding(.trailing, 34)
                .overlay(alignment: .bottomTrailing) {
                    if editable {
                        Button { begin() } label: {
                            Image(systemName: "pencil").font(.system(size: 15, weight: .medium))
                                .frame(width: 28, height: 28).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain).pointingHand().foregroundStyle(Color.muted)
                        .focused($pencil)
                        .opacity(hovered || pencil ? 1 : 0.35)
                        .help("Rename this meeting").accessibilityLabel("Rename meeting")
                        .padding(.bottom, 5)
                    }
                }
                .onHover { hovered = $0 }
                .padding(.trailing, -34)
        }
    }

    private func begin() {
        library.beginReaderRename(meeting.id)
        draft = meeting.title
        editing = true
    }

    private func finish(saving: Bool) {
        guard editing else { return }
        editing = false
        hovered = false
        guard library.readerRename == meeting.id else { return }
        library.endReaderRename(meeting.id)
        if saving, let title = Self.change(from: meeting.title, to: draft) { library.rename(meeting.id, to: title) }
    }
}
