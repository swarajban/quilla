import CoreFoundation
import Foundation

enum MCPTool: String, CaseIterable {
    case list = "list_meetings"
    case search = "search_meetings"
    case meeting = "get_meeting"
    case summary = "get_summary"
    case notes = "read_notes"
    case transcript = "read_transcript"
    case actions = "list_action_items"

    var listing: Bool { self == .list || self == .search || self == .actions }
    var maxLimit: Int { listing ? 50 : 16_000 }
    var defaultLimit: Int { listing ? 25 : 4000 }
    private var help: String {
        switch self {
        case .list: "List local meetings newest first. Use the returned IDs in this session."
        case .search: "Find all word prefixes across titles, summaries, notes and transcripts. Returns excerpts."
        case .meeting: "Read a meeting with its full transcript and summary (8 MiB maximum). Prefer paged reads."
        case .summary: "Read saved Markdown summary text. Null means none; never generates one."
        case .notes: "Read the person's own Markdown notes. Null means none."
        case .transcript: "Read original timestamped speaker turns as text."
        case .actions: "List saved action items with meeting metadata, newest first. Dates are verbatim."
        }
    }

    var inputs: MCPObject {
        var fields: MCPObject = [:]
        if self != .meeting {
            fields["limit"] = ["type": "integer", "minimum": 1, "maximum": maxLimit, "default": defaultLimit]
            fields["offset"] = ["type": "integer", "minimum": 0, "default": 0]
        }
        if listing {
            fields["source"] = ["type": "string", "enum": ["mac", "ios"]]
            for key in ["from", "before"] { fields[key] = ["type": "string", "format": "date-time"] }
            if self == .search { fields["query"] = ["type": "string", "minLength": 1, "maxLength": 200] }
        } else {
            fields["id"] = ["type": "string", "format": "uuid"]
        }
        return fields
    }

    func definition(notice: String) -> MCPObject {
        func object(_ fields: MCPObject, required: [String]? = nil) -> MCPObject {
            ["type": "object", "properties": fields, "additionalProperties": false,
             "required": required ?? fields.keys.sorted()]
        }
        let string = ["type": "string"], integer = ["type": "integer"]
        let text = ["type": ["string", "null"]], next = ["type": ["integer", "null"]]
        var meta: MCPObject = ["id": string, "title": string, "startedAt": string, "durationMs": integer,
                               "source": ["type": "string", "enum": ["mac"]]]
        let output: MCPObject
        switch self {
        case .search, .list:
            if self == .search { meta["excerpt"] = string }
            output = object(["meetings": ["type": "array", "items": object(meta)], "nextOffset": next])
        case .actions:
            let action = object(["meeting": object(meta), "text": string, "owner": string, "due": string],
                                required: ["meeting", "text"])
            output = object(["actionItems": ["type": "array", "items": action], "nextOffset": next])
        case .meeting:
            meta["transcript"] = string
            meta["summary"] = text
            output = object(meta)
        default:
            meta["text"] = text
            meta["offset"] = integer
            meta["nextOffset"] = next
            output = object(meta)
        }
        let required = listing ? (self == .search ? ["query"] : []) : ["id"]
        let units = listing ? "Filter by UTC start (from inclusive, before exclusive)." : "Offsets count Unicode code points."
        let paging = self == .meeting ? "" : "\(units) Pass nextOffset as offset until null. "
        return ["name": rawValue, "description": "\(help) \(paging)\(notice)",
                "inputSchema": object(inputs, required: required), "outputSchema": output,
                "annotations": ["readOnlyHint": true, "destructiveHint": false, "openWorldHint": false]]
    }
}

struct MCPArguments {
    let limit: Int
    let offset: Int
    let source: String?
    let from: Date?
    let before: Date?
    let id: String?
    let query: String

    static func integer(_ value: Any) -> Int? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        return number as? Int
    }

    static func date(_ raw: String) -> Date? {
        guard raw.hasSuffix("Z") || raw.hasSuffix("+00:00") else { return nil }
        return (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(raw))
            ?? (try? Date.ISO8601FormatStyle().parse(raw))
    }

    init(tool: MCPTool, input: MCPObject) throws {
        let fields = tool.inputs
        guard input.keys.allSatisfy({ fields[$0] != nil }) else { throw MCPFailure.arguments }
        func timestamp(_ key: String) throws -> Date? {
            guard let value = input[key] else { return nil }
            guard let raw = value as? String, let date = Self.date(raw) else { throw MCPFailure.arguments }
            return date
        }
        guard let limit = Self.integer(input["limit"] ?? tool.defaultLimit), (1...tool.maxLimit).contains(limit),
              let offset = Self.integer(input["offset"] ?? 0), (0...9_007_199_254_740_991).contains(offset) else {
            throw MCPFailure.arguments
        }
        self.limit = limit
        self.offset = offset
        from = try timestamp("from")
        before = try timestamp("before")
        source = input["source"] as? String
        if input["source"] != nil && source != "mac" && source != "ios" { throw MCPFailure.arguments }
        id = input["id"] as? String
        if !tool.listing {
            guard let id, UUID(uuidString: id)?.uuidString.lowercased() == id else { throw MCPFailure.arguments }
        }
        query = (input["query"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if tool == .search && (query.isEmpty || query.utf16.count > 200 || query.contains("\0")) {
            throw MCPFailure.arguments
        }
    }
}
