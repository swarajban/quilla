import AVFoundation
import CoreGraphics
import FluidAudio
import Foundation

enum CheckStatus {
    case ok
    case warn(String)
    case fail(String)
}

struct Check {
    let name: String
    let status: CheckStatus
    let remediation: String?
}

enum DoctorReport {
    static func run(recordingsRoot: URL) -> [Check] {
        var checks = [
            checkMicrophone(),
            checkSystemAudio(),
            checkRecordingsRoot(recordingsRoot),
            checkTranscription(),
            checkSummary(),
        ]
        if let configuration = checkConfiguration(Config.problem()) {
            checks.insert(configuration, at: 0)
        }
        if let notes = checkNotes() {
            checks.append(notes)
        }
        if let storage = checkKeyStorage() {
            checks.append(storage)
        }
        if let access = checkFolderAccess(Config.folders) { checks.append(access) }
        if let dictation = checkDictation() {
            checks.append(dictation)
        }
        switch Config.library() {
        case .disabled:
            break
        case .invalid:
            checks.append(Check(
                name: "library sync",
                status: .warn("disabled — invalid configuration"),
                remediation: "set library.base_url to an HTTPS URL and supply library.device_token or QUILL_LIBRARY_TOKEN"
            ))
        case .enabled:
            checks.append(Check(name: "library sync configuration", status: .ok, remediation: nil))
        }
        return checks
    }

    /// A settings file that can't be used turns processing off rather than
    /// falling back to defaults; say so before anything else.
    static func checkConfiguration(_ problem: ConfigProblem?) -> Check? {
        guard let problem else { return nil }
        return Check(
            name: "configuration",
            status: .warn("\(problem.explanation) Transcription, summaries, sync, dictation and the stop command are off."),
            remediation: "repair \(Config.path.path), or choose Start Fresh in Quilla → Settings to keep it as a backup and begin again"
        )
    }

    static func checkFolderAccess(_ folders: FolderAccess?) -> Check? {
        guard let folders, let guidance = folders.guidance else { return nil }
        return Check(name: "folder access", status: folders.recordingsUnavailable ? .fail(guidance) : .warn(guidance),
                     remediation: nil)
    }

    static func checkMicrophone() -> Check {
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        switch status {
        case .authorized:
            return Check(name: "microphone", status: .ok, remediation: nil)
        case .notDetermined:
            return Check(
                name: "microphone",
                status: .warn("not yet requested — will prompt on first recording"),
                remediation: "start a recording once; macOS will prompt"
            )
        case .denied, .restricted:
            return Check(
                name: "microphone",
                status: .fail("denied"),
                remediation: "System Settings → Privacy & Security → Microphone → enable for quill (or your terminal)"
            )
        @unknown default:
            return Check(name: "microphone", status: .fail("unknown state"), remediation: nil)
        }
    }

    /// There is no public API to query the system-audio-capture TCC state
    /// without side effects, so all we can do is describe the flow.
    static func checkSystemAudio() -> Check {
        Check(
            name: "system audio",
            status: .warn("state unknowable until first use — will prompt on first recording"),
            remediation: "if recordings come out silent: System Settings → Privacy & Security → Screen & System Audio Recording"
        )
    }

