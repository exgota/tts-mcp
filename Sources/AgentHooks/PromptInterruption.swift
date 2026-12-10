/// What a new prompt silences: the person is back at the keyboard, so finished-turn news and the
/// prompting session's own alerts are stale. An urgent alert of another session (an approval or a
/// question that blocks that agent) is still news, so it keeps playing or waiting.
public enum PromptInterruption {
    public static func makesObsolete(alertSession: String?, urgent: Bool, promptSession: String) -> Bool {
        !urgent || alertSession == promptSession
    }

    /// A line held for the microphone (`HeldLines`) has not been heard, and the prompt the person
    /// just dictated is likely another thread's: only a prompt in the line's own thread makes it
    /// stale. A permission request stays, since the agent may still be waiting for the approval.
    public static func cancelsHeldLine(alertSession: String?, permissionRequest: Bool, promptSession: String) -> Bool {
        !permissionRequest && alertSession == promptSession
    }
}
