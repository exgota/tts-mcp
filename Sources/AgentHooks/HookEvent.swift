import Foundation

/// The JSON a hook of Claude Code or Codex receives on standard input, reduced to the fields
/// tts-mcp reads. Missing and unknown fields are tolerated, so a newer agent does not break the hook.
public struct HookEvent: Equatable {
    public var name: String
    public var sessionIdentifier: String
    public var workingDirectory: String?
    /// Stop: Claude's final text. StopFailure: the error text.
    public var lastAssistantMessage: String?
    public var notificationType: String?
    public var toolName: String?
    /// StopFailure: `rate_limit`, `server_error` and so on.
    public var errorType: String?
    public var sessionTitle: String?
    /// UserPromptSubmit: what the person typed.
    public var prompt: String?
    /// PostToolUse on `speak` with `when: "turn_end"`: the line the agent left for the end of the turn.
    public var turnEndNote: String?
    /// Stop: background tasks and scheduled wakeups still pending. The session will resume by
    /// itself, so the turn is paused rather than finished.
    public var pendingWork: Int
    /// What the agent program calls the turn: Claude Code's `prompt_id`, Codex's `turn_id`. A
    /// message sent while the turn runs carries the same one (see `TurnLedger.recordPrompt`).
    public var turnIdentifier: String?
    /// The event is a subagent's (`agent_id`). Codex gives a subagent its parent's session, so
    /// its prompt is not the person's and its `speak` call is not the parent's.
    public var isSubagent = false
    /// PostToolUse: the tool reported an error, so nothing was spoken.
    public var toolFailed = false

    public init(
        name: String, sessionIdentifier: String = "session", workingDirectory: String? = nil,
        lastAssistantMessage: String? = nil, notificationType: String? = nil, toolName: String? = nil,
        errorType: String? = nil, sessionTitle: String? = nil, prompt: String? = nil, turnEndNote: String? = nil,
        pendingWork: Int = 0
    ) {
        self.name = name
        self.sessionIdentifier = sessionIdentifier
        self.workingDirectory = workingDirectory
        self.lastAssistantMessage = lastAssistantMessage
        self.notificationType = notificationType
        self.toolName = toolName
        self.errorType = errorType
        self.sessionTitle = sessionTitle
        self.prompt = prompt
        self.turnEndNote = turnEndNote
        self.pendingWork = pendingWork
    }

    public init?(json data: Data) {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let name = object["hook_event_name"] as? String
        else { return nil }
        func text(_ key: String) -> String? {
            guard let value = object[key] as? String, !value.isEmpty else { return nil }
            return value
        }
        let input = object["tool_input"] as? [String: Any]
        let note = input?["when"] as? String == "turn_end" ? input?["text"] as? String : nil
        self.init(
            name: name, sessionIdentifier: text("session_id") ?? "session",
            workingDirectory: text("cwd"), lastAssistantMessage: text("last_assistant_message"),
            notificationType: text("notification_type"), toolName: text("tool_name"),
            errorType: text("error"), sessionTitle: text("session_title"), prompt: text("prompt"),
            turnEndNote: note.flatMap { $0.isEmpty ? nil : $0 },
            pendingWork: ((object["background_tasks"] as? [Any])?.count ?? 0)
                + ((object["session_crons"] as? [Any])?.count ?? 0))
        turnIdentifier = text("prompt_id") ?? text("turn_id")
        isSubagent = text("agent_id") != nil
        let response = object["tool_response"] as? [String: Any]
        toolFailed = (response?["isError"] as? Bool ?? response?["is_error"] as? Bool) == true
    }
}

public enum ProjectName {
    /// The project a directory belongs to, named after the main checkout's folder, also from a
    /// linked worktree (T3 Code keeps one per thread, named after the branch). Nil for the home
    /// folder, which names no project.
    public static func of(directory: String?) -> String? {
        checkout(of: directory)?.lastPathComponent
    }

    /// The main checkout a directory belongs to, also from a linked worktree; the directory itself
    /// outside a repository. Nil for the home folder.
    public static func checkout(of directory: String?) -> URL? {
        guard let directory, !directory.isEmpty else { return nil }
        let start = URL(fileURLWithPath: directory).standardizedFileURL
        guard start.path != FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path else { return nil }
        var current = start
        while current.pathComponents.count > 1 {
            let marker = current.appendingPathComponent(".git")
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: marker.path, isDirectory: &isDirectory) {
                if !isDirectory.boolValue, let main = mainCheckout(worktreeMarker: marker) { return main }
                return current
            }
            current = current.deletingLastPathComponent()
        }
        return start
    }

    /// A linked worktree's `.git` is a file: `gitdir: <main>/.git/worktrees/<name>`, absolute or
    /// relative to the worktree. A submodule's (`.git/modules/<name>`) is not a worktree: nil.
    private static func mainCheckout(worktreeMarker: URL) -> URL? {
        guard let contents = try? String(contentsOf: worktreeMarker, encoding: .utf8),
              let line = contents.split(separator: "\n").first, line.hasPrefix("gitdir: ")
        else { return nil }
        let gitDirectory = URL(
            fileURLWithPath: line.dropFirst(8).trimmingCharacters(in: .whitespaces),
            relativeTo: worktreeMarker.deletingLastPathComponent())
        let components = gitDirectory.standardizedFileURL.pathComponents
        guard let index = components.lastIndex(of: ".git"), index > 0, index + 1 < components.count,
              components[index + 1] == "worktrees"
        else { return nil }
        return URL(fileURLWithPath: NSString.path(withComponents: Array(components[..<index])))
    }
}
