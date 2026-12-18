import XCTest
@testable import ActvtSessionParsers

/// #105: what a session exchanged with other sessions, leaving out its own
/// subagents. Inputs copied from real transcripts on mac-bar (2026-12-11).
final class SessionMessagesTests: XCTestCase {

    private let at = Date(timeIntervalSince1970: 1_765_461_060)

    private func send(_ uuid: String, _ input: String) -> AgentTurn {
        .assistant(recordUUID: uuid, blocks: [.toolUse(id: "t-" + uuid, name: "SendMessage", input: input)], timestamp: at)
    }

    func testSentAndReceivedInOrderWithoutSubagents() {
        let transcript = AgentTranscript(
            sessionId: "s", agentKind: .claudeCode, projectPath: "/p",
            turns: [
                .user(recordUUID: "u1", text: "answer whoever writes", timestamp: at),
                .message(recordUUID: "m1", from: .session("t101b-8c"), text: "hello from t101b, the build is green.", timestamp: at),
                send("a1", #"{"to":"t101b-8c","message":"got it, thanks","recipient":"t101b-8c","recipient_kind":"name"}"#),
                send("a2", #"{"to":"ae45ccde421eef5c4","message":"thanks, all done","recipient_kind":"agent"}"#),
                .message(recordUUID: "m2", from: .subagent, text: "pong", timestamp: at),
                .assistant(recordUUID: "a3", blocks: [.toolUse(id: "t3", name: "Bash", input: #"{"command":"ls"}"#)], timestamp: at),
            ],
            toolResultsByID: [:])
        let messages = SessionMessages(transcript)
        XCTAssertEqual(messages.messages.map(\.recordUUID), ["m1", "a1"])
        XCTAssertEqual(messages.messages.map(\.direction), [.received, .sent])
        XCTAssertEqual(messages.messages.map(\.peer), ["t101b-8c", "t101b-8c"])
        XCTAssertEqual(messages.sentCount, 1)
        XCTAssertEqual(messages.receivedCount, 1)
    }

    /// Sent to the other session's socket, which its own messages name
    /// (a real exchange on mac-bar, 2026-12-14): both directions read by name.
    func testAMessageSentToAnAddressReadsByTheName() {
        let address = "uds:/tmp/cc-socks/14681.sock"
        let transcript = AgentTranscript(
            sessionId: "s", agentKind: .claudeCode, projectPath: "/p",
            turns: [
                .message(recordUUID: "m1", from: .session("Counting test with loopb session"), text: "1", timestamp: at),
                send("a1", #"{"to":"uds:/tmp/cc-socks/14681.sock","recipient":"uds:/tmp/cc-socks/14681.sock","recipient_kind":"session","message":"2"}"#),
            ],
            toolResultsByID: [:],
            peerNames: [address: "Counting test with loopb session"])
        XCTAssertEqual(SessionMessages(transcript).messages.map(\.peer),
                       ["Counting test with loopb session", "Counting test with loopb session"])
    }

    /// B-103: a send whose result refused it (the other session had exited)
    /// isn't a message that was sent.
    func testARefusedSendIsLeftOut() {
        let transcript = AgentTranscript(
            sessionId: "s", agentKind: .claudeCode, projectPath: "/p",
            turns: [send("a1", #"{"to":"t101b-8c","message":"got it, thanks.","recipient":"t101b-8c","recipient_kind":"name"}"#),
                    send("a2", #"{"to":"t101b-8c","message":"still there?","recipient":"t101b-8c","recipient_kind":"name"}"#)],
            toolResultsByID: ["t-a1": ToolResult(content: #"{"success":false,"message":"No agent named 't101b-8c' is reachable."}"#, isError: true),
                              "t-a2": ToolResult(content: #"{"success":true}"#, isError: false)])
        XCTAssertEqual(SessionMessages(transcript).messages.map(\.recordUUID), ["a2"])
        XCTAssertEqual(SessionMessages(transcript).sentCount, 1)
    }

    func testASessionWithOnlySubagentTrafficHasNoMessages() {
        let transcript = AgentTranscript(
            sessionId: "s", agentKind: .claudeCode, projectPath: "/p",
            turns: [send("a1", #"{"to":"ae45ccde421eef5c4","message":"thanks","recipient_kind":"agent"}"#),
                    .message(recordUUID: "m1", from: .subagent, text: "pong", timestamp: at)],
            toolResultsByID: [:])
        XCTAssertTrue(SessionMessages(transcript).isEmpty)
    }
}
