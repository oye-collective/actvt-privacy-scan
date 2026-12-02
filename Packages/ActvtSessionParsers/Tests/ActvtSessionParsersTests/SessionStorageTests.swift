//
//  SessionStorageTests.swift
//  ActvtSessionParsersTests
//
//  The disk each agent's sessions take, files that come with a session
//  included (T-087, oye-collective/actvt-macos#99).
//

import XCTest
@testable import ActvtSessionParsers

final class SessionStorageTests: XCTestCase {

    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("SessionStorageTests-\(UUID().uuidString)", isDirectory: true)
            .resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    /// Writes `bytes` bytes at `path` under the root and returns what the
    /// file takes on disk, the number `SessionStorage` adds up.
    @discardableResult
    private func file(_ path: String, bytes: Int) throws -> Int64 {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 0x61, count: bytes).write(to: url)
        let values = try url.resourceValues(forKeys: [.totalFileAllocatedSizeKey, .fileAllocatedSizeKey])
        return Int64(values.totalFileAllocatedSize ?? values.fileAllocatedSize ?? 0)
    }

    private func path(_ relative: String) -> String { root.appendingPathComponent(relative).path }

    func testAClaudeSessionIncludesItsSubagentsAndToolResults() throws {
        let transcript = try file("claude/-Users-me-app/s1.jsonl", bytes: 40_000)
        let subagent = try file("claude/-Users-me-app/s1/subagents/agent-a.jsonl", bytes: 90_000)
        let meta = try file("claude/-Users-me-app/s1/subagents/agent-a.meta.json", bytes: 100)
        let spill = try file("claude/-Users-me-app/s1/tool-results/t1.txt", bytes: 20_000)
        let other = try file("claude/-Users-me-app/s2.jsonl", bytes: 60_000)

        let storage = SessionStorage.measure(roots: [root.appendingPathComponent("claude")])

        XCTAssertEqual(storage.bySession, [path("claude/-Users-me-app/s1.jsonl"): transcript + subagent + meta + spill,
                                           path("claude/-Users-me-app/s2.jsonl"): other])
        XCTAssertEqual(storage.bytes, transcript + subagent + meta + spill + other)
        XCTAssertEqual(storage.fileCount, 5)
    }

    func testAPiSessionIncludesItsSubagentTreeAtAnyDepth() throws {
        let stamp = "--Users-me-app--/2026-11-27T10-00-00-000Z_0b1c"
        let transcript = try file("pi/\(stamp).jsonl", bytes: 10_000)
        let child = try file("pi/\(stamp)/run1/run-0/session.jsonl", bytes: 30_000)
        let grandchild = try file("pi/\(stamp)/run1/run-0/session/run2/run-0/session.jsonl", bytes: 50_000)
        let fork = try file("pi/\(stamp)/forks/run3/2026-11-27T11-00-00-000Z_9f.jsonl", bytes: 5_000)

        let storage = SessionStorage.measure(roots: [root.appendingPathComponent("pi")])

        XCTAssertEqual(storage.bySession, [path("pi/\(stamp).jsonl"): transcript + child + grandchild + fork],
                       "a child's transcript is part of its session, not a session")
    }

    func testEachCodexRolloutIsASessionAndOtherFilesCountOnlyInTheTotal() throws {
        let plain = try file("codex/2026/11/27/rollout-2026-11-27T10-00-00-0193.jsonl", bytes: 70_000)
        let compressed = try file("codex/2026/11/20/rollout-2026-11-20T10-00-00-0192.jsonl.zst", bytes: 8_000)
        let legacy = try file("codex/rollout-2025-01-01-0001.json", bytes: 3_000)

        let storage = SessionStorage.measure(roots: [root.appendingPathComponent("codex")])

        XCTAssertEqual(storage.bySession,
                       [path("codex/2026/11/27/rollout-2026-11-27T10-00-00-0193.jsonl"): plain,
                        path("codex/2026/11/20/rollout-2026-11-20T10-00-00-0192.jsonl.zst"): compressed])
        XCTAssertEqual(storage.bytes, plain + compressed + legacy)
        XCTAssertEqual(storage.fileCount, 3)
    }

    func testOverlappingAndMissingRootsCountOnce() throws {
        let size = try file("claude/p/s1.jsonl", bytes: 12_000)
        let claude = root.appendingPathComponent("claude")
        let storage = SessionStorage.measure(roots: [claude.appendingPathComponent("p"), claude, claude,
                                                     root.appendingPathComponent("absent")])
        XCTAssertEqual(storage.bytes, size)
        XCTAssertEqual(storage.bySession.count, 1)
        XCTAssertEqual(storage.byRoot, [claude.standardizedFileURL.path: size], "each root's share, the outer one only")
    }

    func testNothingThereIsZero() {
        let storage = SessionStorage.measure(roots: [root.appendingPathComponent("absent")])
        XCTAssertEqual(storage, SessionStorage(bytes: 0, fileCount: 0, bySession: [:], byRoot: [:]))
    }
}
