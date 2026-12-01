//
//  CodexRevertedThreadTests.swift
//  ActvtSessionParsersTests
//

import XCTest
@testable import ActvtSessionParsers

/// Reverting a Codex thread to an earlier turn starts a new rollout file,
/// `rollout-<ts>-<thread>_<rollout>.jsonl`, that holds only what came after
/// and names the bytes it continues from (`history_base`). The thread stays
/// one session, read as that inherited history and then the new rollout
/// (T-076, oye-collective/actvt-macos#91). The records below have the shape
/// Codex 0.155 wrote on dgx on 2026-11-23.
final class CodexRevertedThreadTests: XCTestCase {

    private var root: URL!
    private let thread = "01a20944-8725-7180-960a-64aa1e917553"
    private let second = "01a20945-15b1-72b2-9086-db8489ad2e59"
    private let third = "01a20946-2c3d-7e4f-8a5b-6c7d8e9f0a1b"
    private let other = "01a20947-aaaa-7bbb-8ccc-dddddddddddd"

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("codex-revert-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func user(_ text: String) -> String {
        #"{"timestamp":"2026-11-23T16:37:00.000Z","type":"event_msg","payload":{"type":"user_message","message":"\#(text)"}}"#
    }

    private func agent(_ text: String) -> String {
        #"{"timestamp":"2026-11-23T16:37:01.000Z","type":"event_msg","payload":{"type":"agent_message","message":"\#(text)"}}"#
    }

