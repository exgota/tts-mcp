import Foundation

/// Claude Code's built-in commands that manage the session instead of asking the agent for work.
///
/// Claude Code 2.1.336 runs these without a UserPromptSubmit or Stop hook, interactive or not, so
/// nothing is announced for them. Should a client pass one through as a prompt, the Stop that
/// follows it stays silent. Commands that start a real turn (`/init`, `/review`, skills and custom
/// commands) are not in the list and are announced like any other turn.
public enum SessionCommand {
    static let names: Set<String> = [
        "add-dir", "agents", "clear", "compact", "config", "context", "cost", "doctor", "exit", "export",
        "fast", "help", "hooks", "login", "logout", "mcp", "memory", "model", "permissions", "resume",
        "rewind", "status", "usage",
    ]

    /// The command a prompt runs, without its slash, when it is one of `names`.
    public static func name(in prompt: String?) -> String? {
        guard let prompt else { return nil }
        let text = prompt.drop { $0.isWhitespace }
        guard text.first == "/" else { return nil }
        let name = text.dropFirst().prefix { !$0.isWhitespace }.lowercased()
        return names.contains(name) ? name : nil
    }
}
