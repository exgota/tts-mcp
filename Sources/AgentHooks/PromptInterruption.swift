/// What a new prompt silences: the person is back at the keyboard, so finished-turn news and the
/// prompting session's own alerts are stale. An urgent alert of another session (an approval or a
/// question that blocks that agent) is still news, so it keeps playing or waiting.
public enum PromptInterruption {
    public static func makesObsolete(alertSession: String?, urgent: Bool, promptSession: String) -> Bool {
        !urgent || alertSession == promptSession
    }
}
