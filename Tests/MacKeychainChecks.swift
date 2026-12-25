import Foundation
import Security

// SecKeychainSetUserInteractionAllowed is deprecated without a replacement for the file keychain a
// hosted runner uses. Without it a locked keychain would wait for a dialog nobody can answer, so the
// check looks the function up at run time instead of naming the deprecated declaration.
private typealias AllowInteraction = @convention(c) (UInt8) -> OSStatus

@main
struct MacKeychainChecks {
    enum Failure: Error { case wrongRunner, unexpectedState, persistence, cleanup }

    static func main() throws {
        let environment = ProcessInfo.processInfo.environment
        guard environment["GITHUB_ACTIONS"] == "true",
              environment["QUILL_KEYCHAIN_RUNNER"] == "github-hosted",
              let temp = environment["RUNNER_TEMP"],
              let allow = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "SecKeychainSetUserInteractionAllowed"),
              unsafeBitCast(allow, to: AllowInteraction.self)(0) == errSecSuccess else { throw Failure.wrongRunner }
        let url = URL(fileURLWithPath: temp).appendingPathComponent("quilla-keychain-test/config.json")
        let vault = MacKeychain()
        func open() throws -> SettingsDocument {
            try SettingsDocument(url: url, mic: nil, environment: [:], vault: vault, sandboxed: false)
        }
        let document = try open()
        let operation = CommandLine.arguments.last
        let creating = operation == "create"
        let clearing = operation == "clear"
        guard creating || clearing || operation == "replace" else { throw Failure.unexpectedState }
        var draft = document.initial
        for key in Credential.allCases {
            let existing = key.resolve(in: document.file.json, environment: [:], store: vault)
            guard creating ? !document.has(key) : existing?.isEmpty == false else { throw Failure.persistence }
            draft.credentials[key] = clearing ? SecretEdit(clear: true) : SecretEdit(value: UUID().uuidString)
        }
        let cleanupFailed = try document.save(draft, currentMic: nil, idle: true) { _ in
            fatalError("Unexpected microphone edit")
        }
        guard !cleanupFailed else { throw Failure.cleanup }
        let saved = try open()
        for key in Credential.allCases {
            if let old = key.reference(in: document.file.json), vault.read(old, for: key.rawValue) != nil {
                throw Failure.cleanup
            }
            let value = key.resolve(in: saved.file.json, environment: [:], store: vault)
            guard key.fileValue(in: saved.file.json) == nil,
                  clearing ? !saved.has(key) : saved.has(key) && value == draft.credentials[key]?.value
            else { throw Failure.persistence }
        }
        print("Keychain \(operation ?? "") verified")
    }
}
