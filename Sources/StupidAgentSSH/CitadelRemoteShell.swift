import Citadel
import Crypto
import Foundation
import Logging
import NIOCore
import NIOPosix
import NIOSSH
#if canImport(Network)
import NIOTransportServices
#endif
import StupidAgentCore

/// ssh and scp for the shell tool, with Citadel. Each command opens its own connection with the app's key, checks the
/// host key against known_hosts, and closes when it's done or cancelled.
public struct CitadelRemoteShell: RemoteShell {
    let identity: @Sendable () throws -> SSHIdentity
    let knownHosts: KnownHosts
    /// The most a command's output may hold in memory before it's cut off.
    static let outputLimit = 16 * 1024 * 1024
    static let chunkSize: UInt32 = 32 * 1024
    /// Citadel logs every SFTP request at info level; only problems are worth printing.
    static let sftpLogger: Logger = {
        var logger = Logger(label: "net.stupidtech.StupidAgent.sftp")
        logger.logLevel = .warning
        return logger
    }()
    /// Without Network.framework: one thread for every connection; Citadel would otherwise start one per connection
    /// and never stop it.
    static let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)

    public init(identity: @escaping @Sendable () throws -> SSHIdentity = { try SSHIdentity.loadOrCreate() }, knownHosts: KnownHosts = .standard) {
        self.identity = identity
        self.knownHosts = knownHosts
    }

    public func run(_ command: String, on destination: SSHDestination, notes: @escaping @Sendable (String) -> Void) async throws -> RemoteCommandResult {
        try await withClient(destination, notes: notes) { client in
            let stream = try await client.executeCommandStream(command)
            var stdout = Data()
            var stderr = Data()
            var exitCode = 0
            do {
                for try await chunk in stream {
                    switch chunk {
                    case let .stdout(buffer): stdout.append(contentsOf: buffer.readableBytesView)
                    case let .stderr(buffer): stderr.append(contentsOf: buffer.readableBytesView)
                    }
                    if stdout.count + stderr.count > Self.outputLimit {
                        stderr.append(Data("\n[Stopped reading: the output passed \(Self.outputLimit / 1024 / 1024) MB. Save it to a file on the computer and copy it with scp.]\n".utf8))
                        break
                    }
                }
            } catch let failed as SSHClient.CommandFailed {
                exitCode = failed.exitCode
            }
            try Task.checkCancellation()
            return RemoteCommandResult(stdout: stdout, stderr: stderr, exitCode: exitCode)
        }
    }

    public func download(_ remotePath: String, from destination: SSHDestination, to local: URL, notes: @escaping @Sendable (String) -> Void) async throws -> Int64 {
        try await withClient(destination, notes: notes) { client in
            try await client.withSFTP(logger: Self.sftpLogger) { sftp in
                try await sftp.withFile(filePath: Self.sftpPath(remotePath), flags: .read) { file in
                    FileManager.default.createFile(atPath: local.path, contents: nil)
                    let handle = try FileHandle(forWritingTo: local)
                    defer { try? handle.close() }
                    var offset: UInt64 = 0
                    while true {
                        try Task.checkCancellation()
                        let chunk = try await file.read(from: offset, length: Self.chunkSize)
                        guard chunk.readableBytes > 0 else { break }
                        try handle.write(contentsOf: Data(chunk.readableBytesView))
                        offset += UInt64(chunk.readableBytes)
                    }
                    return Int64(offset)
                }
            }
        }
    }

    public func upload(_ local: URL, to remotePath: String, on destination: SSHDestination, notes: @escaping @Sendable (String) -> Void) async throws -> String {
        try await withClient(destination, notes: notes) { client in
            try await client.withSFTP(logger: Self.sftpLogger) { sftp in
                var path = Self.sftpPath(remotePath)
                let name = local.lastPathComponent
                if path.isEmpty || path == "." || path == "~" {
                    path = name
                } else if path.hasSuffix("/") {
                    path += name
                } else if let attributes = try? await sftp.getAttributes(at: path), let mode = attributes.permissions, mode & 0o170000 == 0o040000 {
                    path += "/" + name
                }
                let handle = try FileHandle(forReadingFrom: local)
                defer { try? handle.close() }
                try await sftp.withFile(filePath: path, flags: [.write, .create, .truncate]) { file in
                    var offset: UInt64 = 0
                    while let data = try handle.read(upToCount: Int(Self.chunkSize)), !data.isEmpty {
                        try Task.checkCancellation()
                        try await file.write(ByteBuffer(bytes: data), at: offset)
                        offset += UInt64(data.count)
                    }
                }
                return path
            }
        }
    }

    /// SFTP paths are relative to the home directory, which `~/` means in scp.
    static func sftpPath(_ path: String) -> String {
        if path == "~" { return "." }
        if path.hasPrefix("~/") { return String(path.dropFirst(2)) }
        return path
    }

    /// Opens the TCP connection with Network.framework where there is one, as SwiftNIO advises on Apple platforms (it
    /// follows VPNs and wakes the cellular radio), then starts SSH on it. Elsewhere (the Linux checks) NIO's sockets.
    private static func connect(
        _ destination: SSHDestination, authenticationMethod: SSHAuthenticationMethod, hostKeyValidator: SSHHostKeyValidator
    ) async throws -> SSHClient {
        #if canImport(Network)
        let channel = try await NIOTSConnectionBootstrap(group: NIOTSEventLoopGroup.singleton)
            .connectTimeout(.seconds(15))
            // A refused connection fails now rather than waiting for the network to change.
            .channelOption(NIOTSChannelOptions.waitForActivity, value: false)
            .channelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandler(HoldReadsUntilSSHStarts())
                    try channel.pipeline.syncOperations.addHandler(HandshakeGuard(), name: HandshakeGuard.name)
                }
            }
            .connect(host: destination.host, port: destination.port)
            .get()
        do {
            let client = try await SSHClient.connect(on: channel, authenticationMethod: authenticationMethod, hostKeyValidator: hostKeyValidator)
            try? await channel.pipeline.removeHandler(name: HandshakeGuard.name).get()
            return client
        } catch {
            try? await channel.close()
            throw error
        }
        #else
        return try await SSHClient.connect(
            host: destination.host, port: destination.port, authenticationMethod: authenticationMethod,
            hostKeyValidator: hostKeyValidator, reconnect: .never, group: group,
            channelHandlers: [HandshakeGuard()], connectTimeout: .seconds(15))
        #endif
    }

    /// Connects, runs `body` and closes the connection, also when the command is stopped.
    private func withClient<T: Sendable>(_ destination: SSHDestination, notes: @escaping @Sendable (String) -> Void, _ body: @escaping @Sendable (SSHClient) async throws -> T) async throws -> T {
        let identity = try identity()
        let key = try Curve25519.Signing.PrivateKey(rawRepresentation: identity.privateKey.rawRepresentation)
        let check = HostKeyCheck(knownHosts: knownHosts, destination: destination, notes: notes)
        let client: SSHClient
        do {
            client = try await Self.connect(
                destination,
                authenticationMethod: .ed25519(username: destination.user, privateKey: key),
                hostKeyValidator: .custom(check))
        } catch {
            if let refusal = check.refusal { throw ShellError(refusal) }
            if error is AuthenticationFailed || (error as? CitadelError) == .unauthorized || "\(error)".contains("allAuthenticationOptionsFailed") {
                throw ShellError("""
                \(destination) refused the app's key. Add this line to ~/.ssh/authorized_keys for \(destination.user) on \
                \(destination.host) (the user can copy it from Settings → SSH):
                \(identity.publicKeyLine)
                """)
            }
            throw ShellError("Couldn't connect to \(destination): \(Self.describe(error))")
        }
        let connection = Connection(client: client)
        return try await withTaskCancellationHandler {
            do {
                let result = try await body(connection.client)
                await connection.close()
                return result
            } catch {
                await connection.close()
                if error is CancellationError || error is ShellError { throw error }
                throw ShellError(Self.describe(error))
            }
        } onCancel: {
            Task { await connection.close() }
        }
    }

    static func describe(_ error: Error) -> String {
        if case let .errorStatus(status) = error as? SFTPError {
            return status.message.isEmpty ? "\(status.errorCode)" : status.message
        }
        if let error = error as? IOError { return error.description }
        if let error = error as? LocalizedError, let description = error.errorDescription { return description }
        return String(describing: error)
    }
}

