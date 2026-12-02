//
//  SessionStorage.swift
//  ActvtSessionParsers
//
//  How much disk an agent's session folders use, and which sessions use the
//  most (T-087, oye-collective/actvt-macos#99). Read-only: a metadata walk
//  (directory enumeration and one stat per file), no file is opened, nothing
//  is written or deleted.
//

import Foundation

/// The disk an agent's session folders take, measured by walking them.
///
/// The index's `fileSize` can't stand in for this: it is the size of the one
/// transcript it parsed, so it leaves out the files that come with a session
/// (Claude Code's `subagents/` and `tool-results/`, pi's sub-agent trees),
/// about 4% of mac-bar's Claude Code folder on 2026-11-27.
///
/// Sizes are allocated bytes, what the files hold on the volume, as Finder's
/// "on disk" and `du` count them.
public struct SessionStorage: Sendable, Equatable {

    /// Every file under the roots, sessions or not.
    public let bytes: Int64
    public let fileCount: Int
    /// What each transcript takes with everything stored with it, by the
    /// transcript's path. A candidate is any transcript-shaped file; which of
    /// them are sessions is the index's to say (it lists what the sources
    /// list), so a copy a tool keeps beside the sessions (pi-subagents'
    /// `subagent-artifacts/`) is here but matches no session.
    public let bySession: [String: Int64]
    /// What each root holds, by its path as given (an empty root, or one
    /// already counted under another, is absent), so a folder of its own, such as
    /// Codex's archive, can be named with its share.
    public let byRoot: [String: Int64]

    /// Walks `roots` and adds up what is under them.
    ///
    /// A file belongs to the session `<name>.jsonl` when it sits inside a
    /// folder `<name>/` beside that transcript, at any depth: the layout of
    /// Claude Code (`<id>.jsonl` and `<id>/subagents/…`) and of pi
    /// (`<stamp>_<id>.jsonl` and `<stamp>_<id>/…`). A Codex rollout has no
    /// such folder, so it is a session by itself. Any other file (a project's
    /// notes, a legacy format) counts toward the total but toward no session.
    ///
    /// A root that doesn't exist adds nothing. Overlapping roots are counted
    /// once.
    public static func measure(roots: [URL], fileManager: FileManager = .default) -> SessionStorage {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .totalFileAllocatedSizeKey, .fileAllocatedSizeKey]
        var seenRoots: [String] = []
        var bytes: Int64 = 0
        var fileCount = 0
        var sessions: [String: Int64] = [:]
        var rootBytes: [String: Int64] = [:]

        // Shortest first, so a folder inside another root is always seen after
        // it. Overlap is judged on resolved paths, but each root is walked as
        // given, so the paths reported are the ones its source lists.
        let ordered = roots.map { (root: $0.standardizedFileURL,
                                   canonical: $0.standardizedFileURL.resolvingSymlinksInPath().path) }
            .sorted { $0.canonical.count < $1.canonical.count }
        for (root, canonical) in ordered {
            if seenRoots.contains(where: { canonical == $0 || canonical.hasPrefix($0 + "/") }) { continue }
            seenRoots.append(canonical)
            // Paths relative to the root: the URL-based walk can report a root
            // given as /var/… under /private/var/…, which no source lists.
            guard let walk = fileManager.enumerator(atPath: root.path) else { continue }
            let before = bytes
            defer { if bytes > before { rootBytes[root.path] = bytes - before } }

            // The transcript each folder belongs to (relative path, "" is the
            // root), so the sibling check runs once per folder, not per file.
            var owners: [String: String?] = ["": nil]
            func owner(of folder: String) -> String? {
                if let known = owners[folder] { return known }
                let parent = Self.split(folder).folder
                let found = owner(of: parent)
                    ?? (fileManager.fileExists(atPath: root.path + "/" + folder + ".jsonl") ? folder + ".jsonl" : nil)
                owners[folder] = found
                return found
            }

            while let relative = walk.nextObject() as? String {
                let url = root.appendingPathComponent(relative)
                guard let values = try? url.resourceValues(forKeys: keys), values.isRegularFile == true else { continue }
                let size = Int64(values.totalFileAllocatedSize ?? values.fileAllocatedSize ?? 0)
                bytes += size
                fileCount += 1
                let (folder, name) = Self.split(relative)
                let session = owner(of: folder)
                    ?? (name.hasSuffix(".jsonl") || name.hasSuffix(".jsonl.zst") ? relative : nil)
                if let session { sessions[root.appendingPathComponent(session).path, default: 0] += size }
            }
        }

        return SessionStorage(bytes: bytes, fileCount: fileCount, bySession: sessions, byRoot: rootBytes)
    }

    /// A walk's relative path as its folder ("" at the root) and its name.
    /// Not `NSString.deletingLastPathComponent`: on Linux it traps on a path
    /// of one component (swift-corelibs-foundation, Swift 6.3.3), which the
    /// CLI meets on every root.
    static func split(_ relative: String) -> (folder: String, name: String) {
        guard let slash = relative.lastIndex(of: "/") else { return ("", relative) }
        return (String(relative[..<slash]), String(relative[relative.index(after: slash)...]))
    }
}
