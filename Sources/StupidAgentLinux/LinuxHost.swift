import Foundation
import StupidAgentCore

/// The app's Linux machine, in builds made with STUPID_AGENT_LINUX=1 (see Package.swift); nil in every other build.
public enum LinuxHost {
    public static var isIncluded: Bool {
        #if LINUX_MACHINE
        true
        #else
        false
        #endif
    }

    public static func machine(workspace: URL) -> (any LinuxMachine)? {
        #if LINUX_MACHINE
        AlpineMachine.shared(workspace: workspace)
        #else
        nil
        #endif
    }
}
