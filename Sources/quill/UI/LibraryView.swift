import SwiftUI

private struct PointingHand: ViewModifier {
    @Environment(\.isEnabled) private var enabled

    func body(content: Content) -> some View {
        content.pointerStyle(enabled ? .link : nil)
    }
}

extension View {
    func pointingHand() -> some View {
        modifier(PointingHand())
    }
}

extension Color {
    private static func ink(_ light: Int, _ dark: Int) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let rgb = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat(rgb >> 16) / 255, green: CGFloat(rgb >> 8 & 255) / 255,
                           blue: CGFloat(rgb & 255) / 255, alpha: 1)
        })
    }

    static let paper = ink(0xFFFEFB, 0x21201F)
    static let rail = ink(0xF6F4EF, 0x1A1918)
    static let type = ink(0x282521, 0xF4F0EA)
    static let muted = ink(0x716E67, 0xB0ABA4)
    static let rust = ink(0xA14324, 0xF69E78)
    static let clay = ink(0xB54D2A, 0xAD4626)
    static let sage = ink(0x336C64, 0x88C9BA)
}

struct Plume: View {
    static let image = NSImage(data: Data("""
        <svg xmlns="http://www.w3.org/2000/svg" width="48" height="48" viewBox="0 0 48 48">
        <path d="M5 44C11 34 18 26 31 14 20 21 16 26 11 31 10 23 14 15 22 10L21 17 26 8C33 4 40 4 45 4 40 10 42 15 38 21L29 24 36 24C30 32 23 35 14 35L8 45Z"/>
        </svg>
        """.utf8))!

    var body: some View {
        Image(nsImage: Self.image).renderingMode(.template).resizable()
            .foregroundStyle(Color.rust).accessibilityHidden(true)
    }
}

struct RecordButton: View {
    let library: MeetingLibrary

    var body: some View {
        Button {
            if library.live != nil {
                library.record()
            } else {
                RunLoop.main.perform {
                    MainActor.assumeIsolated {
                        guard !library.readOnly, !library.starting, library.live == nil else { return }
                        library.record()
                    }
                }
            }
        } label: {
            HStack(spacing: 8) {
                if library.starting {
                    ProgressView().controlSize(.small).accessibilityHidden(true)
                    Text("Starting…")
                } else {
                    Image(systemName: library.live == nil ? "record.circle" : "stop.circle.fill")
                        .font(.system(size: 16))
                    Text(library.live == nil ? "Record meeting" : "Stop recording")
                }
            }
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity, minHeight: 38)
            .background(library.live == nil ? Color.clay : Color(red: 0.76, green: 0.2, blue: 0.16),
                        in: RoundedRectangle(cornerRadius: 10))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).pointingHand()
        .disabled(library.starting || library.readOnly)
        .help(library.readOnly ? "Recording is unavailable. Open Settings (⌘,) to see why." : "Start or stop recording (⌘R)")
    }
}

struct SearchBox: View {
    let prompt: String
    @Binding var text: String
    let shortcut: String
    @Binding var focus: Bool
    var submit: () -> Void = {}
    /// Up and Down arrows while typing step through whatever the field is searching.
    var move: ((Int) -> Void)?
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: "magnifyingglass").foregroundStyle(Color.muted).accessibilityHidden(true)
            TextField(prompt, text: $text).textFieldStyle(.plain)
                .accessibilityLabel(prompt)
                .focused($focused).onSubmit(submit)
                .onExitCommand { text = ""; focused = false }
                .onKeyPress(.downArrow) { step(1) }
                .onKeyPress(.upArrow) { step(-1) }
            if !text.isEmpty {
                Button { text = "" } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(Color.muted)
                }.buttonStyle(.plain).pointingHand().accessibilityLabel("Clear search")
            } else if !focused {
                Text(shortcut).font(.system(size: 11)).foregroundStyle(Color.muted).accessibilityHidden(true)
            }
        }
        .padding(.horizontal, 10).frame(height: 33)
        .background(Color.paper, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(focused ? Color.rust : Color.muted.opacity(0.28)))
        .onChange(of: focus, initial: true) {
            if focus { focused = true; focus = false }
        }
    }

    private func step(_ delta: Int) -> KeyPress.Result {
        guard let move else { return .ignored }
        move(delta)
        return .handled
    }
}

