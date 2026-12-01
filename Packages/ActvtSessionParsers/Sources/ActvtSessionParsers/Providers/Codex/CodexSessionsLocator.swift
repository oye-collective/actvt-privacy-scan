//
//  CodexSessionsLocator.swift
//  Actvt
//

import Foundation

/// Filesystem walk for `~/.codex/sessions/` — the directory the Codex CLI uses
/// to persist session transcripts.
///
/// On-disk layout (verified empirically):
///
/// ```
/// ~/.codex/sessions/
///   └── <YYYY>/<MM>/<DD>/
///        └── rollout-<ISO-ts>-<sessionUUID>.jsonl   ← one session transcript
///        └── rollout-<ISO-ts>-<sessionUUID>_<rolloutUUID>.jsonl
///                                  ← the same session, after a revert
/// ```
///
/// A session (Codex calls it a thread) is usually one rollout file. Reverting
/// it to an earlier turn starts a new rollout that keeps the session's id and
/// adds its own after an underscore; that file holds only what came after the
/// revert, and its first record says which rollout it continues and up to
/// which byte (`history_base`). The newest rollout is the session as it
/// stands (T-076, oye-collective/actvt-macos#91).
///
/// The Codex desktop app compresses rollouts older than about a week in place,
/// to `rollout-…-<uuid>.jsonl.zst`, and deletes the `.jsonl` (T-024). The
/// compressed file is the same session: same id, read through
/// `SessionFileStream`.
///
/// The session id is the first UUIDv7 after the timestamp (it also appears as
/// `session_meta.id` inside the file, but Tier-1 listing is stat-only and never
/// opens the file). Legacy flat `~/.codex/sessions/rollout-<date>-<uuid>.json`
/// files (a single `{session, items}` object, pre late-2025) are intentionally
/// skipped — they carry no per-record timestamps, so metrics would be degraded.
public enum CodexSessionsLocator {

    /// Default location: `~/.codex/sessions/`.
    public static var defaultSessionsURL: URL {
        FileManager.default
            .homeDirectoryForCurrentUser
            .appendingPathComponent(".codex/sessions", isDirectory: true)
    }

    /// Where Codex keeps the rollouts of sessions archived from its picker:
    /// `~/.codex/archived_sessions/`. The walk below finds them at any depth.
    public static var archivedSessionsURL: URL {
        FileManager.default
            .homeDirectoryForCurrentUser
            .appendingPathComponent(".codex/archived_sessions", isDirectory: true)
    }

    /// One row per `rollout-*.jsonl` file. Lightweight — directory enumeration
    /// + `stat` only, no file content reads. `rolloutId` is the session's id
    /// for its first rollout.
    struct DiscoveredRollout: Sendable, Hashable {
        let sessionId: String
        let rolloutId: String
        let fileURL: URL
        let lastUpdatedAt: Date
    }

    /// A session and the rollouts that bear its id, oldest first. Mirrors
    /// `ClaudeProjectsLocator.DiscoveredSession` (minus the sidecar key, which
    /// Codex doesn't have).
    struct DiscoveredSession: Sendable, Hashable {
        let sessionId: String
        let rollouts: [DiscoveredRollout]
        /// The newest rollout: the session as it stands.
        let current: DiscoveredRollout
        /// When any of its rollouts was last written.
        let lastUpdatedAt: Date

        var fileURL: URL { current.fileURL }

        /// Nil without a rollout. The file name starts with the time the
        /// rollout was created, so name order is age order.
        init?(sessionId: String, rollouts: [DiscoveredRollout]) {
            let ordered = rollouts.sorted { $0.fileURL.lastPathComponent < $1.fileURL.lastPathComponent }
            guard let current = ordered.last else { return nil }
            self.sessionId = sessionId
            self.rollouts = ordered
            self.current = current
            self.lastUpdatedAt = ordered.map(\.lastUpdatedAt).max() ?? current.lastUpdatedAt
        }
    }

    /// The sessions a set of rollouts makes, by session id.
    static func sessions(of rollouts: some Sequence<DiscoveredRollout>) -> [String: DiscoveredSession] {
        Dictionary(grouping: rollouts, by: \.sessionId).reduce(into: [:]) { sessions, entry in
            sessions[entry.key] = DiscoveredSession(sessionId: entry.key, rollouts: entry.value)
        }
    }

    /// Matcher for the ids ending a rollout's name: `<session>` or
    /// `<session>_<rollout>`.
    private static let idSuffix: NSRegularExpression = {
        let uuid = "[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}"
        return try! NSRegularExpression(pattern: "(\(uuid))(?:_(\(uuid)))?$")
    }()

    /// Walk the date-bucketed sessions tree and return one row per
    /// rollout. Returns `[]` if the directory doesn't exist (Codex not
    /// installed). A single `enumerator` pass handles the `YYYY/MM/DD` nesting.
    static func discoverRollouts(at root: URL = defaultSessionsURL) throws -> [DiscoveredRollout] {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: root.path, isDirectory: &isDir), isDir.boolValue else {
            return []
        }