#if canImport(Network)
/// Holds what the server sends until the SSH handler is in the pipeline. Citadel adds its handlers to a connected
/// channel, and the server's greeting can arrive before then, when nothing would read it. The SSH handler's first act
/// is writing the client's version, so the first write releases what was held, in order, and removes this handler.
private final class HoldReadsUntilSSHStarts: ChannelDuplexHandler, RemovableChannelHandler {
    typealias InboundIn = ByteBuffer
    typealias OutboundIn = ByteBuffer

    private var held: [NIOAny] = []
    private var started = false

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        if started { context.fireChannelRead(data) } else { held.append(data) }
    }

    func channelReadComplete(context: ChannelHandlerContext) {
        if started { context.fireChannelReadComplete() }
    }

    func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
        context.write(data, promise: promise)
        guard !started else { return }
        started = true
        // After this write returns, so the SSH handler sees the server's greeting once it has sent its own.
        context.eventLoop.assumeIsolated().execute {
            let held = self.held
            self.held = []
            for data in held { context.fireChannelRead(data) }
            if !held.isEmpty { context.fireChannelReadComplete() }
            context.pipeline.syncOperations.removeHandler(context: context, promise: nil)
        }
    }
}
#endif

/// Fails a login that doesn't finish. Citadel 0.9 waits for the login with no time limit and doesn't notice the
/// server closing the connection first, so a server that never answers, or isn't an SSH server, would leave the
/// command waiting forever. This fails the handshake with an error after 20 seconds or when the connection closes;
/// once logged in, it's removed (or, without Network.framework, stays and is harmless: Citadel's promise is
/// already kept).
private final class HandshakeGuard: ChannelInboundHandler, RemovableChannelHandler {
    typealias InboundIn = Any
    static let name = "stupid-agent-handshake-guard"
    static let limit = TimeAmount.seconds(20)

