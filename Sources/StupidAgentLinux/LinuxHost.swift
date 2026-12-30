import Foundation
import StupidAgentCore

/// The app's Linux machine: Alpine Linux in SwiptermKit's emulator. None on macOS, where the package builds for
/// `swift test`.
public enum LinuxHost {
    public static func machine(workspace: URL) -> (any LinuxMachine)? {
        #if os(iOS)
        AlpineMachine.shared(workspace: workspace)
        #else
        nil
        #endif
    }
}
