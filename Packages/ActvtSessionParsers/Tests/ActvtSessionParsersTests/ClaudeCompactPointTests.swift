//
//  ClaudeCompactPointTests.swift
//  ActvtSessionParsersTests
//
//  Where a Claude Code session auto-compacts (T-093, oye-collective/actvt-macos#101).
//

import XCTest
@testable import ActvtSessionParsers

final class ClaudeCompactPointTests: XCTestCase {

    private var root: URL!
    private var project: URL!
    private var home: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ClaudeCompactPointTests-\(UUID().uuidString)", isDirectory: true)
        project = root.appendingPathComponent("project")
        home = root.appendingPathComponent("home")
        for dir in [project.appendingPathComponent(".claude"), home.appendingPathComponent(".claude")] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    private func write(_ json: String, to file: URL) throws {
        try json.data(using: .utf8)!.write(to: file)
    }

    private var userFile: URL { home.appendingPathComponent(".claude/settings.json") }
    private var projectFile: URL { project.appendingPathComponent(".claude/settings.json") }
    private var localFile: URL { project.appendingPathComponent(".claude/settings.local.json") }

    private func configured(_ model: String = "claude-opus-5-5") -> ClaudeCompactPoint.Configured? {
        // The managed file is the machine's own, so the tests leave it out.
        let files = ClaudeCompactPoint.settingsFiles(projectPath: project.path, home: home).dropFirst()
        return ClaudeCompactPoint.configured(model: model, files: Array(files))
    }

    /// The loop workspaces set 400,000; their sessions compacted at a median
    /// of 367,307 tokens (1,185 compactions on dgx, 2026-11-30).
    func testThresholdMatchesClaudeCodes() {
        XCTAssertEqual(ClaudeCompactPoint.threshold(window: 400_000, modelWindow: 1_000_000), 367_000)
        // Capped at the model's own window.
        XCTAssertEqual(ClaudeCompactPoint.threshold(window: 500_000, modelWindow: 200_000), 167_000)
    }

    func testNothingSetIsNil() {
        XCTAssertNil(configured())
    }

    func testProjectBeatsUser() throws {
        try write(#"{"autoCompactWindow": 300000}"#, to: userFile)
        try write(#"{"autoCompactWindow": 400000}"#, to: projectFile)
        XCTAssertEqual(configured()?.window, 400_000)
        XCTAssertEqual(configured()?.file, projectFile)
    }

    func testLocalBeatsProject() throws {
        try write(#"{"autoCompactWindow": 400000}"#, to: projectFile)
        try write(#"{"autoCompactWindow": 250000}"#, to: localFile)
        XCTAssertEqual(configured()?.window, 250_000)
    }

    /// `/autocompact` saves per model, and in one file that beats the
    /// top-level value.
    func testPerModelBeatsTopLevelInOneFile() throws {
        try write(#"{"autoCompactWindow": 400000, "modelSettings": {"claude-opus-5-5": {"autoCompactWindow": 600000}}}"#,
                  to: userFile)
        XCTAssertEqual(configured()?.window, 600_000)
        XCTAssertEqual(configured("claude-sonnet-5-5")?.window, 400_000)
    }

    /// The first file that sets anything wins, even a top-level value over a
    /// lower file's per-model one.
    func testHigherFileTopLevelBeatsLowerFilePerModel() throws {
        try write(#"{"modelSettings": {"claude-opus-5-5": {"autoCompactWindow": 600000}}}"#, to: userFile)
        try write(#"{"autoCompactWindow": 400000}"#, to: projectFile)
        XCTAssertEqual(configured()?.window, 400_000)
    }

    func testModelSpellingsMatch() throws {
        try write(#"{"modelSettings": {"claude-opus-5-5": {"autoCompactWindow": 500000}}}"#, to: userFile)
        XCTAssertEqual(configured("claude-opus-5-5[1m]")?.window, 500_000)
        XCTAssertEqual(configured("claude-opus-5-5-20261001")?.window, 500_000)
        XCTAssertEqual(configured("us.anthropic.claude-opus-5-5-20261001-v1:0")?.window, 500_000)
        XCTAssertNil(configured("claude-opus-5"))
    }

    func testAutoIsConfiguredWithNoWindow() throws {
        try write(#"{"autoCompactWindow": "auto"}"#, to: userFile)
        let result = configured()
        XCTAssertNotNil(result)
        XCTAssertNil(result?.window)
    }

    /// Claude Code rejects a window under 100,000, so it is passed over and
    /// the next file decides.
    func testTooSmallIsPassedOver() throws {
        try write(#"{"autoCompactWindow": 300000}"#, to: userFile)
        try write(#"{"autoCompactWindow": 5000}"#, to: projectFile)
        XCTAssertEqual(configured()?.window, 300_000)
    }

    func testUnreadableFileIsPassedOver() throws {
        try write("{ not json", to: projectFile)
        try write(#"{"autoCompactWindow": 300000}"#, to: userFile)
        XCTAssertEqual(configured()?.window, 300_000)
    }

    // MARK: compactPoint

    private func point(_ model: String? = "claude-opus-5-5", window: Int64 = 1_000_000) -> Int64? {
        ClaudeCompactPoint.compactPoint(model: model, projectPath: project.path, modelWindow: window, home: home)
    }

    private var globalFile: URL { home.appendingPathComponent(".claude.json") }

    /// Nothing set is Claude Code's `"auto"`: the model's own window.
    func testNothingSetCompactsBelowTheModelWindow() {
        XCTAssertEqual(point(window: 200_000), 167_000)
    }

    func testConfiguredWindowSetsThePoint() throws {
        try write(#"{"autoCompactWindow": 400000}"#, to: projectFile)
        XCTAssertEqual(point(), 367_000)
    }

    /// A boolean is no window: it is passed over, and the next file decides,
    /// the same on macOS and Linux (the CLI reads these too).
    func testABooleanWindowIsPassedOver() throws {
        try write(#"{"autoCompactWindow": true}"#, to: projectFile)
        XCTAssertEqual(point(window: 200_000), 167_000)
        try write(#"{"autoCompactWindow": 400000}"#, to: userFile)
        XCTAssertEqual(point(), 367_000)
    }

    func testAutoCompactOffHasNoPoint() throws {
        try write(#"{"autoCompactEnabled": false}"#, to: globalFile)
        XCTAssertNil(point())
    }

    func testServerTunedTableLeavesAutoUnknown() throws {
        try write(#"{"autoCompactWindowsCache": {"claude-opus-5-5": 500000}}"#, to: globalFile)
        XCTAssertNil(point())
        // A window the user set still decides.
        try write(#"{"autoCompactWindow": 400000}"#, to: userFile)
        XCTAssertEqual(point(), 367_000)
    }

    func testNullTunedTableIsNoTable() throws {
        try write(#"{"autoCompactWindowsCache": null, "autoCompactEnabled": true}"#, to: globalFile)
        XCTAssertEqual(point(window: 200_000), 167_000)
    }

    /// The environment can move the point; a settings file that sets it there
    /// leaves the point unknown rather than drawn wrong.
    func testEnvironmentOverrideInSettingsLeavesItUnknown() throws {
        try write(#"{"autoCompactWindow": 400000, "env": {"CLAUDE_AUTOCOMPACT_PCT_OVERRIDE": "80"}}"#, to: userFile)
        XCTAssertNil(point())
    }

    func testNoModelHasNoPoint() {
        XCTAssertNil(point(nil))
    }
}
