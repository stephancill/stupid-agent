// The app is iOS-only; the guard lets `swift test` build the package on macOS for the core tests.
#if os(iOS)
import CryptoKit
import Foundation
import Network
import Observation
import PiAI
import StupidAgentCore
import StupidAgentLocalModel
import Synchronization
import UIKit

/// Whether the device has a network connection, readable from any thread.
final class Connectivity: Sendable {
    static let shared = Connectivity()
    private let online = Mutex(true)
    private let monitor = NWPathMonitor()

    private init() {
        // The shared instance lives for the app's lifetime.
        monitor.pathUpdateHandler = { [unowned self] path in
            online.withLock { $0 = path.status == .satisfied }
        }
        monitor.start(queue: DispatchQueue(label: "net.stupidtech.StupidAgent.connectivity"))
    }

    var isOnline: Bool { online.withLock { $0 } }

    /// Starts watching, so the first update has arrived by the time a request asks. Until then it reads online.
    static func start() { _ = shared }
}

/// Requests sent to the on-device model or the account's, decided per request from the setting, the connection and
/// whether the model is downloaded.
enum OnDevice {
    static let model = OnDeviceModel.current

    /// Where the model file lives once downloaded.
    nonisolated static var fileURL: URL {
        get throws { model.fileURL(in: try OnDeviceModel.directory()) }
    }

    /// Whether the model is downloaded and this iPhone can run it.
    nonisolated static var isDownloaded: Bool {
        guard isSupported, let url = try? fileURL else { return false }
        return FileManager.default.fileExists(atPath: url.path)
    }

    /// Whether the CPU has dot product (A13 and later): the llama.cpp build uses it (scripts/build-llama-xcframework.sh)
    /// and would crash on an A12 (iPhone XS and XR), which iOS 18 still runs on.
    nonisolated static let isSupported: Bool = {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        return sysctlbyname("hw.optional.arm.FEAT_DotProd", &value, &size, nil, 0) == 0 && value == 1
    }()

    /// `online` for requests that go to the account; `useOnDevice` decides each request.
    static func streamFunction(online: @escaping StreamFunction, useOnDevice: @escaping @Sendable () async -> Bool) -> StreamFunction {
        routing(online: online, onDevice: onDeviceStreamFunction(settings: runnerSettings), model: model, useOnDevice: useOnDevice)
    }

    /// Whether a request with these settings goes to the on-device model now.
    nonisolated static func routes(_ settings: ModelSettings) -> Bool {
        settings.routesToOnDevice(isOnline: Connectivity.shared.isOnline, isDownloaded: isDownloaded)
    }

    /// Metal only while the app is in the foreground: iOS stops a background app's GPU work.
    @Sendable static func runnerSettings() async -> LlamaRunner.Settings {
        #if targetEnvironment(simulator)
        // llama.cpp's Metal backend corrupts memory in the simulator (a crash saving the sequence state); devices
        // and macOS are fine. The simulator's CPU path is slow: minutes for the agent's prompt.
        let gpu = false
        #else
        let gpu = await MainActor.run { UIApplication.shared.applicationState == .active }
        #endif
        let path = (try? fileURL.path) ?? ""
        return LlamaRunner.Settings(path: path, gpu: gpu, contextWindow: model.contextWindow)
    }
}

/// Downloads, verifies and deletes the on-device model file. The download runs in a background URL session, so it
/// continues while the app is in the background; a session made with the same identifier at the next launch picks up
/// one that finished while the app wasn't running.
@MainActor @Observable
final class OnDeviceModelStore {
    enum State: Equatable {
        case absent
        /// This iPhone can't run it (no dot product: A12).
        case unsupported
        case downloading(fraction: Double)
        case verifying
        case ready
        case failed(String)
    }

    private(set) var state: State

    @ObservationIgnored private var session: URLSession!
    @ObservationIgnored private let delegate = DownloadDelegate()

