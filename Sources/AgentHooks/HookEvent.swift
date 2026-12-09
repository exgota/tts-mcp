import Foundation

/// The JSON a Claude Code hook receives on standard input, reduced to the fields tts-mcp reads.
/// Missing and unknown fields are tolerated, so a newer Claude Code does not break the hook.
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
    /// Stop: background tasks and scheduled wakeups still pending. The session will resume by
    /// itself, so the turn is paused rather than finished.
    public var pendingWork: Int

    public init(
        name: String, sessionIdentifier: String = "session", workingDirectory: String? = nil,
        lastAssistantMessage: String? = nil, notificationType: String? = nil, toolName: String? = nil,
        errorType: String? = nil, sessionTitle: String? = nil, prompt: String? = nil, pendingWork: Int = 0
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
        self.init(
            name: name, sessionIdentifier: text("session_id") ?? "session",
            workingDirectory: text("cwd"), lastAssistantMessage: text("last_assistant_message"),
            notificationType: text("notification_type"), toolName: text("tool_name"),
            errorType: text("error"), sessionTitle: text("session_title"), prompt: text("prompt"),
            pendingWork: ((object["background_tasks"] as? [Any])?.count ?? 0)
                + ((object["session_crons"] as? [Any])?.count ?? 0))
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
