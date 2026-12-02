//
//  ClaudeCompactPoint.swift
//  ActvtSessionParsers
//
//  Where a Claude Code session auto-compacts (T-093).
//

import Foundation
import Synchronization

/// Where a Claude Code session will auto-compact, worked out the way Claude
/// Code works it out (read from its 2.1.332 source):
///
/// - The window is the `autoCompactWindow` the user set, capped at the model's
///   own window. The settings files are read from the highest priority down
///   (managed, local, project, user); the first file that sets one for this
///   model wins, and inside a file a `modelSettings.<model>` entry beats the
///   top-level value. `"auto"` with no server-tuned table cached means the
///   model's own window, as it does in Claude Code.
/// - It compacts once the context passes the window, less the output reserve
///   (the model's max output, at most 20,000; every current Claude model's is
///   larger, so 20,000), less a 13,000 buffer.
///
/// Auto-compact can be off (`autoCompactEnabled: false` in `~/.claude.json`),
/// and with `"auto"` a window table the server tunes can be cached there; in
/// both cases there is no point to show. The environment can also move or
/// disable it (`CLAUDE_CODE_AUTO_COMPACT_WINDOW`,
/// `CLAUDE_AUTOCOMPACT_PCT_OVERRIDE`, `DISABLE_AUTO_COMPACT`,
/// `DISABLE_COMPACT`). Actvt can't read a session's environment, but a
/// settings file's `env` block sets those for every session it covers, so one
/// that names any of them leaves the point unknown too: no line is better than
/// a wrong one.
public enum ClaudeCompactPoint {
    /// The environment variables that move or disable the point.
    static let environmentOverrides: Set<String> = [
        "CLAUDE_CODE_AUTO_COMPACT_WINDOW", "CLAUDE_AUTOCOMPACT_PCT_OVERRIDE",
        "DISABLE_AUTO_COMPACT", "DISABLE_COMPACT",
    ]

    /// Claude Code's buffer under the effective window.
    public static let buffer: Int64 = 13_000
    /// The output reserve: the model's max output, capped at 20,000.
    public static let outputReserve: Int64 = 20_000
    /// The smallest window Claude Code accepts for `autoCompactWindow`.
    public static let minimumWindow: Int64 = 100_000

    /// A configured window, and the file it came from.
    public struct Configured: Equatable, Sendable {
        /// The tokens set, or nil for `"auto"`.
        public let window: Int64?
        public let file: URL
    }

    /// The context size at which the session compacts, from its window.
    public static func threshold(window: Int64, modelWindow: Int64) -> Int64 {
        min(window, modelWindow) - outputReserve - buffer
    }

    /// Where a session of `model` in `projectPath` compacts, or nil when that
    /// can't be known: auto-compact is off, a server-tuned table decides it,
    /// or a settings file sets one of the environment overrides.
    public static func compactPoint(model: String?, projectPath: String?, modelWindow: Int64,
                                    home: URL = FileManager.default.homeDirectoryForCurrentUser) -> Int64? {
        guard let model, modelWindow > 0 else { return nil }
        let global = globalConfig(at: home.appendingPathComponent(".claude.json"))
        guard global.enabled else { return nil }
        let files = settingsFiles(projectPath: projectPath, home: home)
        guard !files.contains(where: setsEnvironmentOverride) else { return nil }
        if let tokens = configured(model: model, files: files)?.window {
            return threshold(window: tokens, modelWindow: modelWindow)
        }
        // Nothing set, or `"auto"`: the model's own window, unless the server
        // has tuned one, whose shape we haven't seen.
        return global.tunedWindows ? nil : threshold(window: modelWindow, modelWindow: modelWindow)
    }

    /// What `~/.claude.json` says about auto-compact.
    public struct GlobalConfig: Equatable, Sendable {
        /// `autoCompactEnabled`, true when absent (Claude Code's default).
        public let enabled: Bool
        /// Whether a server-tuned window table is cached (`autoCompactWindowsCache`).
        public let tunedWindows: Bool
    }

    private struct CachedGlobal: Sendable {
        let path: String
        let modified: Date?
        let size: Int?
        let config: GlobalConfig
    }

