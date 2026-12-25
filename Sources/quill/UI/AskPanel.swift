import SwiftUI

extension View {
    /// Puts the Ask panel beside this view (over it when the window is
    /// narrow) and gives everything inside access to its `AskCenter`.
    @MainActor func askPanel(library: MeetingLibrary) -> some View {
        modifier(AskPanelHost(center: .shared(for: library), library: library))
    }
}

/// Set by an `AskButton` placed in the reader, so the floating one steps aside.
private struct AskButtonPlaced: PreferenceKey {
    static let defaultValue = false
    static func reduce(value: inout Bool, nextValue: () -> Bool) { value = value || nextValue() }
}

private struct AskPanelHost: ViewModifier {
    let center: AskCenter
    let library: MeetingLibrary

    func body(content: Content) -> some View {
        GeometryReader { geometry in
            let beside = geometry.size.width >= 760
            let offered = !center.visible && !library.meetings.isEmpty
            HStack(spacing: 0) {
                content.frame(maxWidth: .infinity, maxHeight: .infinity)
                    .overlayPreferenceValue(AskButtonPlaced.self, alignment: .bottomTrailing) { placed in
                        if offered, !placed { AskButton(floating: true).padding(18) }
                    }
                if center.visible && beside {
                    Divider().ignoresSafeArea()
                    AskPanel(center: center, library: library)
                        .frame(width: min(440, max(350, geometry.size.width * 0.4)))
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
            .overlay {
                if center.visible && !beside { AskPanel(center: center, library: library) }
            }
            .onChange(of: beside, initial: true) { center.covering = !beside }
        }
        .background {
            // ⌘J works wherever the button is drawn, and when the panel is open.
            Button("Ask") { center.toggle() }
                .keyboardShortcut("j", modifiers: .command)
                .opacity(0).allowsHitTesting(false).accessibilityHidden(true)
        }
        .environment(center)
        .onChange(of: library.document == nil ? nil : library.selection) { center.revealCitation() }
    }
}

/// Opens and closes the Ask panel. The library window floats one over the
/// reader's corner until the reader places its own in its action row.
struct AskButton: View {
    var floating = false
    @Environment(AskCenter.self) private var center: AskCenter?

    var body: some View {
        if let center {
            let button = Button("Ask", systemImage: "text.bubble") { center.toggle() }
                .pointingHand()
                .help(center.visible ? "Close Ask (⌘J)" : "Ask about this meeting or all your meetings (⌘J)")
                .accessibilityAddTraits(center.visible ? .isSelected : [])
            if floating {
                button.buttonStyle(.plain).font(.system(size: 13, weight: .medium)).foregroundStyle(Color.rust)
                    .padding(.horizontal, 13).frame(height: 32)
                    .background(Color.paper, in: Capsule())
                    .overlay(Capsule().stroke(Color.rust.opacity(0.35)))
                    .shadow(color: .black.opacity(0.08), radius: 6, y: 2)
            } else {
                button.foregroundStyle(center.visible ? Color.rust : Color.muted)
                    .preference(key: AskButtonPlaced.self, value: true)
            }
        }
    }
}

struct AskPanel: View {
    @Bindable var center: AskCenter
    let library: MeetingLibrary

    private var thread: AskThread? {
        switch center.scope {
        case .library: center.libraryThread()
        case .meeting: library.isLive ? nil : library.selected.map { center.thread(for: $0) }
        }
    }

    var body: some View {
        let current = thread
        VStack(spacing: 0) {
            header(current)
            Divider()
            if let thread = current {
                AskConversation(center: center, thread: thread, meeting: center.scope == .meeting ? library.selected?.id : nil,
                                everywhere: center.scope == .library)
                    .id(ObjectIdentifier(thread))
            } else {
                VStack(spacing: 12) {
                    Image(systemName: library.isLive ? "record.circle" : "text.bubble").font(.title)
                    Text(library.isLive ? "Ask is available when this recording has finished."
                         : "Select a meeting to ask about it.")
                        .font(.system(size: 14)).multilineTextAlignment(.center)
                }
                .foregroundStyle(Color.muted).padding(24).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .foregroundStyle(Color.type)
        .background(Color.rail.ignoresSafeArea())
        .onExitCommand { center.visible = false }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Ask")
    }

    private func header(_ thread: AskThread?) -> some View {
        HStack(spacing: 10) {
            Text("Ask").font(.system(size: 20, weight: .semibold, design: .serif))
            Spacer(minLength: 0)
            Picker("Ask about", selection: $center.scope) {
                ForEach(AskCenter.Scope.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented).labelsHidden().fixedSize()
            Menu {
                if center.scope == .library, let thread, case .ready(let provider, _) = thread.provider {
                    Button {
                        thread.includesOlder.toggle()
                    } label: {
                        if thread.includesOlder {
                            Label("Include Older Meetings for \(provider.askName)", systemImage: "checkmark")
                        } else {
                            Text("Include Older Meetings for \(provider.askName)")
                        }
                    }
                    Divider()
                }
                Button("Clear Conversation") { thread?.clear() }
                    .disabled(thread?.chat.exchanges.isEmpty != false && thread?.pending == nil)
            } label: {
                Image(systemName: "ellipsis.circle").font(.system(size: 15))
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .foregroundStyle(Color.muted).accessibilityLabel("Conversation options")
            Button { center.visible = false } label: {
                Image(systemName: "xmark").font(.system(size: 12, weight: .semibold))
                    .frame(width: 22, height: 22).contentShape(Rectangle())
            }
            .buttonStyle(.plain).foregroundStyle(Color.muted).pointingHand()
            .accessibilityLabel("Close Ask").help("Close Ask (⌘J)")
        }
        .padding(.leading, 18).padding(.trailing, 12).frame(height: 52)
    }
}

private struct AskConversation: View {
    let center: AskCenter
    @Bindable var thread: AskThread
    /// The meeting in scope, or nil for the whole library.
    let meeting: URL?
    let everywhere: Bool
    @FocusState private var focused: Bool
    @Environment(\.appearsActive) private var active

    private enum Gate {
        case open(SummaryDestination, model: String)
        case settings(String)
        case consent(String)
        case excluded(String)
    }

    private var gate: Gate {
        if EngineAccess.browseOnly { return .excluded(EngineAccess.BrowseOnly().localizedDescription) }
        guard case .ready(let provider, let model) = thread.provider else {
            return .settings(thread.provider.explanation ?? "")
        }
        switch thread.access {
        case .allowed:
            return .open(provider, model: model)
        case .needsConsent:
            return .consent("This meeting was recorded before Quilla saved a text policy with each recording. Asking sends its transcript, summary and your notes to \(provider.askName).")
        case .refused(let refusal):
            return .excluded(refusal.errorDescription ?? "This meeting’s text stays on this Mac.")
        }
    }

    private var confirming: Bool {
        if case .confirming = thread.phase { return true }
        return false
    }

    private var suggestions: [String] {
        everywhere
            ? ["What did I commit to this week?", "What decisions were made this week?", "What is still open from my recent meetings?"]
            : ["What are my action items?", "What was decided?", "What questions are still open?", "Draft a follow-up email"]
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 24) {
                        if thread.chat.exchanges.isEmpty, thread.pending == nil { intro }
                        ForEach(thread.chat.exchanges) { exchange in
                            AskAnswer(center: center, meeting: meeting, question: exchange.question, answer: exchange.answer,
                                      refs: exchange.refs, sources: exchange.sources ?? [], footnote: footnote(exchange))
                        }
                        if let pending = thread.pending { inFlight(pending) }
                        if let notice = thread.notice, !notice.isEmpty {
                            Label(notice, systemImage: "lock").font(.system(size: 13)).foregroundStyle(Color.muted)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        if thread.unsaved {
                            Label("Couldn’t save this conversation. It stays here until you close Quilla.",
                                  systemImage: "exclamationmark.triangle")
                                .font(.system(size: 12)).foregroundStyle(Color.rust).fixedSize(horizontal: false, vertical: true)
                        }
                        Color.clear.frame(height: 1).id("end")
                    }
                    .padding(18)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .onChange(of: thread.pending?.answer.count) { proxy.scrollTo("end", anchor: .bottom) }
                .onChange(of: thread.phase) { proxy.scrollTo("end", anchor: .bottom) }
                .onChange(of: thread.chat.exchanges.count, initial: true) { proxy.scrollTo("end", anchor: .bottom) }
                .onChange(of: thread.chat.exchanges.last?.id) { _, latest in
                    // VoiceOver users hear that the answer they were waiting for has arrived.
                    if latest != nil, focused { AccessibilityNotification.Announcement("Answer ready").post() }
                }
            }
            Divider()
            footer.padding(14)
        }
        .task { thread.refresh() }
        .onChange(of: active) { if active { thread.refresh() } }
        .onChange(of: center.focus, initial: true) {
            if center.focus {
                focused = true
                center.focus = false
            }
        }
    }

    private var intro: some View {
        VStack(alignment: .leading, spacing: 12) {
            Plume().frame(width: 30, height: 30)
            Text(everywhere ? "Ask across your meetings" : "Ask about this meeting")
                .font(.system(size: 21, weight: .semibold, design: .serif))
            Text(everywhere
                 ? "Quilla searches your meetings on this Mac, tells you what it would send, and answers with links to the moments it used."
                 : "Answers come from this meeting’s transcript, summary and your notes, with links to the moments they cite.")
                .font(.system(size: 13)).lineSpacing(3).foregroundStyle(Color.muted)
                .fixedSize(horizontal: false, vertical: true)
            if case .open = gate {
                VStack(spacing: 6) {
                    ForEach(suggestions, id: \.self) { prompt in
                        Button { thread.ask(prompt) } label: {
                            HStack(spacing: 8) {
                                Text(prompt).multilineTextAlignment(.leading)
                                Spacer(minLength: 0)
                                Image(systemName: "arrow.up").font(.system(size: 11, weight: .semibold)).foregroundStyle(Color.rust)
                            }
                            .font(.system(size: 13)).padding(.horizontal, 11).padding(.vertical, 9)
                            .background(Color.paper, in: RoundedRectangle(cornerRadius: 8))
                            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.muted.opacity(0.2)))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain).pointingHand()
                    }
                }
                .padding(.top, 6)
            }
        }
    }

    private func footnote(_ exchange: AskChat.Exchange) -> String {
        var parts = [String]()
        if let provider = exchange.provider.flatMap(SummaryDestination.init(rawValue:)) {
            parts.append(provider.askName + (exchange.model.map { " · \($0)" } ?? ""))
        }
        if exchange.stopped { parts.append("Stopped") }
        if exchange.truncated { parts.append("Cut off at the length limit") }
        if let partial = exchange.partial, partial.count == 2 {
            parts.append("Long meeting: \(partial[0].formatted()) of \(partial[1].formatted()) turns sent")
        }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder private func inFlight(_ pending: AskThread.Pending) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            AskAnswer(center: center, meeting: meeting, question: pending.question, answer: pending.answer,
                      refs: pending.refs, sources: pending.disclosure.sources, footnote: "", finished: false)
            switch thread.phase {
            case .preparing:
                waiting(everywhere ? "Searching your meetings on this Mac…" : "Reading this meeting…")
            case .answering:
                if pending.answer.isEmpty { waiting("Waiting for \(pending.provider?.askName ?? "the provider")…") }
            case .confirming(let disclosure):
                confirmation(disclosure)
            case .failed(let error):
                VStack(alignment: .leading, spacing: 8) {
                    Label(error.message, systemImage: "exclamationmark.triangle")
                        .font(.system(size: 13)).foregroundStyle(Color.rust).fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 10) {
                        Button("Try Again") { thread.retry() }
                        Button("Dismiss") { thread.stop() }
                    }
                }
            case .idle:
                EmptyView()
            }
        }
    }

