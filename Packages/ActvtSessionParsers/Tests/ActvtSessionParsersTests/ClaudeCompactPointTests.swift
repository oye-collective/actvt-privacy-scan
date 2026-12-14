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

    private func configured(_ model: String = "claude-opus-5-5") -> ClaudeCompactPoint.Window? {
        // The managed file is the machine's own, so the tests leave it out.
        let files = ClaudeCompactPoint.settingsFiles(projectPath: project.path, home: home).dropFirst()
        return ClaudeCompactPoint.Settings(layers: ClaudeCompactPoint.layers(files: Array(files))).window(for: model)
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
        XCTAssertEqual(configured(), .tokens(400_000))
    }

    func testLocalBeatsProject() throws {
        try write(#"{"autoCompactWindow": 400000}"#, to: projectFile)
        try write(#"{"autoCompactWindow": 250000}"#, to: localFile)
        XCTAssertEqual(configured(), .tokens(250_000))
    }

    /// `/autocompact` saves per model, and in one file that beats the
    /// top-level value.
    func testPerModelBeatsTopLevelInOneFile() throws {
        try write(#"{"autoCompactWindow": 400000, "modelSettings": {"claude-opus-5-5": {"autoCompactWindow": 600000}}}"#,
                  to: userFile)
        XCTAssertEqual(configured(), .tokens(600_000))
        XCTAssertEqual(configured("claude-sonnet-5-5"), .tokens(400_000))
    }

    /// The first file that sets anything wins, even a top-level value over a
    /// lower file's per-model one.
    func testHigherFileTopLevelBeatsLowerFilePerModel() throws {
        try write(#"{"modelSettings": {"claude-opus-5-5": {"autoCompactWindow": 600000}}}"#, to: userFile)
        try write(#"{"autoCompactWindow": 400000}"#, to: projectFile)
        XCTAssertEqual(configured(), .tokens(400_000))
    }

    func testModelSpellingsMatch() throws {
        try write(#"{"modelSettings": {"claude-opus-5-5": {"autoCompactWindow": 500000}}}"#, to: userFile)
        XCTAssertEqual(configured("claude-opus-5-5[1m]"), .tokens(500_000))
        XCTAssertEqual(configured("claude-opus-5-5-20261001"), .tokens(500_000))
        XCTAssertEqual(configured("us.anthropic.claude-opus-5-5-20261001-v1:0"), .tokens(500_000))
        XCTAssertNil(configured("claude-opus-5"))
    }

    func testAutoIsConfiguredWithNoWindow() throws {
        try write(#"{"autoCompactWindow": "auto"}"#, to: userFile)
        XCTAssertEqual(configured(), .auto)
    }

    /// Claude Code rejects a window under 100,000, so it is passed over and
    /// the next file decides.
    func testTooSmallIsPassedOver() throws {
        try write(#"{"autoCompactWindow": 300000}"#, to: userFile)
        try write(#"{"autoCompactWindow": 5000}"#, to: projectFile)
        XCTAssertEqual(configured(), .tokens(300_000))
    }

    func testUnreadableFileIsPassedOver() throws {
        try write("{ not json", to: projectFile)
        try write(#"{"autoCompactWindow": 300000}"#, to: userFile)
        XCTAssertEqual(configured(), .tokens(300_000))
    }

    // MARK: compactPoint

    private func point(_ model: String? = "claude-opus-5-5", window: Int64 = 1_000_000) -> Int64? {
        ClaudeCompactPoint.settings(projectPath: project.path, home: home)?.compactPoint(model: model, modelWindow: window)
    }

    private var globalFile: URL { home.appendingPathComponent(".claude.json") }

    /// Nothing set is Claude Code's `"auto"`, a window Anthropic serves per
    /// model: dgx's Opus 5.5 sessions with nothing set compact at 367,000, not
    /// at the 1,000,000 window (T-095). No file holds it, so no point.
    func testNothingSetIsUnknown() {
        XCTAssertNil(point())
        XCTAssertNil(point(window: 200_000))
    }

    func testAutoIsUnknown() throws {
        try write(#"{"autoCompactWindow": "auto"}"#, to: userFile)
        XCTAssertNil(point())
        // `/autocompact auto` saves per model, which beats the file's own top level.
        try write(#"{"autoCompactWindow": 400000, "modelSettings": {"claude-opus-5-5": {"autoCompactWindow": "auto"}}}"#,
                  to: userFile)
        XCTAssertNil(point())
        XCTAssertEqual(point("claude-sonnet-5-5"), 367_000)
    }

    func testConfiguredWindowSetsThePoint() throws {
        try write(#"{"autoCompactWindow": 400000}"#, to: projectFile)
        XCTAssertEqual(point(), 367_000)
    }

    /// A boolean is no window: it is passed over, and the next file decides,
    /// the same on macOS and Linux (the CLI reads these too).
    func testABooleanWindowIsPassedOver() throws {
        try write(#"{"autoCompactWindow": true}"#, to: projectFile)
        XCTAssertNil(point())
        try write(#"{"autoCompactWindow": 400000}"#, to: userFile)
        XCTAssertEqual(point(), 367_000)
    }

    func testAutoCompactOffHasNoPoint() throws {
        try write(#"{"autoCompactWindow": 400000}"#, to: userFile)
        try write(#"{"autoCompactEnabled": false}"#, to: globalFile)
        XCTAssertNil(point())
    }

    func testAutoCompactOnWithAWindowHasItsPoint() throws {
        try write(#"{"autoCompactWindowsCache": null, "autoCompactEnabled": true}"#, to: globalFile)
        try write(#"{"autoCompactWindow": 300000}"#, to: userFile)
        XCTAssertEqual(point(window: 200_000), 167_000)
        XCTAssertEqual(point(), 267_000)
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

    // MARK: what actvt-cli sends (T-095)

    /// The settings travel as the files write them, and resolve on the app's
    /// side to the same point they give on the host.
    func testSettingsSurviveTheWire() throws {
        try write(#"{"modelSettings": {"claude-opus-5-5": {"autoCompactWindow": "auto"}}}"#, to: userFile)
        try write(#"{"autoCompactWindow": 400000, "modelSettings": {"claude-sonnet-5-5": {"autoCompactWindow": 250000}}}"#,
                  to: projectFile)
        let settings = try XCTUnwrap(ClaudeCompactPoint.settings(projectPath: project.path, home: home))
        let json = try JSONEncoder().encode(settings)
        XCTAssertTrue(String(decoding: json, as: UTF8.self).contains(#""window":400000"#))
        let decoded = try JSONDecoder().decode(ClaudeCompactPoint.Settings.self, from: json)
        XCTAssertEqual(decoded, settings)
        // The project's top-level window beats the user's per-model "auto".
        XCTAssertEqual(decoded.compactPoint(model: "claude-opus-5-5", modelWindow: 1_000_000), 367_000)
        XCTAssertEqual(decoded.compactPoint(model: "claude-sonnet-5-5", modelWindow: 1_000_000), 217_000)
        XCTAssertEqual(decoded.compactPoint(model: "claude-fable-5-2", modelWindow: 1_000_000), 367_000)
    }

    /// An exact key beats another spelling of the same model in one file,
    /// whichever order the file lists them in.
    func testAnExactKeyBeatsAnotherSpelling() throws {
        try write(#"{"modelSettings": {"claude-opus-5-5-20261001": {"autoCompactWindow": 300000}, "claude-opus-5-5": {"autoCompactWindow": 500000}}}"#,
                  to: userFile)
        XCTAssertEqual(configured(), .tokens(500_000))
        XCTAssertEqual(configured("claude-opus-5-5-20261001"), .tokens(300_000))
    }

    /// A session whose folder isn't known has only the user's settings, not
    /// whatever sits in a folder named "(unknown)" where the reader runs.
    func testAnUnknownFolderReadsNoProjectSettings() {
        let files = ClaudeCompactPoint.settingsFiles(projectPath: "(unknown)", home: home)
        XCTAssertEqual(files.dropFirst(), [userFile])
    }
}
