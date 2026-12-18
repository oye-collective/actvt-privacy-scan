import XCTest
@testable import ActvtSessionParsers

/// B-100: only what the person typed is their prompt. Claude Code marks the
/// text it writes itself (`isMeta`, `origin.kind`, `turnOrigin`,
/// `isCompactSummary`); the record shapes below are copied from real
/// transcripts (Claude Code 2.1.332-2.1.345), with the text shortened.
final class ClaudePromptAuthorTests: XCTestCase {

    private func parse(_ extra: String, text: String = "hello") -> ClaudeTranscriptParser.ParsedRecord? {
        let line = #"{"type":"user","uuid":"u1","timestamp":"2026-12-11T12:47:33Z","isSidechain":false,"#
            + extra + #""message":{"role":"user","content":[{"type":"text","text":"\#(text)"}]}}"#
        return ClaudeTranscriptParser.parseLine(Data(line.utf8))
    }

    private func notice(_ record: ClaudeTranscriptParser.ParsedRecord?) -> String? {
        if case let .systemNotification(_, subtype, _, _, _)? = record { return subtype }
        return nil
    }

    private func message(_ record: ClaudeTranscriptParser.ParsedRecord?) -> (MessageSender, String, String?)? {
        if case let .message(_, sender, address, text, _)? = record { return (sender, text, address) }
        return nil
    }

    private func isPrompt(_ record: ClaudeTranscriptParser.ParsedRecord?) -> Bool {
        if case .userText? = record { return true }
        return false
    }

    // MARK: - The person's prompts stay prompts

    func testAnUnmarkedPromptIsThePersons() {
        XCTAssertTrue(isPrompt(parse("")))
    }

