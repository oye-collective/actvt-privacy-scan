//
//  ClaudeCompactPoint.swift
//  ActvtSessionParsers
//
//  Where a Claude Code session auto-compacts (T-093, T-095).
//

import Foundation
import Synchronization

/// Where a Claude Code session will auto-compact, worked out the way Claude
/// Code works it out (read from its 2.1.332 and 2.1.335 source):
///
/// - The window is the `autoCompactWindow` the user set, capped at the model's
///   own window. The settings files are read from the highest priority down
///   (managed, local, project, user); the first file that sets one for this
///   model wins, and inside a file a `modelSettings.<model>` entry beats the
///   top-level value.
/// - It compacts once the context passes the window, less the output reserve
///   (the model's max output, at most 20,000; every current Claude model's is
///   larger, so 20,000), less a 13,000 buffer.
///
/// Nothing set means `"auto"`, and Claude Code resolves `"auto"` to a window
/// Anthropic serves per model (a feature flag, else the model's served
/// `default_auto_compact_window`), which no file on the machine holds: on dgx,
/// Opus 5.5 sessions with nothing set compact at 367,000, a 400,000 window, not
/// the model's 1,000,000 (T-095, 2026-12-11). So only a window the user set
/// gives a point. Auto-compact can also be off (`autoCompactEnabled: false` in
/// `~/.claude.json`), and then there is no point to show. The environment can also move or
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

    /// A window as a settings file writes it: tokens, or `"auto"`.
    public enum Window: Hashable, Sendable, Codable {
        case tokens(Int64)
        case auto

        /// Written as the settings file writes it, a number or `"auto"`.
        public init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let tokens = try? container.decode(Int64.self) {
                self = .tokens(tokens)
            } else if (try? container.decode(String.self))?.lowercased() == "auto" {
                self = .auto
            } else {
                throw DecodingError.dataCorruptedError(in: container, debugDescription: "not a window")
            }
        }

        public func encode(to encoder: Encoder) throws {
            var container = encoder.singleValueContainer()
            switch self {
            case .tokens(let tokens): try container.encode(tokens)
            case .auto: try container.encode("auto")
            }
        }
    }

    /// What one settings file sets: a top-level `autoCompactWindow`, and
    /// `modelSettings.<model>.autoCompactWindow` by the key as written.
    public struct Layer: Hashable, Sendable, Codable {
        public let window: Window?
        public let perModel: [String: Window]

        public init(window: Window?, perModel: [String: Window] = [:]) {
            self.window = window
            self.perModel = perModel
        }

        /// The window this file sets for `model`: its own entry (an exact key
        /// before another spelling of the same model), else the top-level one.
        func window(for model: String) -> Window? {
            if let exact = perModel[model] { return exact }
            let wanted = canonicalModel(model)
            if let spelling = perModel.keys.filter({ canonicalModel($0) == wanted }).sorted().first {
                return perModel[spelling]
            }
            return window
        }
    }

    /// Everything a host's Claude Code settings say about where a session
    /// compacts, before its model is known. The app reads it for this Mac's
    /// sessions, and `actvt-cli` reads it on its own host and sends it with
    /// each remote session (T-095), so both resolve the point with the same
    /// rule and the model window only the app knows.
    public struct Settings: Hashable, Sendable, Codable {
        /// The files that set a window, highest priority first.
        public let layers: [Layer]

        public init(layers: [Layer]) {
            self.layers = layers
        }

        /// The window set for `model`: the first file that sets one for it
        /// wins, even with a top-level value over a lower file's per-model
        /// one. nil when no file sets one.
        public func window(for model: String) -> Window? {
            layers.lazy.compactMap { $0.window(for: model) }.first
        }

        /// The context size at which a session of `model` compacts, or nil
        /// when it can't be known: nothing set, or `"auto"`, is a window
        /// Anthropic serves, which no file here holds.
        public func compactPoint(model: String?, modelWindow: Int64) -> Int64? {
            guard let model, modelWindow > 0, case .tokens(let tokens) = window(for: model) else { return nil }
            return threshold(window: tokens, modelWindow: modelWindow)
        }
    }

    /// The context size at which the session compacts, from its window.
    public static func threshold(window: Int64, modelWindow: Int64) -> Int64 {
        min(window, modelWindow) - outputReserve - buffer
    }

    /// The settings in force for a session in `projectPath`, or nil when no
    /// point can be known whatever the model: auto-compact is off, or a
    /// settings file sets one of the environment overrides.
    public static func settings(projectPath: String?,
                                home: URL = FileManager.default.homeDirectoryForCurrentUser) -> Settings? {
        let global = globalConfig(at: home.appendingPathComponent(".claude.json"))
        guard global.enabled else { return nil }
        let files = settingsFiles(projectPath: projectPath, home: home)
        guard !files.contains(where: setsEnvironmentOverride) else { return nil }
        return Settings(layers: layers(files: files))
    }

    /// What `~/.claude.json` says about auto-compact.
    public struct GlobalConfig: Equatable, Sendable {
        /// `autoCompactEnabled`, true when absent (Claude Code's default).
        public let enabled: Bool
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
        var config = GlobalConfig(enabled: true)
        if let data = try? Data(contentsOf: url),
           let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            config = GlobalConfig(enabled: (json["autoCompactEnabled"] as? Bool) ?? true)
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

    /// Where an administrator's settings live, on macOS and on the Linux
    /// hosts `actvt-cli` runs on.
    #if os(Linux)
    static let managedSettings = URL(fileURLWithPath: "/etc/claude-code/managed-settings.json")
    #else
    static let managedSettings = URL(fileURLWithPath: "/Library/Application Support/ClaudeCode/managed-settings.json")
    #endif

    /// The settings files that can set the window, highest priority first.
    public static func settingsFiles(projectPath: String?, home: URL) -> [URL] {
        var files = [managedSettings]
        // Only a real folder: a session whose folder isn't known reads
        // "(unknown)", which would otherwise resolve against the reader's own.
        if let projectPath, projectPath.hasPrefix("/") {
            let dir = URL(fileURLWithPath: projectPath).appendingPathComponent(".claude")
            files.append(dir.appendingPathComponent("settings.local.json"))
            files.append(dir.appendingPathComponent("settings.json"))
        }
        files.append(home.appendingPathComponent(".claude/settings.json"))
        return files
    }

    /// What each of `files` sets, highest priority first; a file that sets
    /// no window is left out. A value Claude Code would reject (under
    /// 100,000) is passed over, as it is there.
    public static func layers(files: [URL]) -> [Layer] {
        files.compactMap { file in
            guard let data = try? Data(contentsOf: file),
                  let settings = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            else { return nil }
            var perModel: [String: Window] = [:]
            for (key, value) in settings["modelSettings"] as? [String: Any] ?? [:] {
                if let window = ((value as? [String: Any])?["autoCompactWindow"]).flatMap(parse) {
                    perModel[key] = window
                }
            }
            let layer = Layer(window: settings["autoCompactWindow"].flatMap(parse), perModel: perModel)
            return layer.window == nil && perModel.isEmpty ? nil : layer
        }
    }

    private static func parse(_ value: Any) -> Window? {
        if let text = value as? String, text.lowercased() == "auto" { return .auto }
        // A JSON `true` or `false` reads as 1 or 0, which the minimum turns
        // away like any other window too small, on every platform.
        guard let number = value as? NSNumber else { return nil }
        let tokens = number.int64Value
        return tokens >= minimumWindow ? .tokens(tokens) : nil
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
