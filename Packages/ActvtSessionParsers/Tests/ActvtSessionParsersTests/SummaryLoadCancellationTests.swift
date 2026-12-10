//
//  SummaryLoadCancellationTests.swift
//  ActvtSessionParsersTests
//

import XCTest
@testable import ActvtSessionParsers

/// A summary load asked for by a row that has since scrolled away is skipped,
/// not read (P-049). Loads run one at a time on the source's actor, so after a
/// fast scroll the rows on screen waited behind every row scrolled past: at
/// 5,000 sessions they read "Loading..." for 4-6 s.
final class SummaryLoadCancellationTests: XCTestCase {

    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("actvt-summary-cancel-\(UUID().uuidString)", isDirectory: true)
        let project = root.appendingPathComponent("-Users-x-proj", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let line = #"{"type":"user","uuid":"u1","timestamp":"2026-12-09T08:00:00.000Z","cwd":"/Users/x/proj","message":{"role":"user","content":"Fix the deploy"}}"#
        try Data((line + "\n").utf8).write(to: project.appendingPathComponent("s1.jsonl"))
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    func testACancelledLoadIsSkipped() async throws {
        let source = ClaudeCodeSessionSource(rootURL: root)
        _ = try await source.listSessionRefs()

        let skipped = Task {
            withUnsafeCurrentTask { $0?.cancel() }  // the row scrolled away before its turn came
            return try await source.loadSummary(id: "s1")
        }
        do {
            _ = try await skipped.value
            XCTFail("a cancelled load should not read the session")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }

        let summary = try await source.loadSummary(id: "s1")
        XCTAssertEqual(summary.projectPath, "/Users/x/proj", "a load still wanted reads as before")
    }
}