struct LibraryView: View {
    @Bindable var library: MeetingLibrary
    var palette: CommandPalette?

    var body: some View {
        GeometryReader { geometry in
            HStack(spacing: 0) {
                Sidebar(library: library)
                    .frame(width: min(304, max(244, geometry.size.width * 0.264)))
                    .background(Color.rail.ignoresSafeArea())
                Divider().background(Color.paper).ignoresSafeArea()
                VStack(spacing: 0) {
                    if let message = library.failure {
                        HStack {
                            Image(systemName: "exclamationmark.triangle")
                            Text(message)
                            Spacer()
                            Button("Dismiss") { library.failure = nil }.pointingHand()
                        }.padding().background(Color.rust.opacity(0.1))
                    }
                    if let notice = library.recoveryNotice {
                        HStack {
                            Text(notice)
                            Spacer()
                            Button("Dismiss") { library.recoveryNotice = nil }.pointingHand()
                        }.padding().background(Color.sage.opacity(0.1))
                    }
                    if library.isLive, let live = library.live {
                        LiveMeetingView(library: library, live: live)
                            .id(live.meeting.id)
                    } else if let meeting = library.selected {
                        MeetingReader(library: library, meeting: meeting)
                            .id(meeting.id)
                    } else if !library.unreadable && (library.loading || library.selection != nil) {
                        ProgressView().accessibilityLabel("Loading")
                    } else {
                        empty
                    }
                }
                .accessibilityHidden(library.showingActions)
                .disabled(library.showingActions)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .overlay {
                    // The action items take the reader's place without unseating it, so its scroll position
                    // and find are as they were on the way back.
                    if library.showingActions {
                        VStack(spacing: 0) {
                            if let message = library.failure {
                                HStack {
                                    Image(systemName: "exclamationmark.triangle")
                                    Text(message)
                                    Spacer()
                                    Button("Dismiss") { library.failure = nil }.pointingHand()
                                }.padding().background(Color.rust.opacity(0.1))
                            }
                            ActionItemsView(library: library)
                        }.background(Color.paper)
                    }
                }
                .background(Color.paper.ignoresSafeArea())
                .askPanel(library: library)
            }
        }
        .foregroundStyle(Color.type).tint(Color.rust)
        .onChange(of: library.failure) {
            if let message = library.failure { AccessibilityNotification.Announcement(message).post() }
        }
        .overlay {
            if let palette, palette.isOpen { PaletteView(palette: palette) }
        }
    }

    private var empty: some View {
        VStack(spacing: 16) {
            Plume().frame(width: 58, height: 58)
            Text(library.unreadable ? "Can’t open your recordings" : library.readOnly ? "Recording is unavailable" : "Your first meeting")
                .font(.system(size: 32, weight: .semibold, design: .serif))
                .accessibilityAddTraits(.isHeader)
            Text(library.unreadable
                 ? "Check access to your recordings folder, then try again."
                 : library.readOnly
                 ? "Quilla can’t record right now. Open Settings (⌘,) to check permissions and folders. Meetings you already have will still appear here."
                 : "Record your microphone and Mac audio. Your meetings, transcripts and summaries will appear here.")
                .font(.system(size: 15)).lineSpacing(5).foregroundStyle(Color.muted)
                .frame(maxWidth: 330)
            if library.unreadable {
                Button("Try again") { library.refresh() }.pointingHand()
            } else if !library.readOnly {
                HStack(spacing: 5) {
                    Text("Press")
                    Text("⌘R").fontWeight(.medium).padding(.horizontal, 6).padding(.vertical, 3)
                        .background(Color.rust.opacity(0.09), in: RoundedRectangle(cornerRadius: 5))
                    Text("to record a meeting")
                }.foregroundStyle(Color.rust).padding(.top, 5)
            }
        }
        .multilineTextAlignment(.center).padding()
    }
}

