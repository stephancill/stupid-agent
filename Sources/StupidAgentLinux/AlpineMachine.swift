#if LINUX_MACHINE
import CryptoKit
import Foundation
import StupidAgentCore
import SwiptermKit

/// Alpine Linux in SwiptermKit's emulator, inside the app's process. One machine for the app, started by the first
/// `linux` command and kept until the app closes; its disk stays between launches.
///
/// It boots Alpine's own kernel. SwiptermKit's native one (`SwiptermKernel`) is faster but links Linux, which is GPLv2
/// only, into the app, and LLVM's linker, which builds on Linux use, can't link its symbol aliases.
actor AlpineMachine: LinuxMachine {
    private static let archive = URL(string: "https://dl-cdn.alpinelinux.org/alpine/v3.24/releases/aarch64/alpine-minirootfs-3.24.4-aarch64.tar.gz")!
    /// The packages of the same release. The kernel isn't pinned: Alpine keeps only the newest build.
    private static let packages = URL(string: "https://dl-cdn.alpinelinux.org/alpine/v3.24/main/aarch64/")!
    private static let kernelPackage = "linux-virt"
    private static let archiveSHA256 = "4b14c18f7e90a063b61462ea1462a5732c154bf6adad594974fe6487cd98a8de"
    private static let bootTimeout: TimeInterval = 60
    /// A command printing more than this is stopped, since its output is held in memory.
    private static let outputLimit = 16 * 1024 * 1024

    private static let lock = NSLock()
    nonisolated(unsafe) private static var machine: AlpineMachine?

    /// The one machine: two running from the same disk would corrupt it.
    static func shared(workspace: URL) -> AlpineMachine {
        lock.withLock {
            if let machine { return machine }
            let created = AlpineMachine(workspace: workspace)
            machine = created
            return created
        }
    }

    private struct Boot {
        let id: UUID
        let task: Task<LinuxRuntime, any Error>
    }

    private let sharedFolder: URL
    private let root: URL
    private var boot: Boot?
    private var isResetting = false

    private init(workspace: URL) {
        sharedFolder = workspace.appendingPathComponent(LinuxFolder.name, isDirectory: true)
        root = URL.applicationSupportDirectory.appendingPathComponent("linux/alpine", isDirectory: true)
    }

    func run(_ command: String, notes: @escaping @Sendable (String) -> Void) async throws -> RemoteCommandResult {
        let runtime = try await runtime(notes: notes)
        try Task.checkCancellation()

        let input = try Self.pipe(), output = try Self.pipe(), errors = try Self.pipe()
        // Nothing to type: a program that asks for input sees its end.
        input.writer.close()
        let process: LinuxProcess
        do {
            process = try await runtime.login(
                user: "root", standardInput: input.reader, standardOutput: output.writer, standardError: errors.writer,
                workingDirectory: LinuxFolder.guestPath, command: command,
                environment: ["TERM": "dumb", "LANG": "C.UTF-8"])
        } catch {
            for writer in [output.writer, errors.writer] { writer.close() }
            for reader in [input.reader, output.reader, errors.reader] { reader.close() }
            throw error
        }
        return try await withTaskCancellationHandler {
            async let stdout = Self.collect(output.reader, from: process)
            async let stderr = Self.collect(errors.reader, from: process)
            let termination = await process.termination
            output.writer.close()
            errors.writer.close()
            input.reader.close()
            let result = try await (stdout, stderr)
            try Task.checkCancellation()
            let exitCode = switch termination {
            case let .exited(code): Int(code)
            case let .signaled(signal): 128 + Int(signal.rawValue)
            }
            return RemoteCommandResult(stdout: result.0, stderr: result.1, exitCode: exitCode)
        } onCancel: {
            try? process.send(.kill)
        }
    }

    func reset() async throws {
        guard !isResetting else { throw ShellError("The Linux machine is already being deleted.") }
        isResetting = true
        defer { isResetting = false }
        if let boot {
            // A machine that failed to start has nothing to shut down.
            if let runtime = try? await boot.task.value { await Self.shutDown(runtime) }
            self.boot = nil
        }
        if FileManager.default.fileExists(atPath: root.path) { try FileManager.default.removeItem(at: root) }
    }

    // MARK: Starting

    private func runtime(notes: @escaping @Sendable (String) -> Void) async throws -> LinuxRuntime {
        guard !isResetting else { throw ShellError("The Linux machine is being deleted. Try again in a moment.") }
        if let boot { return try await boot.task.value }
        // Its own task: a command that's stopped or times out doesn't stop the machine others are waiting for.
        let id = UUID()
        let task = Task { try await start(id: id, notes: notes) }
        boot = Boot(id: id, task: task)
        do {
            return try await task.value
        } catch {
            stopped(id)
            throw error
        }
    }

    private func stopped(_ id: UUID) {
        if boot?.id == id { boot = nil }
    }

    private func start(id: UUID, notes: @Sendable (String) -> Void) async throws -> LinuxRuntime {
        if !LinuxRootImage.isInstalled(at: root) {
            try await install()
            notes("Set up a new Alpine Linux machine.")
        }
        try FileManager.default.createDirectory(at: sharedFolder, withIntermediateDirectories: true)
        let started = ContinuousClock.now
        let sharedFolder = sharedFolder
        let runtime = try await LinuxRuntime.boot(LinuxRuntime.Configuration(
            root: root, initMode: .managed, kernel: .installed, hostname: "iphone",
            // Keeps programs in Linux from the services that control the iPhone itself.
            blocksDevicePairing: true,
            haltHandler: { [weak self] _ in Task { await self?.stopped(id) } }
        )) { runtime in
            try await runtime.mount(sharedFolder, at: LinuxFolder.guestPath, readOnly: false)
        }
        do {
            try await runtime.waitReady(timeout: Self.bootTimeout)
        } catch {
            await Self.shutDown(runtime)
            throw error
        }
        let seconds = (ContinuousClock.now - started) / .seconds(1)
        notes("Started Linux in \(seconds.formatted(.number.precision(.fractionLength(1)))) s.")
        return runtime
    }

    /// Downloads Alpine and its kernel (about 45 MB) and writes the disk. The disk only counts as installed once it's
    /// finished, so one left half written is removed first.
    private func install() async throws {
        if FileManager.default.fileExists(atPath: root.path) { try FileManager.default.removeItem(at: root) }
        let downloads = FileManager.default.temporaryDirectory.appendingPathComponent("linux-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: downloads) }

        let archive = try await Self.download(Self.archive, into: downloads)
        let digest = SHA256.hash(data: try Data(contentsOf: archive)).map { String(format: "%02x", $0) }.joined()
        guard digest == Self.archiveSHA256 else {
            throw ShellError("The Alpine Linux download doesn't match its checksum, so it wasn't used.")
        }
        let index = try await Self.download(Self.packages.appendingPathComponent("APKINDEX.tar.gz"), into: downloads)
        let version = try Self.kernelVersion(index: index)
        let kernel = try await Self.download(Self.packages.appendingPathComponent("\(Self.kernelPackage)-\(version).apk"), into: downloads)
        do {
            let builder = try LinuxRootImageBuilder(root: root)
            try await builder.add(.archive(at: archive)) { _ in }
            // Not registered with apk, so an upgrade in Linux can't replace the kernel it boots from.
            _ = try await builder.addPackage(at: kernel) { _ in }
            // The shared folder's files belong to another user than root there, and git refuses such repositories.
            try builder.write(Data("[safe]\n\tdirectory = *\n".utf8), to: "/etc/gitconfig")
            try await builder.finish()
        } catch {
            try? FileManager.default.removeItem(at: root)
            throw error
        }
    }

    private static func download(_ url: URL, into folder: URL) async throws -> URL {
        let (file, response) = try await URLSession.shared.download(from: url)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else {
            throw ShellError("Couldn't download \(url.lastPathComponent) for Alpine Linux: the server answered \(status).")
        }
        let destination = folder.appendingPathComponent(url.lastPathComponent)
        try FileManager.default.moveItem(at: file, to: destination)
        return destination
    }

    /// The kernel package's version in the package index: records separated by blank lines, with `P:` the name and
    /// `V:` the version.
    private static func kernelVersion(index: URL) throws -> String {
        let reader = try LinuxArchiveReader(contentsOf: index)
        while let entry = try reader.next() {
            guard entry.name == "APKINDEX" else { continue }
            for record in String(decoding: try reader.readToEnd(), as: UTF8.self).components(separatedBy: "\n\n") {
                let lines = record.split(separator: "\n")
                guard lines.contains(Substring("P:\(kernelPackage)")), let version = lines.first(where: { $0.hasPrefix("V:") }) else { continue }
                return String(version.dropFirst(2))
            }
        }
        throw ShellError("Alpine Linux's package index has no \(kernelPackage) kernel.")
    }

    /// Shutting down blocks until the machine has stopped.
    private static func shutDown(_ runtime: LinuxRuntime) async {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                runtime.shutdown()
                continuation.resume()
            }
        }
    }

    // MARK: Output

    private static func pipe() throws -> (reader: PipeReader, writer: PipeWriter) {
        var descriptors: [Int32] = [0, 0]
        guard Darwin.pipe(&descriptors) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return (PipeReader(fileDescriptor: descriptors[0]), PipeWriter(fileDescriptor: descriptors[1]))
    }

    private static func collect(_ reader: PipeReader, from process: LinuxProcess) async throws -> Data {
        defer { reader.close() }
        var data = Data()
        var isOverLimit = false
        // Reads on past the limit, so the killed process's last output doesn't block its end.
        while let chunk = try await reader.read() {
            guard !isOverLimit else { continue }
            data.append(chunk)
            if data.count > outputLimit {
                isOverLimit = true
                try? process.send(.kill)
            }
        }
        if isOverLimit {
            throw ShellError("The command was stopped after printing \(outputLimit / 1024 / 1024) MB. Send its output to a file in Linux instead.")
        }
        return data
    }
}
#endif
