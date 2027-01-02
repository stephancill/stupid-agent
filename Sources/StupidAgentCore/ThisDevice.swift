/// The device the agent runs on, as the agent and the user read it: "iPhone", "iPad" or "Mac". The app sets it at
/// launch, before any prompt or tool is made; the keyboard, the Mac host and tests keep "iPhone".
public enum ThisDevice {
    nonisolated(unsafe) public static var name = "iPhone"
}
