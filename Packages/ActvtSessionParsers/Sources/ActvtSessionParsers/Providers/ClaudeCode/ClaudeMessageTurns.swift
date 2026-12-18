import Foundation

/// A turn another session's message started (#105, part 2): the message, who
/// sent it, and every response the turn used, its subagents' included.
public struct SessionMessageTurn: Sendable, Hashable {
    public init(recordUUID: String, peer: String?, timestamp: Date, responses: [ClaudeResponseUsage]) {
        self.recordUUID = recordUUID
        self.peer = peer
        self.timestamp = timestamp
        self.responses = responses
    }

    /// The message's record, as the transcript's `.message` turn has it.
    public let recordUUID: String
    /// The other session's name; nil when the message didn't carry one.
    public let peer: String?
    public let timestamp: Date
    public let responses: [ClaudeResponseUsage]
}

extension ClaudeTranscriptParser.ParsedRecord {
    /// Whether this record opens a turn: a user record that isn't a tool
    /// result, whoever wrote it (the person, another session, a subagent's
    /// report, a task notification, a scheduled wakeup). A compaction's
    /// summary and Claude Code's own system records come in the middle of a
    /// turn, and so does anything a subagent wrote in the session's own file.
    var opensTurn: Bool {
        switch self {
        case let .userText(_, _, _, _, _, isSidechain):
            return !isSidechain
        case .message:
            return true
        case let .systemNotification(_, subtype, _, _, _):
            return subtype != "compact_summary" && !ClaudeTranscriptParser.allowedSystemSubtypes.contains(subtype)
        case .userToolResults, .assistant, .memorySources, .aiTitle, .customTitle, .command:
            return false
        }
    }
}

extension ClaudeProjectsLocator {
    /// The turns other sessions' messages started, in file order, each with
    /// the responses it used, counted once as the index counts them.
    ///
    /// A turn runs from the record that opened it to the next one that opens
    /// a turn. A subagent's transcript has no such records, so its responses
    /// go to the turn that was running when they came.
    public static func messageTurns(of session: DiscoveredSession, root: URL = defaultProjectsURL) throws
        -> [SessionMessageTurn]
    {
        let files = usageFiles(of: session, root: root)
        var counter = ClaudeResponseCounter()
        // Every turn's start, and which message turn it is (nil: not one).
        var starts: [(at: Date, turn: Int?)] = []
        var turns: [(uuid: String, peer: String?, at: Date, responses: [ClaudeResponseUsage])] = []

        try AgentTranscriptLineReader.forEachLine(in: files.main) { data in
            // Only user and assistant records open turns or carry usage; the
            // rest (attachments, API request copies) is most of the file.
            guard data.range(of: userMarker) != nil || data.range(of: assistantMarker) != nil,
                  let record = ClaudeTranscriptParser.parse(data)?.record else { return }
            if record.opensTurn {
                if case let .message(uuid, .session(peer), _, _, timestamp) = record {
                    turns.append((uuid, peer, timestamp, []))
                    starts.append((timestamp, turns.count - 1))
                } else if let at = record.openedAt {
                    starts.append((at, nil))
                }
            }
            if let usage = counter.usage(of: record, subagentTranscript: false),
               let turn = starts.last?.turn {
                turns[turn].responses.append(usage)
            }
        }
        guard !turns.isEmpty else { return [] }

        for url in files.subagents {
            do {
                try AgentTranscriptLineReader.forEachLine(in: url) { data in
                    guard let line = ClaudeTranscriptParser.parse(data),
                          let usage = counter.usage(of: line.record, subagentTranscript: true),
                          let turn = starts.last(where: { $0.at <= usage.timestamp })?.turn else { return }
                    turns[turn].responses.append(usage)
                }
            } catch {
                continue   // as the index does: an unreadable subagent file adds nothing
            }
        }
        return turns.map { SessionMessageTurn(recordUUID: $0.uuid, peer: $0.peer, timestamp: $0.at, responses: $0.responses) }
    }
}

// The quoted words can't occur inside an escaped JSON string, so no user or
// assistant record is skipped (as `responseUsage` filters).
private let userMarker = Data(#""user""#.utf8)
private let assistantMarker = Data(#""assistant""#.utf8)

private extension ClaudeTranscriptParser.ParsedRecord {
    /// When a record that opens a turn was written.
    var openedAt: Date? {
        switch self {
        case let .userText(_, _, t, _, _, _), let .systemNotification(_, _, _, t, _), let .message(_, _, _, _, t):
            return t
        default:
            return nil
        }
    }
}
