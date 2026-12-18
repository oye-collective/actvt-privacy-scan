import Foundation

/// The messages a session exchanged with other Claude Code sessions (#105),
/// from its loaded transcript: what it sent with `SendMessage` (and wasn't
/// refused) and what arrived from another session. Messages to and reports from its own
/// subagents are part of its own work, so they are left out.
///
/// Claude Code names the other session as it lists it (`ListAgents`), or
/// addresses it by its socket, which reads as the name that session's own
/// messages give it. The transcripts don't record which session file goes by
/// that name, so it stays a name.
public struct SessionMessages: Sendable, Hashable {
    public enum Direction: Sendable, Hashable { case sent, received }

    public struct Message: Sendable, Hashable {
        public let direction: Direction
        /// The other session's name; nil when an arrival didn't carry one.
        public let peer: String?
        public let text: String
        public let timestamp: Date
        /// The turn that holds it, to jump to.
        public let recordUUID: String
    }

    /// In transcript order.
    public let messages: [Message]

    public var sentCount: Int { messages.filter { $0.direction == .sent }.count }
    public var receivedCount: Int { messages.filter { $0.direction == .received }.count }
    public var isEmpty: Bool { messages.isEmpty }

    public init(_ transcript: AgentTranscript) {
        var messages: [Message] = []
        for turn in transcript.turns {
            switch turn {
            case let .assistant(uuid, blocks, timestamp):
                for case let .toolUse(id, name, input) in blocks {
                    guard let sent = ClaudeSentMessage(toolName: name, input: input), !sent.toSubagent,
                          // One that wasn't delivered wasn't sent (B-103).
                          transcript.toolResultsByID[id]?.isError != true else { continue }
                    messages.append(Message(direction: .sent, peer: sent.recipientName(transcript.peerNames), text: sent.text,
                                            timestamp: timestamp, recordUUID: uuid))
                }
            case let .message(uuid, .session(name), text, timestamp):
                messages.append(Message(direction: .received, peer: name, text: text,
                                        timestamp: timestamp, recordUUID: uuid))
            case .message(_, .subagent, _, _), .user, .systemNotification:
                continue
            }
        }
        self.messages = messages
    }
}
