import Foundation
import Testing
@testable import ACPCore

// MARK: JSON-RPC framing

@Test func parsesRequestNotificationAndResponse() throws {
    #expect(try JSONRPC.parse(line: #"{"jsonrpc":"2.0","id":7,"method":"initialize","params":{"protocolVersion":2}}"#)
        == .request(id: 7, method: "initialize", params: ["protocolVersion": 2]))
    #expect(try JSONRPC.parse(line: #"{"jsonrpc":"2.0","id":"a-1","method":"session/new"}"#)
        == .request(id: "a-1", method: "session/new", params: [:]))
    #expect(try JSONRPC.parse(line: #"{"jsonrpc":"2.0","method":"session/cancel","params":{"sessionId":"s"}}"#)
        == .notification(method: "session/cancel", params: ["sessionId": "s"]))
    #expect(try JSONRPC.parse(line: #"{"jsonrpc":"2.0","id":3,"result":{"outcome":"selected"}}"#)
        == .response(id: 3, result: ["outcome": "selected"], error: nil))
}

@Test func rejectsLinesThatAreNotMessages() {
    #expect(throws: JSONRPC.ParseError.self) { try JSONRPC.parse(line: "not json") }
    #expect(throws: JSONRPC.ParseError.self) { try JSONRPC.parse(line: "[1,2]") }
    #expect(throws: JSONRPC.ParseError.self) { try JSONRPC.parse(line: #"{"jsonrpc":"2.0","id":1}"#) }
}

@Test func encodesOneLinePerMessageAndKeepsIdsExact() throws {
    let message = JSONRPC.notification(method: "session/update", params: [
        "sessionId": "s",
        "update": ["sessionUpdate": "agent_message_chunk", "content": ["type": "text", "text": "line one\nline two"]]
    ])
    let line = String(decoding: JSONRPC.encodeLine(message), as: UTF8.self)
    #expect(!line.contains("\n"))
    #expect(try JSONRPC.parse(line: line) == .notification(method: "session/update", params: message["params"]!))

    let reply = String(decoding: JSONRPC.encodeLine(JSONRPC.result(id: 12, ["stopReason": "end_turn"])), as: UTF8.self)
    #expect(reply == #"{"id":12,"jsonrpc":"2.0","result":{"stopReason":"end_turn"}}"#)
    let failure = String(decoding: JSONRPC.encodeLine(JSONRPC.error(id: "x", code: -32601, message: "nope")), as: UTF8.self)
    #expect(failure == #"{"error":{"code":-32601,"message":"nope"},"id":"x","jsonrpc":"2.0"}"#)
}

// MARK: Path confinement and tools

/// A project folder with a sibling secret outside it and a symlink pointing at that secret.
private func makeProject() throws -> (workspace: Workspace, base: String) {
    let base = NSTemporaryDirectory() + "apple-fm-acp-tests-" + UUID().uuidString
    let fm = FileManager.default
    try fm.createDirectory(atPath: base + "/project/Sources/App", withIntermediateDirectories: true)
    try fm.createDirectory(atPath: base + "/project/Tests", withIntermediateDirectories: true)
    try fm.createDirectory(atPath: base + "/project/node_modules/pkg", withIntermediateDirectories: true)
    try "TOP SECRET Widget".write(toFile: base + "/secret.txt", atomically: true, encoding: .utf8)
    try (1...300).map { "line \($0)" }.joined(separator: "\n").write(toFile: base + "/project/long.txt", atomically: true, encoding: .utf8)
    try "import Foundation\n\nstruct Widget {\n    let id: Int\n}\n".write(toFile: base + "/project/Sources/App/Widget.swift", atomically: true, encoding: .utf8)
    try "let w = Widget(id: 1)\n".write(toFile: base + "/project/Tests/AWidgetTests.swift", atomically: true, encoding: .utf8)
    try "class Widget {}\n".write(toFile: base + "/project/node_modules/pkg/index.js", atomically: true, encoding: .utf8)
    try fm.createSymbolicLink(atPath: base + "/project/link.txt", withDestinationPath: base + "/secret.txt")
    try fm.createSymbolicLink(atPath: base + "/project/outside", withDestinationPath: base)
    return (try Workspace(root: base + "/project"), base)
}

