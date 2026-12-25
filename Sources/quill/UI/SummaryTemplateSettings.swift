import AppKit
import SwiftUI

/// What the summary seam adds to the rest of the app at launch: its section
/// in Settings and the template choices for the recording start panel.
@MainActor
enum SummaryFeature {
    static func install() {
        _ = SummaryTemplates.picker()
        SettingsSections.add("summary-template", to: .summary, title: "Template") { SummaryTemplateSettings() }
        RecordingHooks.templates = { SummaryTemplates.picker().map { TemplateChoice(id: $0.id, name: $0.name) } }
        RecordingHooks.defaultTemplate = { SummaryTemplates.defaultID() }
        RecordingHooks.templateChosen = { dir, id in SummaryTemplates.remember(id, in: dir) }
    }
}

/// Settings › Summaries › Template: which template new meetings use, and a
/// way into the folder of the person's own templates. Applies immediately.
struct SummaryTemplateSettings: View {
    private let folder: URL
    @AppStorage private var chosen: String
    @State private var templates = SummaryTemplate.builtIn
    @State private var problem: String?

    init(folder: URL = SummaryTemplates.folder, defaults: UserDefaults = .standard) {
        self.folder = folder
        _chosen = AppStorage(wrappedValue: SummaryTemplate.general.id, SummaryTemplates.defaultKey, store: defaults)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker("New meetings use", selection: $chosen) {
                ForEach(templates) { template in
                    Text(template.name).tag(template.id)
                }
                if !templates.contains(where: { $0.id == chosen }) {
                    Text("General").tag(chosen)
                }
            }.pointingHand()
            SettingsHint(templates.first(where: { $0.id == chosen })?.detail ?? SummaryTemplate.general.detail)
            HStack(spacing: 10) {
                Button("New Template…") { create() }.pointingHand()
                Button("Show Templates Folder") { reveal() }.pointingHand()
            }
            SettingsHint("A template is a plain text file: a “# Name” line, then the sections you want, in your own words. "
                + "You can pick another one when you start a meeting. Custom instructions replace any template.")
            if let problem {
                Label(problem, systemImage: "exclamationmark.circle").foregroundStyle(Color.rust)
            }
        }
        .task { await reload() }
    }

    private func reload() async {
        let folder = folder
        templates = await Task.detached { SummaryTemplates.all(in: folder) }.value
    }

    private func reveal() {
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            problem = NSWorkspace.shared.open(folder) ? nil : "Couldn’t open the templates folder."
        } catch {
            problem = "Couldn’t open the templates folder."
        }
    }

    private func create() {
        do {
            let file = try SummaryTemplates.createStarter(in: folder)
            NSWorkspace.shared.activateFileViewerSelecting([file])
            problem = nil
            Task { await reload() }
        } catch {
            problem = "Couldn’t create a template file."
        }
    }
}