        let keys: [URLResourceKey] = [.contentModificationDateKey, .isRegularFileKey]
        guard let enumerator = fm.enumerator(
            at: root,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else {
            return []
        }

        var results: [DiscoveredRollout] = []
        for case let url as URL in enumerator {
            let name = url.lastPathComponent
            // Current format only: `rollout-*.jsonl`, plain or compressed.
            // Skips legacy flat `.json` and any non-session files that share the tree.
            guard isRollout(name) else { continue }
            let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey])
            guard values?.isRegularFile == true else { continue }
            guard let ids = ids(fromFileName: name) else { continue }
            let mtime = values?.contentModificationDate ?? Date.distantPast
            results.append(DiscoveredRollout(sessionId: ids.sessionId, rolloutId: ids.rolloutId,
                                             fileURL: url, lastUpdatedAt: mtime))
        }
        return oneFilePerRollout(results)
    }

    /// Cheaper, scoped variant of `discoverRollouts` for the live FS-event path:
    /// walk only the newest `dayBucketLimit` `YYYY/MM/DD` directories instead of
    /// re-stat-ing the entire multi-year tree on every coalesced event. New
    /// sessions and appends to recently-created sessions land in these buckets;
    /// the caller merges the result over its retained full-walk map, and the
    /// periodic/focus full walk reconciles anything older (stale mtime, deletes).
    /// Resilient: returns whatever it can read, `[]` on a missing root.
    static func discoverRecentRollouts(at root: URL = defaultSessionsURL,
                                       dayBucketLimit: Int) throws -> [DiscoveredRollout] {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: root.path, isDirectory: &isDir), isDir.boolValue else {
            return []
        }

        let keys: [URLResourceKey] = [.contentModificationDateKey, .isRegularFileKey]
        var results: [DiscoveredRollout] = []
        for bucket in recentDayBuckets(at: root, limit: dayBucketLimit, fm: fm) {
            guard let entries = try? fm.contentsOfDirectory(
                at: bucket, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]
            ) else { continue }
            for url in entries {
                let name = url.lastPathComponent
                guard isRollout(name) else { continue }
                let values = try? url.resourceValues(forKeys: Set(keys))
                guard values?.isRegularFile == true else { continue }
                guard let ids = ids(fromFileName: name) else { continue }
                let mtime = values?.contentModificationDate ?? Date.distantPast
                results.append(DiscoveredRollout(sessionId: ids.sessionId, rolloutId: ids.rolloutId,
                                                 fileURL: url, lastUpdatedAt: mtime))
            }
        }
        return oneFilePerRollout(results)
    }

    /// A rollout transcript's file name: `rollout-*.jsonl` or `rollout-*.jsonl.zst`.
    static func isRollout(_ name: String) -> Bool {
        name.hasPrefix("rollout-") && (name.hasSuffix(".jsonl") || name.hasSuffix(".jsonl.zst"))
    }

    /// While Codex compresses a rollout, the `.jsonl` and its `.jsonl.zst`
    /// exist together for a moment. They are one rollout, read from the
    /// `.jsonl`, which is complete until it is deleted.
    static func oneFilePerRollout(_ found: [DiscoveredRollout]) -> [DiscoveredRollout] {
        var byId: [String: DiscoveredRollout] = [:]
        for rollout in found {
            if let kept = byId[rollout.rolloutId], !SessionFileStream.isCompressed(kept.fileURL) { continue }
            byId[rollout.rolloutId] = rollout
        }
        return found.filter { byId[$0.rolloutId] == $0 }
    }

    /// The newest `limit` day-leaf directories (`root/YYYY/MM/DD`), found via
    /// directory listings only (no per-file stat). Descends newest-name-first at
    /// each level and stops early once `limit` buckets are collected; the fixed
    /// zero-padded `YYYY/MM/DD` layout makes lexical order chronological.
    private static func recentDayBuckets(at root: URL, limit: Int, fm: FileManager) -> [URL] {
        func sortedSubdirs(_ dir: URL) -> [URL] {
            guard let items = try? fm.contentsOfDirectory(
                at: dir, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]
            ) else { return [] }
            return items
                .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true }
                .sorted { $0.lastPathComponent > $1.lastPathComponent }
        }

        var days: [URL] = []
        for year in sortedSubdirs(root) {
            for month in sortedSubdirs(year) {
                for day in sortedSubdirs(month) {
                    days.append(day)
                    if days.count >= limit { return days }
                }
            }
        }
        return days
    }

    // MARK: - Sub-agents

    /// A sub-agent's rollout names the session that spawned it in its first
    /// record: `session_meta.payload.parent_thread_id` (Codex 0.163; also under
    /// `source.subagent.thread_spawn`). The field comes before the long
    /// `instructions`, within the first few hundred bytes of a ~19 KB line, so a
    /// bounded prefix answers without reading or parsing the whole record.
    private static let parentThreadPattern = try! NSRegularExpression(
        pattern: #""parent_thread_id"\s*:\s*"([0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12})""#
    )
    static let headerPrefixBytes = 4096

    /// The id of the session that spawned the rollout at `url` (nil for a
    /// session a person started), and whether that is final. A rollout's first
    /// record never changes, so a final answer holds for as long as the file
    /// exists. One read before Codex has finished writing that record (a file
    /// just created, or unreadable) is not final.
    static func parentThreadId(ofRolloutAt url: URL) -> (id: String?, final: Bool) {
        guard let stream = try? SessionFileStream(url: url),
              let data = try? stream.read(upToCount: headerPrefixBytes) ?? Data()
        else { return (nil, false) }
        let head = data.prefix { $0 != 0x0A }           // the first record only
        let final = head.count < data.count || data.count >= headerPrefixBytes
        let text = String(decoding: head, as: UTF8.self)
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = parentThreadPattern.firstMatch(in: text, range: range),
              let r = Range(match.range(at: 1), in: text)
        else { return (nil, final) }
        return (String(text[r]), true)
    }

    // MARK: - Inherited history

    /// Where a rollout's history starts: the rollout it continues and how many
    /// bytes of that file come before its own records. Codex writes it as
    /// `session_meta.payload.history_base`, naming the rollout in a field
    /// called `thread_id`, with the byte just past the last record it keeps.
    struct HistoryBase: Sendable, Hashable {
        let rolloutId: String
        let endByteOffset: UInt64
        /// Codex attached this rollout to the one it continues as a
        /// sub-agent (`attached_thread`), and hides that history from it.
        let attached: Bool
    }

    /// The first record is a few tens of kilobytes with its instructions; one
    /// far past that isn't a header worth holding.
    static let headerRecordLimit = 4 * 1024 * 1024

    /// The history the rollout at `url` continues (nil when it starts its
    /// own), and whether that is final, as for `parentThreadId`. The field
    /// follows the long `base_instructions`, so the whole first record is
    /// read; callers ask once per file, when a session is opened or indexed.
    static func historyBase(ofRolloutAt url: URL) -> (base: HistoryBase?, final: Bool) {
        guard let stream = try? SessionFileStream(url: url) else { return (nil, false) }
        var head = Data()
        var ended = false
        while !ended, head.count < headerRecordLimit {
            guard let chunk = try? stream.read(upToCount: 64 * 1024) else { break }
            if let newline = chunk.firstIndex(of: 0x0A) {
                head.append(chunk[..<newline])
                ended = true
            } else {
                head.append(chunk)
            }
        }
        // A record still being written, or one too long to be a header.
        guard ended else { return (nil, head.count >= headerRecordLimit) }
        guard let record = try? JSONSerialization.jsonObject(with: head) as? [String: Any],
              let payload = record["payload"] as? [String: Any],
              let base = payload["history_base"] as? [String: Any],
              let rolloutId = base["thread_id"] as? String,
              let offset = (base["end_byte_offset"] as? NSNumber)?.uint64Value
        else { return (nil, true) }
        let attached = payload["attached_thread"] as? Bool ?? false
        return (HistoryBase(rolloutId: rolloutId, endByteOffset: offset, attached: attached), true)
    }

    /// The listed sessions, each with the sub-agents it spawned, nested ones
    /// included. A rollout whose parent is listed belongs to that parent's root
    /// and is not a session of its own. One whose parent isn't listed (pruned,
    /// or on another machine) stands as its own session, so its work is never
    /// lost. `parentOf` gives the spawning session's id, if any.
    static func group(_ sessions: [String: DiscoveredSession],
                      parentOf: (DiscoveredSession) -> String?) -> [String: [DiscoveredSession]] {
        func root(of session: DiscoveredSession) -> String {
            var id = session.sessionId
            var seen: Set<String> = [id]
            while let next = sessions[id].flatMap(parentOf), sessions[next] != nil {
                // Parents that name each other in a loop can't come from Codex;
                // each then stands as its own session rather than vanishing.
                guard seen.insert(next).inserted else { return session.sessionId }
                id = next
            }
            return id
        }
        var groups: [String: [DiscoveredSession]] = [:]
        for session in sessions.values {
            let top = root(of: session)
            if top == session.sessionId {
                groups[top, default: []] += []
            } else {
                groups[top, default: []].append(session)
            }
        }
        return groups
    }

    /// The ids ending a `rollout-<ts>-<session>[_<rollout>].jsonl` (or
    /// `.jsonl.zst`) filename. A session's first rollout carries the session's
    /// id as its own. Returns `nil` if the name doesn't end in a UUID (e.g. a
    /// malformed or legacy file), so the caller skips it.
    static func ids(fromFileName name: String) -> (sessionId: String, rolloutId: String)? {
        let stem = transcriptStem(of: name)
        let range = NSRange(stem.startIndex..<stem.endIndex, in: stem)
        guard let match = idSuffix.firstMatch(in: stem, range: range),
              let session = Range(match.range(at: 1), in: stem)
        else {
            return nil
        }
        let rollout = Range(match.range(at: 2), in: stem) ?? session
        return (String(stem[session]), String(stem[rollout]))
    }

    /// A transcript's name without its `.jsonl` (and `.zst`) extension.
    public static func transcriptStem(of name: String) -> String {
        var stem = name
        if stem.hasSuffix(".zst") { stem = (stem as NSString).deletingPathExtension }
        return (stem as NSString).deletingPathExtension
    }
}
