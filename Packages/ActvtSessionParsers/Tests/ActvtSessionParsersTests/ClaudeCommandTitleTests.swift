//
//  ClaudeCommandTitleTests.swift
//  ActvtSessionParsersTests
//

import XCTest
@testable import ActvtSessionParsers

/// A session started with a slash command and nothing typed after it, the
/// shape of every headless `claude -p "/skill"` run, which writes no
/// `ai-title` (B-101). Its title is the command, as Claude Code shows it,
/// not the session's id.
final class ClaudeCommandTitleTests: XCTestCase {

    private var root: URL!
    private var project: URL { root.appendingPathComponent("-Users-x-proj", isDirectory: true) }

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("actvt-command-title-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func write(_ records: [[String: Any]], id: String) throws {
        let body = try records.map { String(decoding: try JSONSerialization.data(withJSONObject: $0), as: UTF8.self) }
        try Data((body.joined(separator: "\n") + "\n").utf8)
            .write(to: project.appendingPathComponent("\(id).jsonl"))
    }

    private func user(_ uuid: String, _ text: String, meta: Bool = false) -> [String: Any] {
        var record: [String: Any] = [
            "type": "user", "uuid": uuid, "timestamp": "2026-12-11T08:00:00.000Z", "isSidechain": false,
            "cwd": "/Users/x/proj", "gitBranch": "main",
            "message": ["role": "user", "content": text]]
        if meta { record["isMeta"] = true }
        return record
    }

    private let echo = "<command-message>pack-list</command-message>\n<command-name>/pack-list</command-name>\n<command-args>three days</command-args>"
    private var skillBody: [String: Any] { user("u2", "Base directory for this skill: /Users/x/proj/.claude/skills/pack-list", meta: true) }
    private let reply: [String: Any] = [
        "type": "assistant", "uuid": "a1", "timestamp": "2026-12-11T08:00:05.000Z", "isSidechain": false,
        "message": ["model": "claude-haiku-4-5", "role": "assistant", "content": [["type": "text", "text": "ok"]]]]

    private func summary(_ id: String) async throws -> AgentSessionSummary {
        let source = ClaudeCodeSessionSource(rootURL: root)
        _ = try await source.listSessionRefs()
        return try await source.loadSummary(id: id)
    }

    func testACommandOnlySessionIsTitledByItsCommand() async throws {
        try write([user("u1", echo), skillBody, reply], id: "s1")
        let s = try await summary("s1")
        XCTAssertEqual(s.title, "/pack-list three days")
    }

    /// Every loop starts this way, and the Loops card keeps one loop per
    /// project: a command whose skill text is Claude Code's own (`isMeta`)
    /// still names its project, from the command's working directory (B-117).
    func testACommandOnlySessionKeepsItsProject() async throws {
        try write([user("u1", echo), skillBody, reply], id: "s4")
        let s = try await summary("s4")
        XCTAssertEqual(s.projectPath, "/Users/x/proj")
        XCTAssertEqual(s.gitBranch, "main")
    }

    func testAPromptOrAnAITitleStillWins() async throws {
        try write([user("u1", echo), skillBody, reply, user("u3", "now for a week")], id: "s2")
        let typed = try await summary("s2")
        XCTAssertEqual(typed.title, "now for a week")

        try write([user("u1", echo), skillBody, reply, ["type": "ai-title", "aiTitle": "Packing list"]], id: "s3")
        let titled = try await summary("s3")
        XCTAssertEqual(titled.title, "Packing list")
    }

    func testOnlyACommandTheTypedEchoBecomesACommand() throws {
        func parse(_ record: [String: Any]) throws -> ClaudeTranscriptParser.ParsedRecord? {
            ClaudeTranscriptParser.parseLine(try JSONSerialization.data(withJSONObject: record))
        }
        guard case let .command(_, text, _, cwd, _, isSidechain)? = try parse(user("u1", echo)) else {
            return XCTFail("a command echo should parse as the command")
        }
        XCTAssertEqual(text, "/pack-list three days")
        XCTAssertEqual(cwd, "/Users/x/proj")
        XCTAssertFalse(isSidechain)

        let bare = "<command-name>/clear</command-name>\n<command-message>clear</command-message>\n<command-args></command-args>"
        guard case let .command(_, clear, _, _, _, _)? = try parse(user("u4", bare)) else {
            return XCTFail("a command with no arguments should parse too")
        }
        XCTAssertEqual(clear, "/clear")

        XCTAssertNil(try parse(user("u5", "<local-command-stdout>Set model to haiku</local-command-stdout>")),
                     "a command's output is not a command")
        XCTAssertNil(try parse(user("u6", "<local-command-caveat>Caveat: …</local-command-caveat>")))
        XCTAssertNil(try parse(user("u7", echo, meta: true)), "an echo Claude Code wrote itself is not the person's")
    }
}