    private var deadline: Scheduled<Void>?
    private var loggedIn = false

    func handlerAdded(context: ChannelHandlerContext) {
        let loop = context.eventLoop.assumeIsolated()
        deadline = loop.scheduleTask(in: Self.limit) {
            context.fireErrorCaught(ShellError("The server didn't finish logging in within \(Self.limit.nanoseconds / 1_000_000_000) seconds. Is it an SSH server, on that port?"))
            context.close(promise: nil)
        }
    }

    func handlerRemoved(context: ChannelHandlerContext) {
        deadline?.cancel()
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if event is UserAuthSuccessEvent {
            loggedIn = true
            deadline?.cancel()
        }
        context.fireUserInboundEventTriggered(event)
    }

    func channelInactive(context: ChannelHandlerContext) {
        if !loggedIn {
            deadline?.cancel()
            context.fireErrorCaught(ShellError("The server closed the connection before logging in. Is it an SSH server, on that port?"))
        }
        context.fireChannelInactive()
    }
}

/// The client, which Citadel doesn't mark Sendable, shared with the cancellation handler that closes it. Its
/// channel is safe to close from any thread.
private final class Connection: @unchecked Sendable {
    let client: SSHClient

    init(client: SSHClient) {
        self.client = client
    }

    func close() async {
        try? await client.close()
    }
}

/// Trusts a host on first use and refuses one whose key changed, saying why.
private final class HostKeyCheck: NIOSSHClientServerAuthenticationDelegate, @unchecked Sendable {
    let knownHosts: KnownHosts
    let destination: SSHDestination
    let notes: @Sendable (String) -> Void
    /// Why the host was refused, for the error the connection then fails with.
    private(set) var refusal: String?

    init(knownHosts: KnownHosts, destination: SSHDestination, notes: @escaping @Sendable (String) -> Void) {
        self.knownHosts = knownHosts
        self.destination = destination
        self.notes = notes
    }

    func validateHostKey(hostKey: NIOSSHPublicKey, validationCompletePromise: EventLoopPromise<Void>) {
        let key = String(openSSHPublicKey: hostKey)
        let entry = KnownHosts.Entry(host: destination.knownHostsName, key: key)
        do {
            switch try knownHosts.check(host: destination.knownHostsName, key: key) {
            case .known:
                validationCompletePromise.succeed(())
            case .added:
                notes("Added \(destination.knownHostsName) to known hosts (\(entry.keyType) \(entry.fingerprint)).")
                validationCompletePromise.succeed(())
            case let .changed(saved):
                let old = KnownHosts.Entry(host: destination.knownHostsName, key: saved)
                refusal = """
                The host key of \(destination.knownHostsName) changed (it was \(old.keyType) \(old.fingerprint), now \
                \(entry.keyType) \(entry.fingerprint)), so the app didn't connect: someone could be intercepting the \
                connection. If the computer was reinstalled or its keys changed, the user can forget the old key in \
                Settings → SSH.
                """
                validationCompletePromise.fail(InvalidHostKey())
            }
        } catch {
            refusal = "Couldn't check the host key against known hosts: \(error.localizedDescription)"
            validationCompletePromise.fail(error)
        }
    }

    struct InvalidHostKey: Error {}
}
