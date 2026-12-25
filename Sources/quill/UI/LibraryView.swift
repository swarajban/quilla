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
                    ProgressView().controlSize(.small)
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
        .disabled(library.starting || library.readOnly).help("Start or stop recording (⌘R)")
    }
}

struct SearchBox: View {
    let prompt: String
    @Binding var text: String
    let shortcut: String
    @Binding var focus: Bool
    var submit: () -> Void = {}
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: "magnifyingglass").foregroundStyle(Color.muted)
            TextField(prompt, text: $text).textFieldStyle(.plain)
                .focused($focused).onSubmit(submit)
                .onExitCommand { text = ""; focused = false }
            if !text.isEmpty {
                Button { text = "" } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(Color.muted)
                }.buttonStyle(.plain).pointingHand().accessibilityLabel("Clear search")
            } else if !focused {
                Text(shortcut).font(.system(size: 11)).foregroundStyle(Color.muted)
            }
        }
        .padding(.horizontal, 10).frame(height: 33)
        .background(Color.paper, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(focused ? Color.rust : Color.muted.opacity(0.28)))
        .onChange(of: focus, initial: true) {
            if focus { focused = true; focus = false }
        }
    }
}

struct LibraryView: View {
    @Bindable var library: MeetingLibrary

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
                    if library.isLive, let live = library.live {
                        LiveMeetingView(library: library, live: live)
                            .id(live.meeting.id)
                    } else if let meeting = library.selected {
                        MeetingReader(library: library, meeting: meeting)
                            .id(meeting.id)
                    } else if !library.unreadable && (library.loading || library.selection != nil) {
                        ProgressView()
                    } else {
                        empty
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.paper.ignoresSafeArea())
                .askPanel(library: library)
            }
        }
        .foregroundStyle(Color.type).tint(Color.rust)
    }

    private var empty: some View {
        VStack(spacing: 16) {
            Plume().frame(width: 58, height: 58)
            Text(library.unreadable ? "Can’t open your recordings" : "Your first meeting")
                .font(.system(size: 32, weight: .semibold, design: .serif))
            Text(library.unreadable
                 ? "Check access to your recordings folder, then try again."
                 : "Record your microphone and Mac audio. Your meetings, transcripts and summaries will appear here.")
                .font(.system(size: 15)).lineSpacing(5).foregroundStyle(Color.muted)
                .frame(maxWidth: 330)
            if library.unreadable {
                Button("Try again") { library.refresh() }.pointingHand()
            } else {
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

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 6) {
                    Plume().frame(width: 29, height: 29)
                    Text("Quilla").font(.system(size: 26, weight: .bold, design: .serif))
                }.padding(.bottom, 3)
                RecordButton(library: library)
                if let live = library.live {
                    Button { library.select(live.meeting.id) } label: {
                        HStack {
                            Circle().fill(.red).frame(width: 8, height: 8)
                            Text(live.meeting.title).fontWeight(.semibold).lineLimit(1)
                            Spacer()
                            Text(live.elapsed).monospacedDigit()
                            Image(systemName: "chevron.right").font(.caption)
                        }.foregroundStyle(Color.rust).contentShape(Rectangle())
                    }.buttonStyle(.plain).pointingHand().help("Show recording")
                }
                SearchBox(prompt: "Search meetings", text: $library.query, shortcut: "⌘K", focus: $library.focusSearch) {
                    library.openFirstResult()
                }
            }
            .padding(.horizontal, 18).padding(.top, 15).padding(.bottom, 10)
            history
            Divider()
            HStack {
                Button(action: library.openFolder) { Label("Recordings", systemImage: "folder") }
                    .pointingHand().help("Open recordings folder")
                Spacer()
                Button { library.refresh() } label: { Image(systemName: "arrow.clockwise") }
                    .pointingHand().help("Refresh meetings").accessibilityLabel("Refresh meetings")
            }.buttonStyle(.plain).foregroundStyle(Color.muted)
                .padding(.horizontal, 20).frame(height: 46)
        }
    }

    private var history: some View {
        let entries = library.results
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 3) {
                    if library.unreadable {
                        Text("Can’t refresh recordings. Check folder access.").padding()
                    } else if library.searching {
                        ProgressView().controlSize(.small).frame(maxWidth: .infinity).padding()
                    } else if entries.isEmpty {
                        Text(library.term.isEmpty ? "No past meetings" : "No matching meetings")
                            .foregroundStyle(Color.muted).padding()
                    }
                    ForEach(Array(entries.enumerated()), id: \.element.id) { index, meeting in
                        VStack(alignment: .leading, spacing: 0) {
                            if index == 0 || !Calendar.current.isDate(entries[index - 1].started, inSameDayAs: meeting.started) {
                                Text(group(meeting.started).uppercased())
                                    .font(.system(size: 10, weight: .semibold)).tracking(1)
                                    .foregroundStyle(Color.muted)
                                    .padding(.leading, 11).padding(.top, 16).padding(.bottom, 7)
                            }
                            MeetingRow(library: library, meeting: meeting)
                        }
                        .id(meeting.id)
                    }
                }.padding(.horizontal, 9).padding(.bottom, 12)
            }
            .onChange(of: library.selection) { if let id = library.selection { proxy.scrollTo(id) } }
            .mask(LinearGradient(stops: [.init(color: .black, location: 0.96), .init(color: .clear, location: 1)],
                                 startPoint: .top, endPoint: .bottom))
            .onChange(of: library.searching) {
                if !library.searching, let first = entries.first {
                    proxy.scrollTo(library.term.isEmpty ? library.selection ?? first.id : first.id, anchor: .top)
                }
            }
        }
    }

    private func group(_ date: Date) -> String {
        if Calendar.current.isDateInToday(date) { return "Today" }
        if Calendar.current.isDateInYesterday(date) { return "Yesterday" }
        return date.formatted(date: .abbreviated, time: .omitted)
    }
}

private struct MeetingRow: View {
    let library: MeetingLibrary
    let meeting: LocalMeeting
    @State private var hovered = false

    var body: some View {
        let selected = library.selection == meeting.id
        Button { library.select(meeting.id, fromSearch: true) } label: {
            VStack(alignment: .leading, spacing: 5) {
                Text(meeting.title).font(.system(size: 14, weight: selected ? .semibold : .medium))
                    .foregroundStyle(selected ? Color.rust : Color.type).lineLimit(1)
                HStack(spacing: 5) {
                    Text(meeting.time)
                    Text("·")
                    Text(meeting.length).foregroundStyle(meeting.interrupted ? Color.rust : Color.muted)
                    if let match = library.matches[meeting.id], match != .title {
                        Text("·  \(match.rawValue)")
                    } else if !meeting.interrupted && library.processing.contains(meeting.id.lastPathComponent) {
                        ProgressView().controlSize(.mini)
                    }
                }.font(.system(size: 12)).foregroundStyle(Color.muted).lineLimit(1)
            }
            .padding(.horizontal, 11).padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            .background(selected ? Color.rust.opacity(0.11) : Color.muted.opacity(hovered ? 0.08 : 0),
                        in: RoundedRectangle(cornerRadius: 9))
        }
        .buttonStyle(.plain).pointingHand().onHover { hovered = $0 }
        .help(meeting.title).accessibilityAddTraits(selected ? .isSelected : [])
    }
}