    private func waiting(_ text: String) -> some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text(text).font(.system(size: 13)).foregroundStyle(Color.muted)
        }
    }

    private func confirmation(_ disclosure: AskDisclosure) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if case .ready(let provider, _) = thread.provider {
                Text(disclosure.headline(provider: provider)).font(.system(size: 13, weight: .semibold))
                    .fixedSize(horizontal: false, vertical: true)
            }
            VStack(alignment: .leading, spacing: 4) {
                ForEach(disclosure.sources, id: \.number) { source in
                    Label(source.title, systemImage: "doc.text").lineLimit(1)
                }
            }
            .font(.system(size: 13))
            Text(disclosure.detail).font(.system(size: 12)).foregroundStyle(Color.muted)
                .fixedSize(horizontal: false, vertical: true)
            if disclosure.older > 0 || thread.includesOlder {
                Toggle("Include older meetings", isOn: $thread.includesOlder).font(.system(size: 12))
            }
            HStack(spacing: 10) {
                Spacer(minLength: 0)
                Button("Cancel") { thread.stop() }
                Button("Send") { thread.confirm() }.buttonStyle(.borderedProminent)
            }
        }
        .padding(12)
        .background(Color.paper, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.muted.opacity(0.22)))
    }

    @ViewBuilder private var footer: some View {
        switch gate {
        case .open(let provider, let model):
            VStack(alignment: .leading, spacing: 8) {
                composer
                Label(everywhere
                      ? "Searches on this Mac. Matching excerpts go to \(provider.askName) (\(model)) only when you ask."
                      : "This meeting’s transcript, summary and notes go to \(provider.askName) (\(model)) only when you ask.",
                      systemImage: "lock")
                    .font(.system(size: 11)).foregroundStyle(Color.muted).fixedSize(horizontal: false, vertical: true)
            }
        case .settings(let why):
            explanation(why) {
                Button("Open Settings…") { NSApp.sendAction(#selector(MacApplication.showSettings), to: nil, from: nil) }
            }
        case .consent(let why):
            explanation(why) {
                Button("Allow for This Meeting") {
                    thread.allow()
                    focused = true
                }
            }
        case .excluded(let why):
            explanation(why) { EmptyView() }
        }
    }

    private func explanation(_ text: String, @ViewBuilder action: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(text, systemImage: "lock").font(.system(size: 13)).lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)
            action()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func submit() {
        if confirming { thread.confirm() } else { thread.ask() }
    }

    private var composer: some View {
        let idle = !thread.busy && !confirming
        let empty = thread.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return HStack(alignment: .bottom, spacing: 8) {
            TextField(everywhere ? "Ask across your meetings" : "Ask about this meeting", text: $thread.draft, axis: .vertical)
                .textFieldStyle(.plain).lineLimit(1...6).font(.system(size: 14))
                .focused($focused).onSubmit { submit() }
                .padding(.vertical, 3)
            Button {
                if thread.busy { thread.stop() } else { submit() }
            } label: {
                Image(systemName: thread.busy ? "stop.circle.fill" : "arrow.up.circle.fill").font(.system(size: 22))
                    .foregroundStyle(idle && empty ? Color.muted.opacity(0.45) : Color.rust)
            }
            .buttonStyle(.plain).pointingHand().disabled(idle && empty)
            .accessibilityLabel(thread.busy ? "Stop answering" : "Send question")
            .help(thread.busy ? "Stop" : "Send (Return)")
        }
        .padding(.leading, 12).padding(.trailing, 8).padding(.vertical, 7)
        .background(Color.paper, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(focused ? Color.rust : Color.muted.opacity(0.28)))
    }
}

/// One question and its answer, with citations that open the transcript.
private struct AskAnswer: View {
    let center: AskCenter
    let meeting: URL?
    let question: String
    let answer: String
    let refs: [AskRef: Int]
    let sources: [AskChat.Source]
    let footnote: String
    var finished = true
    @State private var copied = false

    var body: some View {
        let blocks = AskMarkup.blocks(answer) { refs[$0] != nil }
        let cited = AskMarkup.citations(in: answer) { refs[$0] != nil }
        VStack(alignment: .leading, spacing: 10) {
            Text(question).font(.system(size: 14, weight: .semibold)).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                view(block)
            }
            if finished, !cited.isEmpty {
                AskFlow(spacing: 6) {
                    ForEach(cited.prefix(12), id: \.self) { ref in
                        Button(label(ref)) { open(ref) }
                            .buttonStyle(.plain).font(.system(size: 11, weight: .medium)).monospacedDigit()
                            .padding(.horizontal, 7).padding(.vertical, 3)
                            .foregroundStyle(Color.rust)
                            .background(Color.rust.opacity(0.1), in: Capsule())
                            .pointingHand()
                            .help(hint(ref)).accessibilityLabel(hint(ref))
                    }
                }
                .padding(.top, 2)
            }
            if finished, !sources.isEmpty {
                // Which meeting each "M" number is, and a way to open it.
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(sources, id: \.number) { source in
                        Button { open(AskRef(meeting: source.number, turn: 0)) } label: {
                            HStack(alignment: .firstTextBaseline, spacing: 7) {
                                Text("M\(source.number)").font(.system(size: 11, weight: .medium)).monospacedDigit()
                                    .foregroundStyle(Color.rust)
                                Text(source.title).lineLimit(1)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain).pointingHand()
                        .help("Open \(source.title)").accessibilityLabel("Open meeting \(source.number), \(source.title)")
                    }
                }
                .font(.system(size: 12)).foregroundStyle(Color.muted)
            }
            if finished {
                HStack(spacing: 8) {
                    Text(footnote).lineLimit(2)
                    Spacer(minLength: 0)
                    Button {
                        NSPasteboard.general.clearContents()
                        copied = NSPasteboard.general.setString(AskMarkup.plain(answer), forType: .string)
                    } label: {
                        Image(systemName: copied ? "checkmark" : "doc.on.doc")
                    }
                    .buttonStyle(.plain).pointingHand()
                    .help("Copy answer").accessibilityLabel(copied ? "Copied" : "Copy answer")
                    .task(id: copied) {
                        guard copied else { return }
                        try? await Task.sleep(for: .seconds(1.6))
                        copied = false
                    }
                }
                .font(.system(size: 11)).foregroundStyle(Color.muted)
            }
        }
        .environment(\.openURL, OpenURLAction { url in
            let parts = url.pathComponents.compactMap { Int($0) }
            if url.scheme == "quilla-ask", parts.count == 2 { open(AskRef(meeting: parts[0], turn: parts[1])) }
            return .handled
        })
    }

    private func open(_ ref: AskRef) {
        center.open(ref, startMs: refs[ref] ?? 0, sources: sources, from: meeting)
    }

    /// What a citation shows: the moment in the meeting, and which meeting when there are several.
    private func label(_ ref: AskRef) -> String {
        let clock = Transcript.clock(refs[ref] ?? 0)
        if ref.meeting == 0 { return clock }
        return ref.turn == 0 ? "M\(ref.meeting)" : "M\(ref.meeting) \(clock)"
    }

    private func hint(_ ref: AskRef) -> String {
        let title = sources.first { $0.number == ref.meeting }?.title
        if ref.turn == 0 { return "Open \(title ?? "the meeting")" }
        return "Show \(Transcript.clock(refs[ref] ?? 0)) in " + (title ?? "the transcript")
    }

    @ViewBuilder private func view(_ block: AskMarkup.Block) -> some View {
        switch block {
        case .paragraph(let runs):
            Text(attributed(runs)).font(.system(size: 14)).lineSpacing(4).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        case .heading(let runs):
            Text(attributed(runs)).font(.system(size: 15, weight: .semibold)).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true).padding(.top, 4)
        case .bullet(let runs, let marker):
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(marker).foregroundStyle(Color.rust).monospacedDigit()
                Text(attributed(runs)).lineSpacing(4).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .font(.system(size: 14))
        case .code(let text):
            Text(text).font(.system(size: 13, design: .monospaced)).lineSpacing(3).textSelection(.enabled)
                .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.paper, in: RoundedRectangle(cornerRadius: 8))
        }
    }

    private func attributed(_ runs: [AskMarkup.Run]) -> AttributedString {
        var result = AttributedString()
        for run in runs {
            switch run {
            case .text(let text, let bold, let italic, let code):
                var part = AttributedString(text)
                if code {
                    part.font = Font.system(size: 13, design: .monospaced)
                } else if bold || italic {
                    let font = Font.system(size: 14, weight: bold ? .semibold : .regular)
                    part.font = italic ? font.italic() : font
                }
                result += part
            case .cite(let ref):
                var chip = AttributedString("\u{00A0}\(label(ref))\u{00A0}")
                chip.font = Font.system(size: 11, weight: .medium).monospacedDigit()
                chip.foregroundColor = Color.rust
                chip.backgroundColor = Color.rust.opacity(0.12)
                chip.link = URL(string: "quilla-ask://cite/\(ref.meeting)/\(ref.turn)")
                result += chip
            }
        }
        return result
    }
}

/// Lays chips out left to right and wraps them onto new lines.
private struct AskFlow: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrange(subviews, width: proposal.width ?? .infinity).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (subview, point) in zip(subviews, arrange(subviews, width: bounds.width).points) {
            subview.place(at: CGPoint(x: bounds.minX + point.x, y: bounds.minY + point.y), proposal: .unspecified)
        }
    }

    private func arrange(_ subviews: Subviews, width: CGFloat) -> (size: CGSize, points: [CGPoint]) {
        var points = [CGPoint]()
        var x: CGFloat = 0, y: CGFloat = 0, row: CGFloat = 0, widest: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0, x + size.width > width {
                x = 0
                y += row + spacing
                row = 0
            }
            points.append(CGPoint(x: x, y: y))
            x += size.width + spacing
            row = max(row, size.height)
            widest = max(widest, x - spacing)
        }
        return (CGSize(width: widest, height: y + row), points)
    }
}
