import CoreGraphics
import FluidAudio
import SwiftUI

/// Reads this Mac's live state for Settings → Diagnostics. Nothing here asks
/// for a permission, creates a folder or contacts a service.
enum DiagnosticsProbe {
    static func facts(root: URL, rootOverride: Bool) async -> DiagnosticFacts {
        var facts = DiagnosticFacts()
        let info = Bundle.main.infoDictionary
        facts.version = info?["CFBundleShortVersionString"] as? String ?? ""
        facts.build = info?["CFBundleVersion"] as? String ?? ""
        let system = ProcessInfo.processInfo.operatingSystemVersion
        facts.system = "macOS \(system.majorVersion).\(system.minorVersion)"
            + (system.patchVersion > 0 ? ".\(system.patchVersion)" : "")
        facts.sandboxed = MacKeychain.sandboxed
        facts.home = MacPermissions.realHome
        facts.defaultRecordings = Config.defaultRoot.path
        facts.read(Config.current(), environment: ProcessInfo.processInfo.environment, store: MacKeychain())
        if facts.transcribe && facts.engine != "xai" {
            facts.modelReady = AsrModels.modelsExist(at: AsrModels.defaultCacheDirectory(for: .v2), version: .v2)
        }

        facts.microphone = MacPermissions.microphone()
        facts.notifications = await MacPermissions.notifications()
        facts.otherRecorder = await MainActor.run {
            let me = ProcessInfo.processInfo.processIdentifier
            return NSWorkspace.shared.runningApplications.contains {
                $0.processIdentifier != me && $0.bundleIdentifier?.hasPrefix("com.swarajban.quill") == true
            }
        }
        facts.inputMonitoring = CGPreflightListenEventAccess()
        facts.accessibility = CGPreflightPostEventAccess()

        let files = FileManager.default
        var directory: ObjCBool = false
        let exists = files.fileExists(atPath: root.path, isDirectory: &directory) && directory.boolValue
        facts.recordings = DiagnosticFacts.Folder(path: root.path, usable: exists && files.isWritableFile(atPath: root.path))
        facts.rootOverride = rootOverride
        facts.folderGuidance = Config.folders?.guidance
        if facts.folderGuidance == nil {
            facts.folderGuidance = await MainActor.run { FirstRunWindow.shared.renewalWarning }
        }
        facts.notes = Config.notesDir().map {
            DiagnosticFacts.Folder(path: $0.path, usable: DoctorReport.canUse(folder: $0))
        }
        return facts
    }

    /// The slow part, kept off the main thread: sizes on disk and sync receipts.
    static func usage(root: URL) -> (storage: DiagnosticFacts.Storage?, sync: String?) {
        let status = Config.library().destination.map { LibrarySync.status(in: root, destination: $0) }
        return (StorageUsage.measure(root), status.map { $0.replacingOccurrences(of: "library: ", with: "") })
    }
}

@MainActor @Observable
final class DiagnosticsModel {
    private(set) var current: Diagnostics?
    private(set) var copied = false
    var gather: @Sendable () async -> DiagnosticFacts = { DiagnosticFacts() }
    var usage: @Sendable () -> (storage: DiagnosticFacts.Storage?, sync: String?) = { (nil, nil) }
    private var run = 0

    func refresh() async {
        run += 1
        let mine = run
        copied = false
        var facts = await gather()
        guard mine == run, !Task.isCancelled else { return }
        current = Diagnostics(facts)
        guard facts.recordings.usable else { return }
        let usage = self.usage
        let scan = Task.detached(priority: .utility) { usage() }
        let measured = await withTaskCancellationHandler {
            await scan.value
        } onCancel: {
            scan.cancel()
        }
        guard mine == run, !Task.isCancelled else { return }
        facts.storage = measured.storage
        facts.storageUnavailable = measured.storage == nil
        facts.syncStatus = measured.sync
        current = Diagnostics(facts)
    }

    func copy(to pasteboard: NSPasteboard = .general) {
        guard let current else { return }
        pasteboard.clearContents()
        copied = pasteboard.setString(current.report(), forType: .string)
    }
}

