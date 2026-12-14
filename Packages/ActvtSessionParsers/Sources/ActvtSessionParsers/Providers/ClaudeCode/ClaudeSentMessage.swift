import Foundation

/// A message a Claude Code session sent with its `SendMessage` tool, to
/// another session or to one of its subagents (#105). The call's input is
/// `{"to", "message", "summary"?, "recipient"?, "recipient_kind"?}`;
/// `recipient_kind` is `name` or `session` for another session and `agent`
/// for a subagent, addressed by its id. A call whose message isn't text (a
/// team protocol's structured request) isn't read as one.
public struct ClaudeSentMessage: Sendable, Equatable {
    /// Who it went to: a session's name or address, or a subagent's short id.
    public let recipient: String
    public let toSubagent: Bool
    public let summary: String?
    public let text: String

    public init?(toolName: String, input: String) {
        guard toolName == "SendMessage",
              let object = try? JSONSerialization.jsonObject(with: Data(input.utf8)) as? [String: Any],
              let text = object["message"] as? String ?? object["content"] as? String,
              let to = object["recipient"] as? String ?? object["to"] as? String
        else { return nil }
        toSubagent = object["recipient_kind"] as? String == "agent"
        // Claude Code names a subagent by the first seven characters of its id.
        recipient = toSubagent ? String(to.prefix(7)) : to
        let summary = (object["summary"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.summary = summary?.isEmpty == false ? summary : nil
        self.text = text
    }

    /// Who it went to, by name where the transcript knows one: Claude Code may
    /// address a session by its socket (`uds:/tmp/cc-socks/….sock`), and that
    /// session's own messages name it (`AgentTranscript.peerNames`).
    public func recipientName(_ peerNames: [String: String]) -> String {
        toSubagent ? recipient : peerNames[recipient] ?? recipient
    }
}