    init() {
        state = !OnDevice.isSupported ? .unsupported : OnDevice.isDownloaded ? .ready : .absent
        let configuration = URLSessionConfiguration.background(withIdentifier: "net.stupidtech.StupidAgent.model-download")
        configuration.isDiscretionary = false
        configuration.sessionSendsLaunchEvents = true
        session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        delegate.onProgress = { [weak self] fraction in
            Task { @MainActor in
                guard let self, case .downloading = self.state else { return }
                self.state = .downloading(fraction: fraction)
            }
        }
        delegate.onFinish = { [weak self] result in
            Task { @MainActor in self?.finish(result) }
        }
        // A download started before the app was closed.
        session.getAllTasks { [weak self] tasks in
            guard !tasks.isEmpty else { return }
            Task { @MainActor in
                if let self, self.state == .absent { self.state = .downloading(fraction: 0) }
            }
        }
    }

    var totalSize: String {
        ByteCountFormatter.string(fromByteCount: OnDevice.model.byteCount, countStyle: .file)
    }

    func download() {
        state = .downloading(fraction: 0)
        session.downloadTask(with: OnDevice.model.url).resume()
    }

    func cancel() {
        session.getAllTasks { tasks in tasks.forEach { $0.cancel() } }
        state = .absent
    }

    func delete() {
        LlamaRunner.shared.cancel()
        LlamaRunner.shared.unload()
        do {
            try FileManager.default.removeItem(at: OnDevice.fileURL)
            state = .absent
        } catch {
            state = .failed("Couldn't delete the model: \(error.localizedDescription)")
        }
    }

    private func finish(_ result: Result<URL, Error>) {
        switch result {
        case let .failure(error):
            if (error as? URLError)?.code == .cancelled { return }
            state = .failed("The download failed: \(error.localizedDescription)")
        case let .success(staged):
            state = .verifying
            Task.detached {
                let outcome = Self.install(staged)
                await MainActor.run { self.state = outcome }
            }
        }
    }

    /// Checks the size and SHA-256, then moves the file into place, excluded from backups.
    nonisolated private static func install(_ staged: URL) -> State {
        let model = OnDevice.model
        defer { try? FileManager.default.removeItem(at: staged) }
        do {
            let size = try FileManager.default.attributesOfItem(atPath: staged.path)[.size] as? Int64
            guard size == model.byteCount else {
                return .failed("The download is the wrong size (\(size ?? 0) bytes, expected \(model.byteCount)). Try again.")
            }
            let handle = try FileHandle(forReadingFrom: staged)
            defer { try? handle.close() }
            var hasher = SHA256()
            while let chunk = try handle.read(upToCount: 8 << 20), !chunk.isEmpty {
                hasher.update(data: chunk)
            }
            let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
            guard digest == model.sha256 else {
                return .failed("The download didn't match the expected checksum. Try again.")
            }
            var destination = try OnDevice.fileURL
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: staged, to: destination)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try destination.setResourceValues(values)
            return .ready
        } catch {
            return .failed("Couldn't save the model: \(error.localizedDescription)")
        }
    }
}

/// The background session's delegate. The finished file must be moved before `didFinishDownloadingTo` returns.
private final class DownloadDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    var onProgress: (@Sendable (Double) -> Void)?
    var onFinish: (@Sendable (Result<URL, Error>) -> Void)?

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData _: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        let expected = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : OnDevice.model.byteCount
        onProgress?(Double(totalBytesWritten) / Double(expected))
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        if let status = (downloadTask.response as? HTTPURLResponse)?.statusCode, !(200 ..< 300).contains(status) {
            onFinish?(.failure(URLError(.badServerResponse, userInfo: [NSLocalizedDescriptionKey: "The server answered \(status)."])))
            return
        }
        let staged = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".gguf")
        do {
            try FileManager.default.moveItem(at: location, to: staged)
            onFinish?(.success(staged))
        } catch {
            onFinish?(.failure(error))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error { onFinish?(.failure(error)) }
    }
}
#endif