private struct Sidebar: View {
    @Bindable var library: MeetingLibrary
    @FocusState private var listFocused: Bool
    @State private var typed = ""
    @State private var typedAt = Date.distantPast
    @State private var slow = false
    @State private var busy = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 6) {
                    Plume().frame(width: 29, height: 29)
                    Text("Quilla").font(.system(size: 26, weight: .bold, design: .serif))
                }.padding(.bottom, 3)
                RecordButton(library: library)
                if let live = library.live { LiveRow(library: library, live: live) }
                SearchBox(prompt: "Search meetings", text: $library.query, shortcut: "⇧⌘F", focus: $library.focusSearch,
                          submit: { library.openFirstResult() }, move: { library.move($0) })
                if !library.actionItems.isEmpty { ActionItemsRow(library: library) }
            }
            .padding(.horizontal, 18).padding(.top, 15).padding(.bottom, 10)
            history
            if !EngineAccess.browseOnly {
                Divider()
                Button {
                    let browser = SyncedLibrary()
                    library.synced = browser
                    browser.load()
                } label: {
                    HStack(spacing: 7) {
                        Label("Synced meetings", systemImage: "cloud")
                        Spacer()
                        Image(systemName: "chevron.right").font(.caption).accessibilityHidden(true)
                    }
                    .padding(.horizontal, 20).frame(height: 38).contentShape(Rectangle())
                }
                .buttonStyle(.plain).pointingHand()
                .help("Browse the configured library without saving meetings on this Mac")
            }
            if !library.unlisted.isEmpty {
                Divider()
                Button { library.showingUnlisted = true } label: {
                    HStack(spacing: 7) {
                        Image(systemName: "tray")
                        Text(library.unlisted.count == 1 ? "1 recording isn’t listed" : "\(library.unlisted.count) recordings aren’t listed")
                        Spacer()
                        Image(systemName: "chevron.right").font(.caption).accessibilityHidden(true)
                    }
                    .font(.system(size: 12)).foregroundStyle(Color.muted)
                    .padding(.horizontal, 20).frame(height: 34).contentShape(Rectangle())
                }
                .buttonStyle(.plain).pointingHand()
                .help("Folders with audio but no meeting details. See them and add the ones you want.")
            }
            Divider()
            HStack {
                Button(action: library.openFolder) { Label("Recordings", systemImage: "folder") }
                    .pointingHand().help("Open recordings folder")
                Spacer()
                if busy {
                    Text("Indexing…").font(.system(size: 11)).help("Reading your meetings so search is instant")
                }
                Button { library.refresh() } label: { Image(systemName: "arrow.clockwise") }
                    .pointingHand().help("Refresh meetings").accessibilityLabel("Refresh meetings")
            }.buttonStyle(.plain).foregroundStyle(Color.muted)
                .padding(.horizontal, 20).frame(height: 46)
        }
        .task(id: library.indexing > 0) {
            // Say so only when the index takes a while, as on the first launch with a large library.
            busy = false
            guard library.indexing > 0, (try? await Task.sleep(for: .seconds(1))) != nil else { return }
            busy = library.indexing > 0
        }
        .sheet(isPresented: $library.showingUnlisted) { UnlistedRecordings(library: library) }
        .sheet(item: $library.synced) { SyncedMeetingsView(browser: $0) }
        .confirmationDialog(
            library.trashing.map { "Move “\($0.title)” to the Trash?" } ?? "",
            isPresented: Binding(get: { library.trashing != nil }, set: { if !$0 { library.trashing = nil } }),
            titleVisibility: .visible, presenting: library.trashing
        ) { meeting in
            Button("Move to Trash", role: .destructive) { library.trash(meeting.id) }
            Button("Cancel", role: .cancel) {}
        } message: { meeting in
            Text(library.trashNote(meeting))
        }
    }

    private var history: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 3) {
                    notice
                    ForEach(library.sections) { section in
                        HStack(spacing: 4) {
                            if section.id == "pinned" { Image(systemName: "pin.fill").font(.system(size: 8)) }
                            Text(section.title.uppercased())
                        }
                        .font(.system(size: 10, weight: .semibold)).tracking(1)
                        .foregroundStyle(Color.muted)
                        .padding(.leading, 11).padding(.top, 16).padding(.bottom, 7)
                        .accessibilityAddTraits(.isHeader)
                        .id(section.id)
                        ForEach(section.meetings) { meeting in
                            MeetingRow(library: library, meeting: meeting, dated: section.dated) { listFocused = true }
                                .id(meeting.id)
                        }
                    }
                }.padding(.horizontal, 9).padding(.bottom, 12)
            }
            .focusable().focused($listFocused).focusEffectDisabled()
            .onKeyPress(.upArrow) { key { library.move(-1) } }
            .onKeyPress(.downArrow) { key { library.move(1) } }
            .onKeyPress(.return) { key { library.renaming = library.isLive ? nil : library.selection } }
            .onKeyPress(characters: .alphanumerics.union(.whitespaces), phases: .down) { press in
                guard press.modifiers.isSubset(of: .shift), !(typed.isEmpty && press.characters == " ") else { return .ignored }
                return key {
                    let now = Date()
                    typed = now.timeIntervalSince(typedAt) > 1 ? press.characters : typed + press.characters
                    typedAt = now
                    library.typeSelect(typed)
                }
            }
            .accessibilityLabel("Meetings")
            .onChange(of: library.selection) { if let id = library.selection { proxy.scrollTo(id) } }
            .mask(LinearGradient(stops: [.init(color: .black, location: 0.96), .init(color: .clear, location: 1)],
                                 startPoint: .top, endPoint: .bottom))
            .onChange(of: library.sections.first?.meetings.first?.id) {
                if !library.term.isEmpty, let top = library.sections.first?.id { proxy.scrollTo(top, anchor: .top) }
            }
            .onChange(of: library.term.isEmpty) {
                if library.term.isEmpty, let id = library.selection { proxy.scrollTo(id, anchor: .center) }
            }
            .task(id: library.searching) {
                slow = false
                guard library.searching, (try? await Task.sleep(for: .milliseconds(300))) != nil else { return }
                slow = library.searching
            }
        }
    }

    /// Keys act on the list only while no title is being edited in it.
    private func key(_ action: () -> Void) -> KeyPress.Result {
        guard library.renaming == nil else { return .ignored }
        action()
        return .handled
    }

    @ViewBuilder private var notice: some View {
        if library.unreadable {
            Text("Can’t refresh recordings. Check folder access.").padding()
        } else if library.sections.isEmpty, !library.loading {
            if library.term.isEmpty {
                Text("No past meetings").foregroundStyle(Color.muted).padding()
            } else if library.searching {
                if slow {
                    ProgressView().controlSize(.small).frame(maxWidth: .infinity).padding().accessibilityLabel("Searching")
                }
            } else {
                VStack(alignment: .leading, spacing: 5) {
                    Text("No meetings match “\(library.term)”").fontWeight(.medium)
                    Text("Search looks in titles, summaries, notes and transcripts.")
                        .font(.system(size: 12)).foregroundStyle(Color.muted)
                }.padding(.horizontal, 11).padding(.top, 16).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

/// The way into the action items list, with how many are still open.
private struct ActionItemsRow: View {
    let library: MeetingLibrary

    var body: some View {
        let open = library.actionItems.filter { !$0.done }.count
        Button { library.showingActions = true } label: {
            HStack(spacing: 8) {
                Image(systemName: "checklist").font(.system(size: 13))
                Text("Action items")
                Spacer()
                if open > 0 { Text("\(open)").monospacedDigit().foregroundStyle(Color.muted) }
            }
            .font(.system(size: 13, weight: library.showingActions ? .semibold : .medium))
            .foregroundStyle(library.showingActions ? Color.rust : Color.type)
            .padding(.horizontal, 10).frame(height: 31)
            .background(library.showingActions ? Color.rust.opacity(0.11) : Color.clear, in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).pointingHand()
        .help("What people agreed to do, across your meetings (⌥⌘3)")
        .accessibilityLabel("Action items").accessibilityValue(open == 1 ? "1 open" : "\(open) open")
        .accessibilityAddTraits(library.showingActions ? .isSelected : [])
    }
}

/// The recording in progress. Its own view, so the clock ticking each second redraws this row and not the list.
private struct LiveRow: View {
    let library: MeetingLibrary
    let live: MeetingLibrary.Live

    var body: some View {
        Button { library.select(live.meeting.id) } label: {
            HStack {
                Circle().fill(.red).frame(width: 8, height: 8)
                Text(live.meeting.title).fontWeight(.semibold).lineLimit(1)
                Spacer()
                Text(live.elapsed).monospacedDigit()
                Image(systemName: "chevron.right").font(.caption)
            }.foregroundStyle(Color.rust).contentShape(Rectangle())
        }
        .buttonStyle(.plain).pointingHand().help("Show recording")
        .accessibilityLabel("Recording, \(live.meeting.title)").accessibilityValue(live.elapsed)
    }
}

private struct MeetingRow: View {
    let library: MeetingLibrary
    let meeting: LocalMeeting
    let dated: Bool
    let focus: () -> Void
    @State private var hovered = false

    var body: some View {
        let selected = library.selection == meeting.id && !library.showingActions
        Group {
            if library.renaming == meeting.id {
                VStack(alignment: .leading, spacing: 5) {
                    RenameField(library: library, meeting: meeting)
                    details
                }.padding(.horizontal, 11).padding(.vertical, 10)
            } else {
                Button {
                    focus()
                    library.select(meeting.id, fromSearch: true)
                } label: {
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(spacing: 5) {
                            Text(meeting.title).font(.system(size: 14, weight: selected ? .semibold : .medium))
                                .foregroundStyle(selected ? Color.rust : Color.type).lineLimit(1)
                            if meeting.pinned {
                                Spacer(minLength: 0)
                                Image(systemName: "pin.fill").font(.system(size: 9)).foregroundStyle(Color.muted)
                                    .accessibilityLabel("Pinned")
                            }
                        }
                        details
                    }
                    .padding(.horizontal, 11).padding(.vertical, 10)
                    .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                }
                .buttonStyle(.plain).pointingHand()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(selected ? Color.rust.opacity(0.11) : Color.muted.opacity(hovered ? 0.08 : 0),
                    in: RoundedRectangle(cornerRadius: 9))
        .onHover { hovered = $0 }
        .contextMenu { MeetingMenu(library: library, meeting: meeting) }
        .help(meeting.title).accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityAction(named: meeting.pinned ? "Unpin" : "Pin") { library.setPinned(meeting.id, !meeting.pinned) }
        .accessibilityAction(named: "Rename") {
            library.select(meeting.id)
            library.renaming = meeting.id
        }
        .accessibilityAction(named: "Move to Trash") { library.trashing = meeting }
    }

    @ViewBuilder private var details: some View {
        let hit = library.hits[meeting.id]
        HStack(spacing: 5) {
            Text(meeting.when(dated: dated))
            Text("·").accessibilityHidden(true)
            Text(meeting.length).foregroundStyle(meeting.interrupted ? Color.rust : Color.muted)
            if meeting.meet {
                Image(systemName: "video").font(.system(size: 10)).accessibilityLabel("Google Meet")
            }
            if hit == nil, let match = library.matches[meeting.id], match != .title {
                Text("·  \(match.rawValue)")
            } else if !meeting.interrupted && library.processing.contains(meeting.id.lastPathComponent) {
                ProgressView().controlSize(.mini).accessibilityLabel("Processing")
            }
        }.font(.system(size: 12)).foregroundStyle(Color.muted).lineLimit(1)
        if let hit, hit.kind != .title, !hit.snippet.isEmpty {
            Text(hit.marked).font(.system(size: 12)).foregroundStyle(Color.muted)
                .lineLimit(2).multilineTextAlignment(.leading)
        } else if let preview = library.previews[meeting.id.lastPathComponent] {
            Text(preview).font(.system(size: 12)).foregroundStyle(Color.muted.opacity(0.85)).lineLimit(1)
        }
    }
}

extension LibraryHit {
    /// The matching line with the words that matched picked out.
    var marked: AttributedString {
        let characters = Array(snippet)
        var result = AttributedString(), cursor = 0
        for range in ranges where range.lowerBound >= cursor && range.upperBound <= characters.count {
            result += AttributedString(String(characters[cursor..<range.lowerBound]))
            var match = AttributedString(String(characters[range]))
            match.swiftUI.foregroundColor = Color.type
            match.swiftUI.font = .system(size: 12, weight: .semibold)
            result += match
            cursor = range.upperBound
        }
        return result + AttributedString(String(characters[cursor...]))
    }
}

/// The row's title as an editable field. Return, clicking another row or scrolling it away saves; Escape
/// leaves the title as it was. Saving happens when the field goes away, whatever made it go.
private struct RenameField: View {
    let library: MeetingLibrary
    let meeting: LocalMeeting
    @State private var title = ""
    @State private var original = ""
    @State private var cancelled = false
    @FocusState private var focused: Bool

    var body: some View {
        TextField("Meeting title", text: $title)
            .textFieldStyle(.plain).font(.system(size: 14, weight: .medium))
            .focused($focused)
            .onSubmit { library.renaming = nil }
            .onExitCommand {
                cancelled = true
                library.renaming = nil
            }
            .onAppear {
                original = meeting.title
                title = original
                focused = true
            }
            .task { focused = true }
            .onChange(of: title) {
                // The stored title is one line of at most this many characters; show that while typing.
                if title.count > MeetingTitle.limit { title = String(title.prefix(MeetingTitle.limit)) }
            }
            .onDisappear {
                // Not if the title changed under the field meanwhile (renamed in the reader, or a new
                // title arrived): the later edit wins over what was typed here before it.
                if !cancelled, library.readerRename != meeting.id, title != original, meeting.title == original {
                    library.rename(meeting.id, to: title)
                }
            }
            .accessibilityLabel("Meeting title")
            .help("Clear the title to go back to the automatic one")
    }
}

/// What can be done to one past meeting, shared by the row's context menu.
struct MeetingMenu: View {
    let library: MeetingLibrary
    let meeting: LocalMeeting

    var body: some View {
        Button("Rename…", systemImage: "pencil") {
            library.select(meeting.id)
            library.renaming = meeting.id
        }.disabled(library.readOnly)
        Button(meeting.pinned ? "Unpin" : "Pin", systemImage: meeting.pinned ? "pin.slash" : "pin") {
            library.setPinned(meeting.id, !meeting.pinned)
        }.disabled(library.readOnly)
        Divider()
        Button("Show in Finder", systemImage: "folder") {
            NSWorkspace.shared.activateFileViewerSelecting([meeting.id])
        }
        Button("Copy Title", systemImage: "doc.on.doc") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(meeting.title, forType: .string)
        }
        Divider()
        Button("Move to Trash…", systemImage: "trash", role: .destructive) { library.trashing = meeting }
            .disabled(library.trashBlocker(meeting) != nil)
    }
}