    /// `~/.claude.json` runs to hundreds of KB and Claude Code rewrites it as it
    /// works, so it is parsed only when its modification time or size changes.
    private static let globalCache = Mutex<CachedGlobal?>(nil)

    static func globalConfig(at url: URL) -> GlobalConfig {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        let modified = attributes?[.modificationDate] as? Date
        let size = (attributes?[.size] as? NSNumber)?.intValue
        if let cached = globalCache.withLock({ $0 }),
           cached.path == url.path, cached.modified == modified, cached.size == size {
            return cached.config
        }
        var config = GlobalConfig(enabled: true, tunedWindows: false)
        if let data = try? Data(contentsOf: url),
           let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            config = GlobalConfig(
                enabled: (json["autoCompactEnabled"] as? Bool) ?? true,
                tunedWindows: json["autoCompactWindowsCache"].map { !($0 is NSNull) } ?? false
            )
        }
        globalCache.withLock { $0 = CachedGlobal(path: url.path, modified: modified, size: size, config: config) }
        return config
    }

    static func setsEnvironmentOverride(_ file: URL) -> Bool {
        guard let data = try? Data(contentsOf: file),
              let settings = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let env = settings["env"] as? [String: Any]
        else { return false }
        return !environmentOverrides.isDisjoint(with: env.keys)
    }

    /// The settings files that can set the window, highest priority first.
    public static func settingsFiles(projectPath: String?, home: URL) -> [URL] {
        var files = [URL(fileURLWithPath: "/Library/Application Support/ClaudeCode/managed-settings.json")]
        if let projectPath, !projectPath.isEmpty {
            let dir = URL(fileURLWithPath: projectPath).appendingPathComponent(".claude")
            files.append(dir.appendingPathComponent("settings.local.json"))
            files.append(dir.appendingPathComponent("settings.json"))
        }
        files.append(home.appendingPathComponent(".claude/settings.json"))
        return files
    }

    /// The window the user configured for `model`, or nil when no file sets
    /// one. A value Claude Code would reject (under 100,000) is passed over,
    /// as it is there.
    public static func configured(model: String, files: [URL]) -> Configured? {
        let wanted = canonicalModel(model)
        for file in files {
            guard let data = try? Data(contentsOf: file),
                  let settings = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            else { continue }
            if let perModel = settings["modelSettings"] as? [String: Any] {
                // An exact key wins over another spelling of the same model.
                var match: Any?
                for (key, value) in perModel where canonicalModel(key) == wanted {
                    guard let window = (value as? [String: Any])?["autoCompactWindow"] else { continue }
                    if key == model { match = window; break }
                    if match == nil { match = window }
                }
                if let match, let result = parse(match, file: file) { return result }
            }
            if let window = settings["autoCompactWindow"], let result = parse(window, file: file) {
                return result
            }
        }
        return nil
    }

    private static func parse(_ value: Any, file: URL) -> Configured? {
        if let text = value as? String, text.lowercased() == "auto" {
            return Configured(window: nil, file: file)
        }
        // A JSON `true` or `false` reads as 1 or 0, which the minimum turns
        // away like any other window too small, on every platform.
        guard let number = value as? NSNumber else { return nil }
        let tokens = number.int64Value
        return tokens >= minimumWindow ? Configured(window: tokens, file: file) : nil
    }

    /// One spelling per model: no provider prefix, no `[1m]`, no date or
    /// version suffix, so `us.anthropic.claude-opus-5-5-20261001-v1:0[1m]`
    /// and `claude-opus-5-5` are the same key, as they are to Claude Code.
    public static func canonicalModel(_ model: String) -> String {
        var name = model.lowercased()
        if let bracket = name.firstIndex(of: "[") { name = String(name[..<bracket]) }
        if let claude = name.range(of: "claude-") { name = String(name[claude.lowerBound...]) }
        if let at = name.firstIndex(of: "@") { name = String(name[..<at]) }
        name = name.replacingOccurrences(of: #"-v\d+(:\d+)?$"#, with: "", options: .regularExpression)
        name = name.replacingOccurrences(of: #"-\d{8}$"#, with: "", options: .regularExpression)
        return name
    }
}
