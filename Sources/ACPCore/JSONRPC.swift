import Foundation

/// JSON-RPC 2.0 over newline-delimited JSON: one message per line, in both directions.
public enum JSONRPC {
    public enum Incoming: Equatable, Sendable {
        case request(id: JSONValue, method: String, params: JSONValue)
        case notification(method: String, params: JSONValue)
        /// A reply to a request this agent sent. Nothing sends one yet; `session/request_permission` will.
        case response(id: JSONValue, result: JSONValue?, error: JSONValue?)
    }

    public struct ParseError: Error, Equatable { public let message: String }

    public static let parseError = -32700
    public static let invalidRequest = -32600
    public static let methodNotFound = -32601
    public static let invalidParams = -32602
    public static let internalError = -32603

    /// Parse one line. Throws for anything that is not a JSON-RPC object.
    public static func parse(line: String) throws -> Incoming {
        guard let data = line.data(using: .utf8),
              let value = try? JSONDecoder().decode(JSONValue.self, from: data) else {
            throw ParseError(message: "not valid JSON")
        }
        guard case .object(let object) = value else { throw ParseError(message: "message is not an object") }
        let id = object["id"].flatMap { $0 == .null ? nil : $0 }
        if let method = object["method"]?.stringValue {
            let params = object["params"] ?? .object([:])
            if let id { return .request(id: id, method: method, params: params) }
            return .notification(method: method, params: params)
        }
        if let id, object["result"] != nil || object["error"] != nil {
            return .response(id: id, result: object["result"], error: object["error"])
        }
        throw ParseError(message: "message has neither a method nor a result")
    }

    public static func result(id: JSONValue, _ result: JSONValue) -> JSONValue {
        ["jsonrpc": "2.0", "id": id, "result": result]
    }

    public static func error(id: JSONValue, code: Int, message: String) -> JSONValue {
        ["jsonrpc": "2.0", "id": id, "error": ["code": .int(Int64(code)), "message": .string(message)]]
    }

    public static func request(id: JSONValue, method: String, params: JSONValue) -> JSONValue {
        ["jsonrpc": "2.0", "id": id, "method": .string(method), "params": params]
    }

    public static func notification(method: String, params: JSONValue) -> JSONValue {
        ["jsonrpc": "2.0", "method": .string(method), "params": params]
    }

    /// One line, no trailing newline. JSON string escaping keeps embedded newlines off the wire.
    public static func encodeLine(_ message: JSONValue) -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes, .sortedKeys]
        return (try? encoder.encode(message)) ?? Data("{}".utf8)
    }
}
