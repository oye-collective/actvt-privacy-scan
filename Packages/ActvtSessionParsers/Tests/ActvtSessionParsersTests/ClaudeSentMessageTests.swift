import XCTest
@testable import ActvtSessionParsers

/// #105: a `SendMessage` call reads as the message it sent. Inputs copied
/// from real transcripts (Claude Code 2.1.345 on mac-bar, 2.1.33x on dgx).
final class ClaudeSentMessageTests: XCTestCase {

    func testAMessageToASubagentNamesItByItsShortId() throws {
        let input = #"{"to":"ae45ccde421eef5c4","message":"thanks, all done","type":"message","recipient":"ae45ccde421eef5c4","recipient_kind":"agent","content":"thanks, all done"}"#
        let sent = try XCTUnwrap(ClaudeSentMessage(toolName: "SendMessage", input: input))
        XCTAssertTrue(sent.toSubagent)
        XCTAssertEqual(sent.recipient, "ae45ccd")
        XCTAssertEqual(sent.text, "thanks, all done")
        XCTAssertNil(sent.summary)
    }

    func testAMessageToAnotherSessionNamesTheSession() throws {
        let input = #"{"to":"senior-software-engineer-73","summary":"mac-bar is free","message":"I've released mac-bar.","recipient":"senior-software-engineer-73","recipient_kind":"name"}"#
        let sent = try XCTUnwrap(ClaudeSentMessage(toolName: "SendMessage", input: input))
        XCTAssertFalse(sent.toSubagent)
        XCTAssertEqual(sent.recipient, "senior-software-engineer-73")
        XCTAssertEqual(sent.summary, "mac-bar is free")
    }

    func testAnOlderCallWithOnlyToAndMessageReads() throws {
        let sent = try XCTUnwrap(ClaudeSentMessage(toolName: "SendMessage", input: #"{"to":"reviewer","message":"done"}"#))
        XCTAssertEqual(sent.recipient, "reviewer")
        XCTAssertEqual(sent.text, "done")
    }

    func testAMessageToASessionsAddressReadsByTheNameItsMessagesGive() throws {
        // Claude Code 2.1.345 addressed the peer by its socket (mac-bar, 2026-12-14).
        let input = #"{"to":"uds:/tmp/cc-socks/14681.sock","recipient":"uds:/tmp/cc-socks/14681.sock","recipient_kind":"session","message":"2","summary":"Reply with 2"}"#
        let sent = try XCTUnwrap(ClaudeSentMessage(toolName: "SendMessage", input: input))
        XCTAssertFalse(sent.toSubagent)
        let names = ["uds:/tmp/cc-socks/14681.sock": "Counting test with loopb session"]
        XCTAssertEqual(sent.recipientName(names), "Counting test with loopb session")
        XCTAssertEqual(sent.recipientName([:]), "uds:/tmp/cc-socks/14681.sock")
    }

    func testASubagentKeepsItsShortIdWhateverTheNames() throws {
        let input = #"{"to":"ae45ccde421eef5c4","message":"thanks","recipient_kind":"agent"}"#
        let sent = try XCTUnwrap(ClaudeSentMessage(toolName: "SendMessage", input: input))
        XCTAssertEqual(sent.recipientName(["ae45ccd": "someone"]), "ae45ccd")
    }

    func testAStructuredRequestOrAnotherToolIsNotAMessage() {
        XCTAssertNil(ClaudeSentMessage(toolName: "SendMessage", input: #"{"to":"x","message":{"type":"shutdown_request"}}"#))
        XCTAssertNil(ClaudeSentMessage(toolName: "Bash", input: #"{"to":"x","message":"hi"}"#))
        XCTAssertNil(ClaudeSentMessage(toolName: "SendMessage", input: "not json"))
    }
}