    /// A rollout's first record. As in Codex, `history_base` follows the long
    /// `base_instructions`, about 22 KB into the line.
    private func meta(thread: String, base: (rollout: String, bytes: UInt64)? = nil, attached: Bool = false) -> String {
        var line = #"{"timestamp":"2026-11-23T16:36:55.727Z","ordinal":0,"type":"session_meta","payload":{"session_id":"\#(thread)","id":"\#(thread)""#
        if attached { line += #","attached_thread":true"# }
        line += #","cwd":"/tmp/proj","source":"exec","base_instructions":{"text":"\#(String(repeating: "i", count: 21_000))"},"history_mode":"paginated""#
        if let base {
            line += #","history_base":{"thread_id":"\#(base.rollout)","end_ordinal_exclusive":7,"end_byte_offset":\#(base.bytes)}"#
        }
        return line + "}}"
    }

    /// Writes a rollout and returns its URL and the byte offset of each line.
    @discardableResult
    private func write(_ lines: [String], thread: String, rollout: String? = nil, minute: Int,
                       modified: Date = Date()) throws -> (url: URL, offsets: [UInt64]) {
        let day = root.appendingPathComponent("2026/11/23", isDirectory: true)
        try FileManager.default.createDirectory(at: day, withIntermediateDirectories: true)
        let ids = rollout.map { "\(thread)_\($0)" } ?? thread
        let url = day.appendingPathComponent("rollout-2026-11-23T17-\(String(format: "%02d", minute))-00-\(ids).jsonl")
        try Data((lines.joined(separator: "\n") + "\n").utf8).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
        var offsets: [UInt64] = []
        var position: UInt64 = 0
        for line in lines {
            offsets.append(position)
            position += UInt64(line.utf8.count) + 1
        }
        return (url, offsets + [position])
    }

    private func texts(_ transcript: AgentTranscript) -> [String] {
        transcript.turns.map { turn in
            switch turn {
            case let .user(_, text, _): return text
            case let .assistant(_, blocks, _):
                return blocks.map { block in
                    if case let .text(text) = block { return text }
                    return "?"
                }.joined(separator: "+")
            default: return "?"
            }
        }
    }

    /// The first rollout: two turns. Returns it with its line offsets.
    private func firstRollout(modified: Date = Date()) throws -> (url: URL, offsets: [UInt64]) {
        try write([meta(thread: thread), user("one"), agent("first"), user("two"), agent("second")],
                  thread: thread, minute: 36, modified: modified)
    }

    func testARolloutNameCarriesTheThreadAndItsOwnId() {
        let plain = CodexSessionsLocator.ids(fromFileName: "rollout-2026-11-23T17-36-55-\(thread).jsonl")
        XCTAssertEqual(plain?.sessionId, thread)
        XCTAssertEqual(plain?.rolloutId, thread)
        let reverted = CodexSessionsLocator.ids(fromFileName: "rollout-2026-11-23T17-37-32-\(thread)_\(second).jsonl.zst")
        XCTAssertEqual(reverted?.sessionId, thread)
        XCTAssertEqual(reverted?.rolloutId, second)
    }

    func testTheHeaderNamesTheHistoryItContinues() throws {
        let base = try firstRollout()
        let next = try write([meta(thread: thread, base: (thread, 53_772))], thread: thread, rollout: second, minute: 37)
        let read = CodexSessionsLocator.historyBase(ofRolloutAt: next.url)
        XCTAssertEqual(read.base, .init(rolloutId: thread, endByteOffset: 53_772, attached: false))
        XCTAssertTrue(read.final)
        XCTAssertNil(CodexSessionsLocator.historyBase(ofRolloutAt: base.url).base)
        XCTAssertTrue(CodexSessionsLocator.historyBase(ofRolloutAt: base.url).final)
    }

    func testAHeaderStillBeingWrittenIsNotFinal() throws {
        let day = root.appendingPathComponent("2026/11/23", isDirectory: true)
        try FileManager.default.createDirectory(at: day, withIntermediateDirectories: true)
        let url = day.appendingPathComponent("rollout-2026-11-23T17-37-00-\(thread)_\(second).jsonl")
        try Data(meta(thread: thread, base: (thread, 10)).prefix(9_000).utf8).write(to: url)
        let read = CodexSessionsLocator.historyBase(ofRolloutAt: url)
        XCTAssertNil(read.base)
        XCTAssertFalse(read.final)
    }

    func testARevertedThreadIsOneSessionReadAsItsKeptHistoryThenTheNewRollout() async throws {
        let t0 = Date(timeIntervalSince1970: 1_795_000_000)
        let base = try firstRollout(modified: t0)
        // Reverted to the end of the first turn: "two" and "second" are dropped.
        let cut = base.offsets[3]
        let head = try write([meta(thread: thread, base: (thread, cut)), user("three"), agent("third")],
                             thread: thread, rollout: second, minute: 37, modified: t0.addingTimeInterval(40))

        let source = CodexSessionSource(rootURL: root)
        let refs = try await source.listSessionRefs()
        XCTAssertEqual(refs.map(\.id), [thread], "one session, under the thread's id")
        XCTAssertEqual(refs.first?.lastUpdatedAt, t0.addingTimeInterval(40))

        let summary = try await source.loadSummary(id: thread)
        XCTAssertEqual(summary.title, "one", "the thread's first prompt, from the rollout it began in")
        XCTAssertEqual(summary.messageCount, 4)
        XCTAssertEqual(summary.projectPath, "/tmp/proj")

        let transcript = try await source.loadTranscript(id: thread)
        XCTAssertEqual(texts(transcript), ["one", "first", "three", "third"])
        // Kept turns keep the ids they had before the revert; new ones follow the cut.
        XCTAssertEqual(transcript.turns.map(\.recordUUID), [
            "u@\(base.offsets[1])", "a@\(base.offsets[2])",
            "u@\(cut + head.offsets[1])", "a@\(cut + head.offsets[2])",
        ])
        XCTAssertEqual(transcript.window?.fileSize, cut + head.offsets[3])
    }

    func testARevertOfARevertFollowsEachRolloutToTheOneItContinues() async throws {
        let base = try firstRollout()
        let cut = base.offsets[3]
        let middle = try write([meta(thread: thread, base: (thread, cut)), user("three"), agent("third"),
                                user("four"), agent("fourth")],
                               thread: thread, rollout: second, minute: 37)
        // Reverted again, to the end of "third", which the second rollout holds.
        try write([meta(thread: thread, base: (second, middle.offsets[3])), user("five"), agent("fifth")],
                  thread: thread, rollout: third, minute: 38)

        let source = CodexSessionSource(rootURL: root)
        let refs = try await source.listSessionRefs()
        XCTAssertEqual(refs.map(\.id), [thread])
        let transcript = try await source.loadTranscript(id: thread)
        XCTAssertEqual(texts(transcript), ["one", "first", "three", "third", "five", "fifth"])
    }

    func testARevertPastAnEarlierRevertContinuesTheOlderRollout() async throws {
        let base = try firstRollout()
        try write([meta(thread: thread, base: (thread, base.offsets[3])), user("three"), agent("third")],
                  thread: thread, rollout: second, minute: 37)
        // Reverted to the first turn again: the base is the first rollout, not the second.
        try write([meta(thread: thread, base: (thread, base.offsets[3])), user("six"), agent("sixth")],
                  thread: thread, rollout: third, minute: 38)

        let source = CodexSessionSource(rootURL: root)
        _ = try await source.listSessionRefs()
        let transcript = try await source.loadTranscript(id: thread)
        XCTAssertEqual(texts(transcript), ["one", "first", "six", "sixth"])
    }

    func testAForkIntoANewThreadInheritsTheHistoryItWasForkedFrom() async throws {
        let base = try firstRollout()
        try write([meta(thread: other, base: (thread, base.offsets[3])), user("branch"), agent("branched")],
                  thread: other, minute: 40)

        let source = CodexSessionSource(rootURL: root)
        let refs = try await source.listSessionRefs()
        XCTAssertEqual(Set(refs.map(\.id)), [thread, other])
        let fork = try await source.loadTranscript(id: other)
        XCTAssertEqual(texts(fork), ["one", "first", "branch", "branched"])
        let original = try await source.loadTranscript(id: thread)
        XCTAssertEqual(texts(original), ["one", "first", "two", "second"])
    }

    func testAnAttachedSubagentShowsOnlyItsOwnRecords() async throws {
        let base = try firstRollout()
        try write([meta(thread: other, base: (thread, base.offsets[3]), attached: true), user("task"), agent("done")],
                  thread: other, minute: 40)

        let source = CodexSessionSource(rootURL: root)
        _ = try await source.listSessionRefs()
        let child = try await source.loadTranscript(id: other)
        XCTAssertEqual(texts(child), ["task", "done"])
    }

    func testARolloutWhoseBaseIsGoneKeepsItsOwnRecords() async throws {
        try write([meta(thread: thread, base: (thread, 9_999)), user("three"), agent("third")],
                  thread: thread, rollout: second, minute: 37)

        let source = CodexSessionSource(rootURL: root)
        let refs = try await source.listSessionRefs()
        XCTAssertEqual(refs.map(\.id), [thread])
        let transcript = try await source.loadTranscript(id: thread)
        XCTAssertEqual(texts(transcript), ["three", "third"])
    }

    func testRolloutsThatContinueEachOtherStillRead() async throws {
        try write([meta(thread: thread, base: (second, 10)), user("a"), agent("b")], thread: thread, minute: 36)
        try write([meta(thread: thread, base: (thread, 10)), user("c"), agent("d")], thread: thread, rollout: second, minute: 37)

        let source = CodexSessionSource(rootURL: root)
        _ = try await source.listSessionRefs()
        let transcript = try await source.loadTranscript(id: thread)
        XCTAssertEqual(texts(transcript).suffix(2), ["c", "d"])
    }

    // MARK: - Slices

    func testSlicesReadAsOneRunOfBytesWithOneOffsetSpace() throws {
        let base = try firstRollout()
        let cut = base.offsets[3]
        let head = try write([user("three"), agent("third")], thread: thread, rollout: second, minute: 37)
        let content = SessionContent(slices: [.init(url: base.url, length: cut), .init(url: head.url)])
        XCTAssertEqual(try content.size(), cut + head.offsets[2])

        func offsets(_ range: Range<UInt64>) throws -> [UInt64] {
            var out: [UInt64] = []
            try AgentTranscriptLineReader.forEachLine(in: content, startingIn: range) { _, offset in out.append(offset) }
            return out
        }
        let all = [base.offsets[0], base.offsets[1], base.offsets[2], cut, cut + head.offsets[1]]
        XCTAssertEqual(try offsets(0..<UInt64.max), all)
        // Windows that meet anywhere, the slice boundary included, read each line once.
        for split in [1, base.offsets[2], cut - 1, cut, cut + 1, cut + head.offsets[1]] {
            XCTAssertEqual(try offsets(0..<split) + offsets(split..<UInt64.max), all, "split at \(split)")
        }
    }

    func testASliceLongerThanItsFileEndsWhereTheFileDoes() throws {
        let base = try firstRollout()
        let content = SessionContent(slices: [.init(url: base.url, length: 10_000_000)])
        XCTAssertEqual(try content.size(), base.offsets[5])
    }
}