    func testAPromptMarkedHumanOrSdkIsThePersons() {
        XCTAssertTrue(isPrompt(parse(#""origin":{"kind":"human"},"turnOrigin":"human","#)))
        XCTAssertTrue(isPrompt(parse(#""turnOrigin":"sdk","#)))
    }

    // MARK: - What Claude Code injects is hidden, as Claude Code hides it

    func testASkillsBodyIsNotAPrompt() {
        XCTAssertNil(parse(#""isMeta":true,"#, text: "Base directory for this skill: /Users/oye/sse/b100/.claude/skills/pack-list"))
    }

    func testALoopWakeupNoteIsNotAPrompt() {
        XCTAssertNil(parse(#""isMeta":true,"#, text: "[3 prior /loop wakeups found nothing actionable]"))
    }

    // MARK: - Turns something else started are notices

    func testATaskNotificationIsANotice() {
        XCTAssertEqual(notice(parse(#""origin":{"kind":"task-notification"},"turnOrigin":"task_notification","#,
                                    text: "<task-notification>done</task-notification>")), "task-notification")
        XCTAssertEqual(notice(parse(#""turnOrigin":"task_notification","#)), "task_notification")
    }

    private func noticeText(_ record: ClaudeTranscriptParser.ParsedRecord?) -> String? {
        if case let .systemNotification(_, _, text, _, _)? = record { return text }
        return nil
    }

    /// B-102: a task notification reads as its summary and its result (or a
    /// monitor's event), without the ids, output path, note and usage.
    func testATaskNotificationReadsAsItsSummaryAndResult() {
        let origin = #""origin":{"kind":"task-notification"},"turnOrigin":"task_notification","#
        let agent = #"<task-notification>\n<task-id>ae45ccde421eef5c4</task-id>\n<tool-use-id>toolu_01C</tool-use-id>\n"#
            + #"<output-file>/private/tmp/t/ae45.output</output-file>\n<status>completed</status>\n"#
            + #"<summary>Agent \"Reply with pong\" finished</summary>\n<note>A task-notification fires each time.</note>\n"#
            + #"<result>pong</result>\n<usage><subagent_tokens>11074</subagent_tokens></usage>\n</task-notification>"#
        XCTAssertEqual(noticeText(parse(origin, text: agent)), "Agent \"Reply with pong\" finished\n\npong")

        let monitor = #"<task-notification>\n<task-id>bic</task-id>\n<summary>Monitor event: \"ticks\"</summary>\n"#
            + #"<event>r1 hitches=2</event>\n</task-notification>"#
        XCTAssertEqual(noticeText(parse(origin, text: monitor)), "Monitor event: \"ticks\"\n\nr1 hitches=2")

        let command = #"<task-notification>\n<task-id>b1</task-id>\n<status>failed</status>\n"#
            + #"<summary>Background command \"Build\" failed with exit code 1</summary>\n</task-notification>"#
        XCTAssertEqual(noticeText(parse(origin, text: command)), "Background command \"Build\" failed with exit code 1")
    }

    func testAnUnrecognisedTaskNotificationIsKeptWhole() {
        let origin = #""origin":{"kind":"task-notification"},"#
        XCTAssertEqual(noticeText(parse(origin, text: "<task-notification>done</task-notification>")),
                       "<task-notification>done</task-notification>")
        XCTAssertEqual(noticeText(parse(origin, text: "see <summary>x</summary> above")), "see <summary>x</summary> above")
    }

    func testAScheduledWakeupIsANotice() {
        XCTAssertEqual(notice(parse(#""turnOrigin":"scheduled","#)), "scheduled")
    }

    func testAnotherSessionsMessageIsAMessage() {
        let extra = #""isMeta":true,"origin":{"kind":"peer","from":"uds:/run/user/1000/cc-socks/1948254.sock","verifiedPeerPid":1948254},"turnOrigin":"peer","#
        XCTAssertEqual(message(parse(extra, text: "Another Claude session sent a message:"))?.0, .session(nil))
    }

    func testASubagentsReportIsAMessageFromASubagent() {
        let extra = #""isMeta":true,"origin":{"kind":"peer","from":"ad4bd2f3fba414dd9","senderTaskId":"ad4bd2f3fba414dd9"},"turnOrigin":"peer","#
        XCTAssertEqual(message(parse(extra, text: "[Subagent hand-back] report"))?.0, .subagent)
    }

    private func received(_ extra: String, text: String) -> (MessageSender, String, String?)? {
        var record = try! JSONSerialization.jsonObject(with: Data(("{" + extra.dropLast() + "}").utf8)) as! [String: Any]
        record.merge(["type": "user", "uuid": "u1", "timestamp": "2026-12-11T12:47:33Z", "isSidechain": false,
                      "message": ["role": "user", "content": [["type": "text", "text": text]]]]) { $1 }
        let line = try! JSONSerialization.data(withJSONObject: record)
        return message(ClaudeTranscriptParser.parseLine(line))
    }

    func testAnotherSessionsMessageIsLabelledWithItsSender() {
        let extra = #""isMeta":true,"origin":{"kind":"peer","from":"uds:/run/user/1000/cc-socks/1948254.sock"},"turnOrigin":"peer","#
        let text = "Another Claude session sent a message:\n<cross-session-message from=\"uds:/run/user/1000/cc-socks/1948254.sock\" from-name=\"senior-software-engineer-73\" from-mode=\"prompting\">\nComicverse SSE: I've released mac-bar.\n</cross-session-message>\n\nThis came from another Claude session, not the user."
        let got = received(extra, text: text)
        XCTAssertEqual(got?.0, .session("senior-software-engineer-73"))
        XCTAssertEqual(got?.1, "Comicverse SSE: I've released mac-bar.")
        // The address this session's own `SendMessage` calls may use for it.
        XCTAssertEqual(got?.2, "uds:/run/user/1000/cc-socks/1948254.sock")
    }

    func testASubagentsReportIsLabelledAndDedented() {
        let extra = #""isMeta":true,"origin":{"kind":"peer","from":"a011942c6a38f18f5","senderTaskId":"a011942c6a38f18f5"},"turnOrigin":"peer","#
        let text = "<agent-message from=\"a011942c6a38f18f5\">\n[Subagent hand-back] Your subagent finished. The report follows:\n  ## Triage\n  - two bugs\n</agent-message>\n\nThat \"other Claude session\" is your own subagent."
        let got = received(extra, text: text)
        XCTAssertEqual(got?.0, .subagent)
        XCTAssertEqual(got?.1, "## Triage\n- two bugs")
    }

    func testAnUnrecognisedPeerMessageIsKeptWhole() {
        let extra = #""origin":{"kind":"peer"},"#
        let got = received(extra, text: "plain words")
        XCTAssertEqual(got?.0, .session(nil))
        XCTAssertEqual(got?.1, "plain words")
        XCTAssertNil(got?.2)
    }

    func testACompactionSummaryIsANotice() {
        XCTAssertEqual(notice(parse(#""isCompactSummary":true,"isVisibleInTranscriptOnly":true,"#,
                                    text: "This session is being continued from a previous conversation")), "compact_summary")
    }

    // MARK: - Tool results are untouched

    func testToolResultsInAMetaRecordStillArrive() {
        let line = #"{"type":"user","uuid":"u2","timestamp":"2026-12-11T12:47:33Z","isMeta":true,"message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"t1","content":"ok"}]}}"#
        guard case let .userToolResults(_, results, _, _)? = ClaudeTranscriptParser.parseLine(Data(line.utf8)) else {
            return XCTFail("tool results dropped")
        }
        XCTAssertEqual(results.first?.toolUseID, "t1")
    }
}

/// B-100's neighbour: a session whose only text Claude Code wrote (a skill
/// started with `claude -p "/pack-list"`) still has its project, from the
/// records it does have, as the metrics index already reads it.
final class ClaudeSummaryProjectTests: XCTestCase {

    private var root: URL!
    private var project: URL { root.appendingPathComponent("-Users-x-b100", isDirectory: true) }

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("actvt-summary-project-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    func testASessionStartedBySkillKeepsItsProject() async throws {
        let records: [[String: Any]] = [
            ["type": "user", "uuid": "u0", "timestamp": "2026-12-11T12:47:33.000Z", "isSidechain": false,
             "cwd": "/Users/x/b100", "gitBranch": "HEAD", "turnOrigin": "sdk",
             "message": ["role": "user", "content": "<command-message>pack-list</command-message>\n<command-name>/pack-list</command-name>"]],
            ["type": "user", "uuid": "u1", "timestamp": "2026-12-11T12:47:33.000Z", "isSidechain": false, "isMeta": true,
             "cwd": "/Users/x/b100", "gitBranch": "HEAD",
             "message": ["role": "user", "content": [["type": "text", "text": "Base directory for this skill: /Users/x/b100/.claude/skills/pack-list"]]]],
            ["type": "assistant", "uuid": "a1", "timestamp": "2026-12-11T12:47:35.000Z", "isSidechain": false,
             "cwd": "/Users/x/b100", "gitBranch": "HEAD",
             "message": ["id": "msg_1", "model": "claude-haiku-5-5", "role": "assistant",
                         "content": [["type": "text", "text": "Hiking boots"]]]],
        ]
        let body = try records.map { String(decoding: try JSONSerialization.data(withJSONObject: $0), as: UTF8.self) }
        try Data((body.joined(separator: "\n") + "\n").utf8).write(to: project.appendingPathComponent("s1.jsonl"))

        let source = ClaudeCodeSessionSource(rootURL: root)
        _ = try await source.listSessionRefs()
        let summary = try await source.loadSummary(id: "s1")
        XCTAssertEqual(summary.projectPath, "/Users/x/b100")
        XCTAssertFalse(summary.title.hasPrefix("Base directory for this skill"), summary.title)
    }
}

/// B-100: a transcript knows the name each messaging session goes by, keyed by
/// the address its messages came from, because a `SendMessage` call may
/// address it either way. Record shape from a real transcript on mac-bar
/// (Claude Code 2.1.345, 2026-12-14), text shortened.
final class ClaudePeerNamesTests: XCTestCase {

    private var root: URL!
    private var project: URL { root.appendingPathComponent("-Users-x-loopb", isDirectory: true) }
    private let address = "uds:/tmp/cc-socks/14681.sock"

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("actvt-peer-names-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    func testAnArrivalNamesItsAddress() async throws {
        let text = "Another Claude session sent a message:\n<cross-session-message from=\"\(address)\" from-name=\"Counting test with loopb session\" from-mode=\"prompting\">\n1\n</cross-session-message>"
        let records: [[String: Any]] = [
            ["type": "user", "uuid": "u0", "timestamp": "2026-12-14T10:01:00.000Z", "isSidechain": false,
             "cwd": "/Users/x/loopb", "message": ["role": "user", "content": "count with the other session"]],
            ["type": "user", "uuid": "m1", "timestamp": "2026-12-14T10:01:05.000Z", "isSidechain": false, "isMeta": true,
             "cwd": "/Users/x/loopb", "origin": ["kind": "peer", "from": address], "turnOrigin": "peer",
             "message": ["role": "user", "content": [["type": "text", "text": text]]]],
        ]
        let body = try records.map { String(decoding: try JSONSerialization.data(withJSONObject: $0), as: UTF8.self) }
        try Data((body.joined(separator: "\n") + "\n").utf8).write(to: project.appendingPathComponent("s1.jsonl"))

        let source = ClaudeCodeSessionSource(rootURL: root)
        _ = try await source.listSessionRefs()
        let transcript = try await source.loadTranscript(id: "s1")
        XCTAssertEqual(transcript.peerNames, [address: "Counting test with loopb session"])
    }

    func testJoinedWindowsKeepEveryName() {
        func window(_ names: [String: String]) -> AgentTranscript {
            AgentTranscript(sessionId: "s", agentKind: .claudeCode, projectPath: "/p", turns: [],
                            toolResultsByID: [:], peerNames: names)
        }
        let joined = AgentTranscript.joining([window([address: "loopb"]), window(["uds:/tmp/cc-socks/2.sock": "api"])])
        XCTAssertEqual(joined?.peerNames, [address: "loopb", "uds:/tmp/cc-socks/2.sock": "api"])
    }
}
