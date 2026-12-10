//
//  AgentSessionRefKeyTests.swift
//  ActvtSessionParsersTests
//

import XCTest
@testable import ActvtSessionParsers

/// `compositeKey` is built once, when the ref is made (P-043): the app reads it
/// for every session on each pass over the list. It must still be the key the
/// index, pins and titles are stored under, `<agent kind>:<id>`.
final class AgentSessionRefKeyTests: XCTestCase {

    func testTheKeyIsTheAgentKindAndTheId() {
        let at = Date(timeIntervalSince1970: 1_700_000_000)
        XCTAssertEqual(AgentSessionRef(id: "abc-123", agentKind: .claudeCode, lastUpdatedAt: at).compositeKey,
                       "claudeCode:abc-123")
        XCTAssertEqual(AgentSessionRef(id: "abc-123", agentKind: .codexCLI, lastUpdatedAt: at).compositeKey,
                       "codexCLI:abc-123")
    }

    func testABridgedIdGivesTheSameKey() {
        let at = Date(timeIntervalSince1970: 1_700_000_000)
        let bridged = NSString(string: "6f1c-é-session") as String
        let native = AgentSessionRef(id: "6f1c-é-session", agentKind: .pi, lastUpdatedAt: at)
        let fromBridged = AgentSessionRef(id: bridged, agentKind: .pi, lastUpdatedAt: at)
        XCTAssertEqual(fromBridged.compositeKey, native.compositeKey)
        XCTAssertEqual(fromBridged, native)
        XCTAssertEqual(Set([fromBridged, native]).count, 1)
    }
}
