import SwiftUI

/// The ⌘K panel, drawn over the library window.
struct PaletteView: View {
    @Bindable var palette: CommandPalette
    @FocusState private var focused: Bool

    private var term: String { palette.query.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        ZStack(alignment: .top) {
            Color.black.opacity(0.16).ignoresSafeArea()
                .contentShape(Rectangle()).onTapGesture { palette.close() }
                .accessibilityHidden(true)
            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    Image(systemName: "magnifyingglass").font(.system(size: 15)).foregroundStyle(Color.muted)
                    TextField("Go to a meeting or run a command", text: $palette.query)
                        .textFieldStyle(.plain).font(.system(size: 17))
                        .focused($focused)
                        .onSubmit { palette.run() }
                        .onExitCommand { palette.close() }
                        .onKeyPress(.downArrow) { step(1) }
                        .onKeyPress(.upArrow) { step(-1) }
                        .accessibilityLabel("Go to a meeting or run a command")
                    Text("esc").font(.system(size: 11)).foregroundStyle(Color.muted)
                        .padding(.horizontal, 6).padding(.vertical, 3)
                        .background(Color.muted.opacity(0.12), in: RoundedRectangle(cornerRadius: 5))
                        .accessibilityHidden(true)
                }
                .padding(.horizontal, 16).frame(height: 52)
                if !palette.items.isEmpty {
                    Divider()
                    results
                } else if !term.isEmpty {
                    Divider()
                    Text("Nothing matches “\(term)”").foregroundStyle(Color.muted)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(16)
                }
            }
            .frame(width: 580)
            .background(Color.paper, in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.muted.opacity(0.28)))
            .shadow(color: .black.opacity(0.22), radius: 22, y: 9)
            .padding(.top, 86).padding(.horizontal, 20)
        }
        .foregroundStyle(Color.type).tint(Color.rust)
        .onAppear { focused = true }
        .task { focused = true }
        .accessibilityAddTraits(.isModal)
    }

    private var results: some View {
        let height = palette.items.reduce(CGFloat(11)) { $0 + PaletteRow.height($1) + 1 }
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 1) {
                    ForEach(Array(palette.items.enumerated()), id: \.element.id) { index, item in
                        Button { palette.run(item) } label: {
                            PaletteRow(item: item, highlighted: index == palette.highlighted)
                        }
                        .buttonStyle(.plain).pointingHand()
                        .onHover { if $0 { palette.highlighted = index } }
                        .accessibilityAddTraits(index == palette.highlighted ? .isSelected : [])
                        .id(item.id)
                    }
                }.padding(6)
            }
            .frame(height: min(392, height))
            .onChange(of: palette.highlighted) {
                guard palette.items.indices.contains(palette.highlighted) else { return }
                let item = palette.items[palette.highlighted]
                proxy.scrollTo(item.id)
                // Focus stays in the field while the arrows move, so say what Return would now run.
                AccessibilityNotification.Announcement(item.kind == .action ? item.title : "Meeting, \(item.title)").post()
            }
        }
    }

    private func step(_ delta: Int) -> KeyPress.Result {
        palette.move(delta)
        return .handled
    }
}

private struct PaletteRow: View {
    let item: PaletteItem
    let highlighted: Bool

    static func height(_ item: PaletteItem) -> CGFloat { item.detail.isEmpty ? 34 : 48 }

    var body: some View {
        HStack(spacing: 11) {
            Image(systemName: item.symbol).font(.system(size: 13)).frame(width: 18)
                .foregroundStyle(highlighted ? Color.rust : Color.muted)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.title).font(.system(size: 14, weight: .medium)).lineLimit(1)
                if let hit = item.hit {
                    Text(hit.marked).font(.system(size: 12)).foregroundStyle(Color.muted).lineLimit(1)
                } else if !item.detail.isEmpty {
                    Text(item.detail).font(.system(size: 12)).foregroundStyle(Color.muted).lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            if !item.shortcut.isEmpty {
                Text(item.shortcut).font(.system(size: 12)).foregroundStyle(Color.muted)
            } else if item.kind == .action {
                EmptyView()
            } else if highlighted {
                Image(systemName: "return").font(.system(size: 11)).foregroundStyle(Color.muted).accessibilityHidden(true)
            }
        }
        .padding(.horizontal, 10).frame(height: Self.height(item))
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(highlighted ? Color.rust.opacity(0.11) : Color.clear, in: RoundedRectangle(cornerRadius: 7))
        .contentShape(Rectangle())
    }
}