struct DiagnosticsView: View {
    let model: DiagnosticsModel
    let open: @MainActor (Diagnostics.Fix) -> Void
    @State private var revision = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 19) {
            if let diagnostics = model.current {
                Label(Self.verdict(diagnostics.needsAttention),
                      systemImage: diagnostics.needsAttention == 0 ? "checkmark.seal" : "exclamationmark.triangle")
                    .foregroundStyle(diagnostics.needsAttention == 0 ? Color.sage : Color.rust)
                ForEach(diagnostics.sections.filter { !$0.rows.isEmpty }) { section in
                    SettingsCard(section.title) {
                        ForEach(section.rows) { row in
                            line(row)
                        }
                    }
                }
                HStack(spacing: 12) {
                    Button("Copy Report") { model.copy() }.pointingHand()
                    Button("Check Again") { revision += 1 }.pointingHand()
                    if model.copied {
                        Label("Copied", systemImage: "checkmark").font(.callout).foregroundStyle(Color.sage)
                    }
                }
                SettingsHint("The report lists states and counts only. It never includes meeting names, transcript text, keys, tokens, folder names or server addresses.")
                Text(diagnostics.headline).font(.callout).foregroundStyle(Color.muted).textSelection(.enabled)
            } else {
                ProgressView().controlSize(.small).accessibilityLabel("Checking")
            }
        }
        .task(id: revision) { await model.refresh() }
    }

    static func verdict(_ count: Int) -> String {
        switch count {
        case 0: "Everything Quilla needs is in place."
        case 1: "One thing needs your attention."
        default: "\(count) things need your attention."
        }
    }

    private func line(_ row: Diagnostics.Row) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: Self.symbol(row.level)).foregroundStyle(Self.color(row.level))
                .frame(width: 18).padding(.top, 2).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(row.title).fontWeight(.medium)
                Text(row.detail).font(.callout).lineSpacing(2).foregroundStyle(Color.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(row.title), \(Self.spoken(row.level)). \(row.detail)")
            Spacer(minLength: 8)
            if let fix = row.fix {
                Button(Self.title(fix)) { open(fix) }.pointingHand()
                    .accessibilityLabel("\(Self.title(fix)) for \(row.title)")
            }
        }
    }

    private static func symbol(_ level: Diagnostics.Level) -> String {
        switch level {
        case .ok: "checkmark.circle.fill"
        case .info: "info.circle"
        case .attention: "exclamationmark.triangle.fill"
        }
    }

    private static func color(_ level: Diagnostics.Level) -> Color {
        switch level {
        case .ok: .sage
        case .info: .muted
        case .attention: .rust
        }
    }

    private static func spoken(_ level: Diagnostics.Level) -> String {
        switch level {
        case .ok: "OK"
        case .info: "note"
        case .attention: "needs attention"
        }
    }

    static func title(_ fix: Diagnostics.Fix) -> String {
        switch fix {
        case .privacy, .notifications: "Open System Settings"
        case .pane(let name): "Open \(name)"
        }
    }
}

struct AboutView: View {
    let sandboxed: Bool
    /// Nil until a setting has been saved: there is no file to show yet.
    let reveal: (@MainActor () -> Void)?
    let setup: @MainActor () -> Void

    private var version: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "1.0"
        guard let build = info?["CFBundleVersion"] as? String else { return "Version \(version)" }
        return "Version \(version) (\(build))"
    }

    var body: some View {
        Group {
            HStack(spacing: 14) {
                Plume().frame(width: 52, height: 52)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Quilla").font(.system(size: 26, weight: .bold, design: .serif))
                    Text(version).foregroundStyle(Color.muted).textSelection(.enabled)
                }
            }
            SettingsCard("This build") {
                SettingsHint(sandboxed
                    ? "Installed from TestFlight. It runs in the App Sandbox: recordings go to the folder you choose, keys and tokens live in this Mac’s Keychain, and global dictation and the stop command aren’t available."
                    : "Built and installed on this Mac. Dictation, the stop command and the launch-at-login agent are available here.")
                if let reveal {
                    Button("Show Settings File in Finder", action: reveal).pointingHand()
                } else {
                    SettingsHint("The settings file is created the first time you save a setting.")
                }
            }
            SettingsCard("Setup") {
                SettingsHint("Walk through folders, providers, keys and permissions again. Your current settings are shown and nothing changes until you continue past a step.")
                Button("Run Setup Again…", action: setup).pointingHand()
            }
            SettingsCard("Where your meetings go") {
                SettingsHint("Recordings, transcripts and notes stay in your recordings folder. Audio is sent only to the transcription provider you choose, transcripts and meeting notes only to the summary provider you choose, and nothing reaches a library unless you turn on sync.")
            }
        }
    }
}