    static func checkRecordingsRoot(_ root: URL) -> Check {
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        } catch {
            return Check(
                name: "recordings folder",
                status: .fail("can't create \(root.path)"),
                remediation: "check permissions on the parent directory"
            )
        }
        guard FileManager.default.isWritableFile(atPath: root.path) else {
            return Check(
                name: "recordings folder",
                status: .fail("\(root.path) is not writable"),
                remediation: "check permissions on the directory"
            )
        }
        return Check(name: "recordings folder", status: .ok, remediation: nil)
    }

    /// Never discover a missing model (or API key) after an important meeting:
    /// report what the configured engine needs to actually transcribe.
    static func checkTranscription(_ config: ConfigSnapshot = Config.current(),
                                   key: (String) -> String? = Config.apiKey) -> Check {
        guard config.transcriptionEnabled else {
            return Check(
                name: "transcription",
                status: .warn(config.problem == nil ? "disabled in config" : "off until the settings file is repaired"),
                remediation: nil
            )
        }
        if config.transcriptionEngine == "xai" {
            if let problem = keyProblem(key("xai")) {
                return Check(
                    name: "transcription",
                    status: .warn("xai engine configured but \(problem) — recordings will not be transcribed"),
                    remediation: "add the key in Quilla → Settings → API Keys, or export XAI_API_KEY"
                )
            }
            return Check(name: "transcription", status: .ok, remediation: nil)
        }
        let cache = AsrModels.defaultCacheDirectory(for: .v2)
        if AsrModels.modelsExist(at: cache, version: .v2) {
            return Check(name: "transcription", status: .ok, remediation: nil)
        }
        return Check(
            name: "transcription",
            status: .warn("parakeet models not downloaded (~600 MB)"),
            remediation: "downloads automatically on first transcription — record a short test session while online"
        )
    }

    /// Why a provider key can't work, or nil. The placeholder from the example
    /// config is a key that was never filled in.
    static func keyProblem(_ key: String?) -> String? {
        guard let key, !key.isEmpty else { return "no API key" }
        return key.contains("REPLACE_WITH") ? "the key is still the example placeholder" : nil
    }

    /// Summaries silently skip on a missing key; surface that before a user
    /// wonders why there's no summary.md.
    static func checkSummary(_ config: ConfigSnapshot = Config.current(),
                             key: (String) -> String? = Config.apiKey) -> Check {
        guard config.problem == nil else {
            return Check(name: "summary", status: .warn("off until the settings file is repaired"), remediation: nil)
        }
        guard config.summaryEnabled else {
            return Check(name: "summary", status: .warn("disabled in config"), remediation: nil)
        }
        guard config.transcriptionEnabled else {
            return Check(name: "summary", status: .warn("off while transcription is disabled"), remediation: nil)
        }
        let provider = config.summaryProvider
        guard config.summaryDestination != .disabled else {
            return Check(
                name: "summary",
                status: .warn("unsupported provider \"\(provider)\" — summaries are off"),
                remediation: "choose xAI or Anthropic in Quilla → Settings → Summaries"
            )
        }
        if let problem = keyProblem(key(provider)) {
            return Check(
                name: "summary",
                status: .warn("\(provider) provider configured but \(problem) — summaries will be skipped"),
                remediation: "add the key in Quilla → Settings → API Keys, or export \(provider.uppercased())_API_KEY"
            )
        }
        return Check(name: "summary", status: .ok, remediation: nil)
    }

    /// A key kept as plain text in a settings file other accounts can read.
    static func checkKeyStorage(_ config: ConfigSnapshot = Config.current(), file: URL = Config.path) -> Check? {
        guard let json = config.json, Credential.allCases.contains(where: { $0.fileValue(in: json) != nil }),
              let mode = (try? FileManager.default.attributesOfItem(atPath: file.resolvingSymlinksInPath().path))?[.posixPermissions] as? Int,
              mode & 0o077 != 0 else { return nil }
        return Check(
            name: "key storage",
            status: .warn("the settings file holds a key as plain text and other accounts on this Mac can read it"),
            remediation: "enter the key again in Quilla → Settings → API Keys to move it to Keychain, or chmod 600 \(file.path)"
        )
    }

    /// Whether a folder exists and can be written, or could be created,
    /// without creating anything.
    static func canUse(folder: URL) -> Bool {
        let files = FileManager.default
        var candidate = folder.standardizedFileURL
        var directory: ObjCBool = false
        while !files.fileExists(atPath: candidate.path, isDirectory: &directory) {
            let parent = candidate.deletingLastPathComponent()
            guard parent.path != candidate.path else { return false }
            candidate = parent
        }
        return directory.boolValue && files.isWritableFile(atPath: candidate.path)
    }

    /// Only reported when `notes_dir` is configured. Copying summaries is
    /// optional, so an unreachable vault is a warning: it must never stop
    /// Quilla from recording.
    static func checkNotes(_ dir: URL? = Config.notesDir()) -> Check? {
        guard let dir else { return nil }
        guard canUse(folder: dir) else {
            return Check(
                name: "notes folder",
                status: .warn("can't write to \(dir.path) — summary copies are paused"),
                remediation: "reconnect the folder or choose another in Quilla → Settings → Recording"
            )
        }
        return Check(name: "notes folder", status: .ok, remediation: nil)
    }

    /// What the library says while recording works but something beside it
    /// is off: nil when all is well. The most consequential reason wins.
    /// `notesUsable` is the verdict on the optional notes folder, which is
    /// only probed when the caller can afford to wait for a network volume.
    static func notice(root: URL, notesUsable: Bool? = nil) -> String? {
        if let problem = Config.problem() { return problem.notice(recordings: root) }
        if let guidance = Config.folders?.guidance { return guidance }
        if let dir = Config.notesDir(), !(notesUsable ?? canUse(folder: dir)) {
            return "Summary copies are paused: Quilla can’t write to \(dir.lastPathComponent). Recording works. Check the folder in Settings → Recording."
        }
        return nil
    }

    @MainActor private static var standing: String?
    @MainActor private static var notesWereUsable = true

    /// The notice to show now. It stands until its cause is repaired: it is
    /// read again at launch, at every recording start and after Settings is
    /// saved, so a file that breaks while Quilla runs is reported too. A
    /// message about something else (a failed recording) is left in place.
    ///
    /// A recording start passes `probeNotes: false`: pressing Record must
    /// never wait on an unresponsive notes volume, so it reuses the verdict
    /// from launch or the last Settings save.
    @MainActor static func standingNotice(replacing current: String?, root: URL, probeNotes: Bool = true) -> String? {
        if probeNotes { notesWereUsable = Config.notesDir().map(canUse(folder:)) ?? true }
        let notice = notice(root: root, notesUsable: notesWereUsable)
        defer { standing = notice }
        return current == nil || current == standing ? notice : current
    }

    /// Dictation's global hotkey and synthetic paste need Input Monitoring
    /// (create the event tap) and Accessibility (consume right option, post ⌘V).
    /// Only reported when dictation is enabled.
    static func checkDictation() -> Check? {
        guard Config.dictationEnabled() else { return nil }
        let listen = CGPreflightListenEventAccess()
        let post = CGPreflightPostEventAccess()
        if listen && post {
            return Check(name: "dictation", status: .ok, remediation: nil)
        }
        var missing: [String] = []
        if !listen { missing.append("Input Monitoring") }
        if !post { missing.append("Accessibility") }
        return Check(
            name: "dictation",
            status: .warn("missing \(missing.joined(separator: " + ")) — hotkey/paste won't work"),
            remediation: "System Settings → Privacy & Security → \(missing.joined(separator: " and ")) → enable for quill (or your terminal); macOS also prompts on first use"
        )
    }

    static func print(_ checks: [Check]) {
        for c in checks {
            let (mark, label): (String, String) = {
                switch c.status {
                case .ok: return ("✓", "ok")
                case .warn(let msg): return ("!", msg)
                case .fail(let msg): return ("✗", msg)
                }
            }()
            Swift.print("\(mark) \(c.name): \(label)")
            if let r = c.remediation {
                Swift.print("    → \(r)")
            }
        }
    }

    /// True if no checks are in a hard-fail state. Warnings don't block.
    static func allOK(_ checks: [Check]) -> Bool {
        checks.allSatisfy {
            if case .fail = $0.status { return false }
            return true
        }
    }
}
