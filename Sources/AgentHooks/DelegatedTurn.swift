import Foundation

/// A turn that another agent asked for, in a thread that agent made. Its result goes back to
/// the agent that delegated it, which reports to the person in its own turn, so its end is not
/// news to the person. A prompt the person types into the same thread starts a turn of their own.
public enum DelegatedTurn {
    /// T3 Code's note, at the start of a prompt, that the message came through its tools.
    static let sentByAgentPrefix = "[T3 Code:"
    /// Claude Code's report that background work finished, which it sends as a prompt.
    static let backgroundWorkPrefix = "<task-notification>"
    /// A thread T3 Code launched for the person is theirs, like one they opened.
    static let launchedThreadPrefix = "mcp:launch:"

    /// `thread` is the `T3CODE_THREAD_ID` of the hook's environment. T3 Code gives a thread the
    /// person opened a plain UUID and a thread an agent made some longer name (`mcp:<uuid>`,
    /// `thread:delegated-task:...`), so every name that is not the person's counts as an agent's.
    /// Codex does not pass the variable to its hooks; there a prompt T3 Code marks as an agent's is
    /// taken at its word.
    public static func isDelegated(prompt: String?, thread: String?) -> Bool {
        let text = (prompt ?? "").drop { $0.isWhitespace }
        let belongsToPerson = thread.map { UUID(uuidString: $0) != nil || $0.hasPrefix(launchedThreadPrefix) }
        if text.hasPrefix(sentByAgentPrefix) { return belongsToPerson != true }
        if text.hasPrefix(backgroundWorkPrefix) { return belongsToPerson == false }
        return false
    }
}