@Test func pathsStayInsideTheWorkingDirectory() throws {
    let (workspace, base) = try makeProject()
    defer { try? FileManager.default.removeItem(atPath: base) }

    #expect(try workspace.resolve(".") == workspace.root)
    #expect(try workspace.resolve("") == workspace.root)
    #expect(try workspace.resolve("Sources/App/Widget.swift") == workspace.root + "/Sources/App/Widget.swift")
    #expect(try workspace.resolve(workspace.root + "/long.txt") == workspace.root + "/long.txt")
    #expect(try workspace.resolve("Sources/../long.txt") == workspace.root + "/long.txt")

    for escape in ["../secret.txt", "Sources/../../secret.txt", "/etc/passwd", "link.txt", "outside/secret.txt", "../missing", "~/.ssh/id_rsa"] {
        #expect(throws: WorkspaceError.self, "\(escape) must be rejected") { try workspace.resolve(escape) }
        #expect(throws: WorkspaceError.self) { try FileTools.readFile(workspace, path: escape, startLine: nil, endLine: nil) }
    }
    #expect(throws: WorkspaceError.outsideWorkspace("../secret.txt")) { try workspace.resolve("../secret.txt") }
    #expect(throws: WorkspaceError.notFound("nope.txt")) { try workspace.resolve("nope.txt") }
    #expect(throws: WorkspaceError.self) { try FileTools.listDir(workspace, path: "..") }
    #expect(throws: WorkspaceError.self) { try FileTools.grep(workspace, pattern: "SECRET", path: "..") }
}

@Test func readFileReturnsACappedNumberedRange() throws {
    let (workspace, base) = try makeProject()
    defer { try? FileManager.default.removeItem(atPath: base) }

    let top = try FileTools.readFile(workspace, path: "long.txt", startLine: nil, endLine: nil).text
    #expect(top.hasPrefix("long.txt lines 1-120 of 300:\n1: line 1\n"))
    #expect(top.contains("startLine 121"))
    #expect(top.count <= FileTools.maxResultCharacters)

    let middle = try FileTools.readFile(workspace, path: "long.txt", startLine: 290, endLine: 999).text
    #expect(middle == "long.txt lines 290-300 of 300:\n" + (290...300).map { "\($0): line \($0)" }.joined(separator: "\n"))
    #expect(throws: WorkspaceError.self) { try FileTools.readFile(workspace, path: "Sources", startLine: nil, endLine: nil) }
}

@Test func grepRanksDefinitionsFirstAndSkipsIgnoredFoldersAndSymlinks() throws {
    let (workspace, base) = try makeProject()
    defer { try? FileManager.default.removeItem(atPath: base) }

    let output = try FileTools.grep(workspace, pattern: "Widget", path: nil)
    let rows = output.text.split(separator: "\n").dropFirst()
    #expect(rows.first == "Sources/App/Widget.swift:3: struct Widget {")
    #expect(rows.contains("Tests/AWidgetTests.swift:1: let w = Widget(id: 1)"))
    #expect(!output.text.contains("node_modules"))
    #expect(!output.text.contains("SECRET"))
    #expect(output.location?.path == workspace.root + "/Sources/App/Widget.swift")
    #expect(output.location?.line == 3)

    #expect(try FileTools.grep(workspace, pattern: "Widget", path: "Sources/App/Widget.swift").text.contains("Widget.swift:3: struct Widget {"))
    #expect(try FileTools.grep(workspace, pattern: "widget {", path: nil).text.contains("case-insensitive"))
    #expect(try FileTools.grep(workspace, pattern: "Nonexistent", path: nil).text.hasPrefix("No matches"))
}

@Test func listDirMarksFolders() throws {
    let (workspace, base) = try makeProject()
    defer { try? FileManager.default.removeItem(atPath: base) }
    let text = try FileTools.listDir(workspace, path: ".").text
    #expect(text.hasPrefix("Contents of .:\n"))
    #expect(text.contains("\nSources/\n"))
    #expect(text.contains("\nlong.txt"))
}
