import Foundation

typealias MCPObject = [String: Any]

enum MCPFailure: String, Error {
    case arguments = "Invalid tool arguments. Check the tool schema."
    case missing = "Meeting not found."
    case oversized = "Meeting too large. Use get_summary, read_notes or read_transcript in pages."
    case unavailable = "Library unavailable. Try again."
}

final class MCPServer {
    private let library: MCPLibrary
    private var initialized = false
    private let versions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]

    init(library: MCPLibrary) {
        self.library = library
    }

    func serve() {
        var line = Data()
        let limit = 64 * 1024
        while true {
            let chunk = FileHandle.standardInput.availableData
            if chunk.isEmpty { return }
            for byte in chunk {
                if byte != 10 {
                    if line.count <= limit { line.append(byte) }
                    continue
                }
                defer { line.removeAll(keepingCapacity: true) }
                let reply = line.count > limit ? error(-32600, "Request too large") : response(to: line)
                guard let reply, var bytes = try? JSONSerialization.data(withJSONObject: reply) else { continue }
                bytes.append(10)
                do { try FileHandle.standardOutput.write(contentsOf: bytes) }
                catch { return }
            }
        }
    }

    private func error(_ code: Int, _ message: String, id: Any = NSNull()) -> MCPObject {
        ["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message]]
    }

    func response(to data: Data) -> MCPObject? {
        guard let json = try? JSONSerialization.jsonObject(with: data, options: .fragmentsAllowed) else {
            return error(-32700, "Parse error")
        }
        guard let request = json as? MCPObject, request["jsonrpc"] as? String == "2.0",
              let method = request["method"] as? String else { return error(-32600, "Invalid request") }
        guard let id = request["id"] else { return nil }
        guard id is String || MCPArguments.integer(id) != nil else { return error(-32600, "Invalid request") }
        guard let params = (request["params"] ?? MCPObject()) as? MCPObject else {
            return error(-32602, "Invalid params", id: id)
        }
        let result: MCPObject
        switch method {
        case "initialize":
            guard !initialized, let version = params["protocolVersion"] as? String,
                  params["capabilities"] is MCPObject, params["clientInfo"] is MCPObject else {
                return error(-32602, "Invalid initialization", id: id)
            }
            initialized = true
            result = [
                "protocolVersion": versions.contains(version) ? version : versions[0],
                "capabilities": ["tools": ["listChanged": false]],
                "serverInfo": ["name": "quilla-local", "version": "1.0.0"],
                "instructions": library.notice
            ]
        case "ping": result = [:]
        case _ where !initialized: return error(-32002, "Not initialized", id: id)
        case "tools/list":
            result = ["tools": MCPTool.allCases.map { $0.definition(notice: library.notice) }]
        case "tools/call":
            guard let name = params["name"] as? String, let tool = MCPTool(rawValue: name),
                  let input = (params["arguments"] ?? MCPObject()) as? MCPObject else {
                return error(-32602, "Invalid tool call", id: id)
            }
            do {
                let args = try MCPArguments(tool: tool, input: input)
                let value = try library.call(tool, args)
                let bytes = try JSONSerialization.data(withJSONObject: value)
                guard bytes.count <= 8 * 1024 * 1024 else { throw MCPFailure.oversized }
                result = [
                    "structuredContent": value,
                    "content": [["type": "text", "text": String(decoding: bytes, as: UTF8.self)]]
                ]
            } catch {
                let message = (error as? MCPFailure ?? .unavailable).rawValue
                result = ["isError": true, "content": [["type": "text", "text": message]]]
            }
        default: return error(-32601, "Method not found", id: id)
        }
        return ["jsonrpc": "2.0", "id": id, "result": result]
    }
}
