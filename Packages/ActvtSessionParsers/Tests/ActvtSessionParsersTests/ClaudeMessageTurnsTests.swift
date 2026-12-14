import XCTest
@testable import ActvtSessionParsers

/// #105, part 2: the responses a turn another session's message started,
/// up to the next record that opens a turn. Record shapes copied from real
/// transcripts (Claude Code 2.1.345), the text shortened.
final class ClaudeMessageTurnsTests: XCTestCase {

    private var root: URL!
    private var project: URL { root.appendingPathComponent("-Users-x-t101a", isDirectory: true) }

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("actvt-message-turns-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func at(_ second: Int) -> String { String(format: "2026-12-11T14:51:%02d.000Z", second) }

    private func prompt(_ uuid: String, _ second: Int, extra: [String: Any] = [:], text: String = "hi") -> [String: Any] {
        ["type": "user", "uuid": uuid, "timestamp": at(second), "isSidechain": false, "cwd": "/Users/x/t101a",
         "message": ["role": "user", "content": [["type": "text", "text": text]]]].merging(extra) { $1 }
    }

    private func message(_ uuid: String, _ second: Int, from name: String) -> [String: Any] {
        prompt(uuid, second, extra: ["isMeta": true, "turnOrigin": "peer",
                                     "origin": ["kind": "peer", "from": "uds:/tmp/x.sock"]],
               text: "<cross-session-message from=\"uds:/tmp/x.sock\" from-name=\"\(name)\">\nping\n</cross-session-message>")
    }

    private func response(_ uuid: String, _ second: Int, id: String, input: Int) -> [String: Any] {
        ["type": "assistant", "uuid": uuid, "timestamp": at(second), "isSidechain": false,
         "message": ["id": id, "model": "claude-haiku-4-5", "role": "assistant",
                     "content": [["type": "text", "text": "ok"]],
                     "usage": ["input_tokens": input, "output_tokens": 1]]]
    }

    private func write(_ records: [[String: Any]], to url: URL) throws {
        let lines = try records.map { String(decoding: try JSONSerialization.data(withJSONObject: $0), as: UTF8.self) }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: url)
    }

    private func turns() async throws -> [SessionMessageTurn] {
        let source = ClaudeCodeSessionSource(rootURL: root)
        _ = try await source.listSessionRefs()
        return try await source.messageTurns(of: "s1")
    }

    func testATurnRunsFromItsMessageToTheNextTurnAndTakesItsSubagents() async throws {
        try write([
            prompt("u0", 0),
            response("a0", 1, id: "r0", input: 1),                       // the person's turn
            message("m1", 2, from: "t101b-8c"),
            response("a1", 3, id: "r1", input: 10),
            ["type": "system", "subtype": "compact_boundary", "uuid": "c1", "timestamp": at(4),
             "content": "Conversation compacted"],                         // mid-turn: the turn goes on
            response("a2", 5, id: "r2", input: 20),
            response("a2b", 5, id: "r2", input: 20),                      // the same response's next block
            prompt("n1", 6, extra: ["turnOrigin": "task-notification", "origin": ["kind": "task-notification"]],
                   text: "<task-notification>done</task-notification>"),
            response("a3", 7, id: "r3", input: 1000),                     // the notice's turn
            message("m2", 8, from: "api-worker"),
            response("a4", 9, id: "r4", input: 30),
        ], to: project.appendingPathComponent("s1.jsonl"))
        var sub = response("s1a", 5, id: "rs", input: 40)
        sub["isSidechain"] = true
        try write([sub], to: project.appendingPathComponent("s1/subagents/agent-abc.jsonl"))

        let got = try await turns()
        XCTAssertEqual(got.map(\.recordUUID), ["m1", "m2"])
        XCTAssertEqual(got.map(\.peer), ["t101b-8c", "api-worker"])
        XCTAssertEqual(got[0].responses.map(\.inputTokens), [10, 20, 40])
        XCTAssertEqual(got[0].responses.last?.subagent, true)
        XCTAssertEqual(got[1].responses.map(\.inputTokens), [30])
    }

    func testASubagentsReportIsNotAMessageTurn() async throws {
        try write([
            prompt("m1", 0, extra: ["isMeta": true, "turnOrigin": "peer",
                                    "origin": ["kind": "peer", "from": "abc", "senderTaskId": "abc"]],
                   text: "<agent-message from=\"abc\">\nreport\n</agent-message>"),
            response("a1", 1, id: "r1", input: 10),
        ], to: project.appendingPathComponent("s1.jsonl"))
        let got = try await turns()
        XCTAssertTrue(got.isEmpty)
    }
}
