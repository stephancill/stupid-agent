// The agent on a Mac. `serve` (the default) answers requests on stdin, one JSON object a line, for stupid projects;
// `check` lists what the host can use and exits.
#if os(macOS)
import Foundation

switch CommandLine.arguments.dropFirst().first {
case nil, "serve":
    let host = Host(home: Host.defaultHome)
    host.serve()
    dispatchMain()
case "check":
    Host(home: Host.defaultHome).check()
default:
    FileHandle.standardError.write(Data("Usage: stupid-agent-host [serve | check]\n".utf8))
    exit(2)
}
#else
print("stupid-agent-host runs on macOS.")
#endif
