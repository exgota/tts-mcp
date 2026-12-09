import Foundation

extension NotificationSettings {
    /// The voice configured for the project `directory` belongs to: the longest path key that covers
    /// the directory or its main checkout, else a key equal to the project name (without case), else
    /// nil for the default voice. Path keys start with `/` or `~`.
    public func projectVoice(
        forDirectory directory: String?, home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> String? {
        guard !projectVoices.isEmpty, let directory, !directory.isEmpty else { return nil }
        let checkout = ProjectName.checkout(of: directory)
        let candidates = [URL(fileURLWithPath: directory), checkout].compactMap { $0?.resolvingSymlinksInPath().path }
        var best: (length: Int, voice: String)?
        for (key, voice) in projectVoices where Self.isPath(key) {
            let expanded = key.hasPrefix("~") ? home.path + key.dropFirst() : key
            let path = URL(fileURLWithPath: expanded).resolvingSymlinksInPath().path
            let covers = candidates.contains { $0 == path || $0.hasPrefix(path.hasSuffix("/") ? path : path + "/") }
            if covers, path.count > best?.length ?? -1 { best = (path.count, voice) }
        }
        if let best { return best.voice }
        guard let name = checkout?.lastPathComponent else { return nil }
        return projectVoices.first { !Self.isPath($0.key) && $0.key.caseInsensitiveCompare(name) == .orderedSame }?.value
    }

    private static func isPath(_ key: String) -> Bool { key.hasPrefix("/") || key.hasPrefix("~") }
}
