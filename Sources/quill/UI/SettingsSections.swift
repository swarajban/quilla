import SwiftUI

/// Sections other parts of the app add to Settings without editing SettingsView.
/// A section applies its own changes immediately and keeps its own state: it is
/// outside Save and Cancel and must not write the configuration file.
@MainActor
enum SettingsSections {
    struct Entry: Identifiable {
        let id: String
        let pane: SettingsPane
        let title: String
        let content: @MainActor () -> AnyView
    }

    private(set) static var all: [Entry] = []

    static func add<Content: View>(_ id: String, to pane: SettingsPane, title: String,
                                   @ViewBuilder content: @escaping @MainActor () -> Content) {
        let section = Entry(id: id, pane: pane, title: title) { AnyView(content()) }
        if let index = all.firstIndex(where: { $0.id == id }) {
            all[index] = section
        } else {
            all.append(section)
        }
    }

    static func remove(_ id: String) {
        all.removeAll { $0.id == id }
    }

    static func sections(in pane: SettingsPane) -> [Entry] {
        all.filter { $0.pane == pane }
    }
}

/// The titled card every Settings group sits in.
struct SettingsCard<Content: View>: View {
    let title: String
    let content: Content

    init(_ title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.system(size: 14, weight: .semibold))
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading).padding(16)
        .background(Color.rail.opacity(0.65), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.muted.opacity(0.16)))
    }
}

/// The quiet explanatory line under a Settings control.
struct SettingsHint: View {
    let text: String

    init(_ text: String) {
        self.text = text
    }

    var body: some View {
        Text(text).font(.callout).lineSpacing(3).foregroundStyle(Color.muted)
            .fixedSize(horizontal: false, vertical: true)
    }
}
