import ArgumentParser
import Foundation

struct MCPCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "mcp",
        abstract: "Serve a read-only local library to a trusted agent over standard input and output."
    )

    @Option(help: "Text destination used by the agent: anthropic or xai. Only matching pins are shared.")
    var provider: String

    @Option(help: "Explicit local recordings directory (absolute path or ~/…).")
    var out: String

    @Flag(help: "Also allow this agent and provider to read older meetings without a text pin.")
    var includeOlder = false

    func run() throws {
        guard !MacKeychain.sandboxed else {
            throw ValidationError("Local MCP requires the unsandboxed Quilla build.")
        }
        guard MeetingPolicy.textProviders.contains(provider) else {
            throw ValidationError("Specify the agent's text provider: anthropic or xai.")
        }
        let path = (out as NSString).expandingTildeInPath
        guard path.hasPrefix("/"), !path.hasPrefix("//") else {
            throw ValidationError("Use an absolute local recordings directory.")
        }
        let root = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
        guard MCPLibrary.isLocalDirectory(root) else {
            throw ValidationError("The recordings directory must be local, readable and not a symbolic link.")
        }
        let library = MCPLibrary(root: root, provider: provider, includeOlder: includeOlder)
        MCPServer(library: library).serve()
    }
}
