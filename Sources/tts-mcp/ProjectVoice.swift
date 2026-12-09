import AgentHooks
import Foundation
import SpeechEngine

/// The voice `project_voices` names for a directory's project, when that voice is installed.
enum ProjectVoice {
    /// The voice to request, or nil for the default; `problem` says why a configured voice was not used.
    static func resolve(_ settings: NotificationSettings, directory: String?) -> (voice: String?, problem: String?) {
        guard let voice = settings.projectVoice(forDirectory: directory) else { return (nil, nil) }
        let folder = ServiceConfiguration.modelDirectory.appendingPathComponent("voices").path
        let installed = ((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? [])
            .filter { $0.hasSuffix(".bin") }.map { String($0.dropLast(4)) }
        guard SpeechSynthesizer.isValid(voice: voice, among: installed) else {
            return (nil, "project voice '\(voice)' is not installed; using the default")
        }
        return (voice, nil)
    }
}
