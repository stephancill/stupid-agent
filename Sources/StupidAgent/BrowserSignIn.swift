// The app is iOS-only; the guard lets `swift test` build the package on macOS for the core tests.
#if os(iOS)
import AuthenticationServices
import Foundation
import Network
import UIKit

/// A one-shot HTTP server on the loopback interface that waits for an OAuth redirect. Sign in with ChatGPT requires a
/// loopback callback, and OpenRouter accepts one; the sign-in page runs in an `ASWebAuthenticationSession` sheet
/// inside the app, so the app stays in the foreground to answer it.
final class LoopbackServer: @unchecked Sendable {
    let port: UInt16
    private let listeners: [NWListener]
    private let path: String
    private let queue = DispatchQueue(label: "net.stupidtech.StupidAgent.loopback")
    /// Called once, on the main actor, with the callback's full URL.
    private var onCallback: (@MainActor @Sendable (URL) -> Void)?
    private var delivered = false

    /// Listens on `port` (or the next free one of a few) on each of `hosts`, for GET requests to `path`.
    static func start(hosts: [String], port: UInt16, path: String) async throws -> LoopbackServer {
        var lastError: Error?
        for candidate in port ..< port + 10 {
            do {
                return try await LoopbackServer(hosts: hosts, port: candidate, path: path).ready()
            } catch {
                lastError = error
            }
        }
        throw AssistantSignInError("Couldn't listen for the sign-in callback: \(lastError?.localizedDescription ?? "no free port").")
    }

    private init(hosts: [String], port: UInt16, path: String) throws {
        self.port = port
        self.path = path
        listeners = try hosts.map { host in
            let parameters = NWParameters.tcp
            parameters.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!)
            parameters.allowLocalEndpointReuse = true
            return try NWListener(using: parameters)
        }
    }

    /// Starts every listener and waits until all are ready, or throws if one fails (such as a port in use).
    private func ready() async throws -> LoopbackServer {
        for listener in listeners {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let once = Once()
                listener.stateUpdateHandler = { [weak self] state in
                    switch state {
                    case .ready:
                        if once.claim() { continuation.resume() }
                    case let .failed(error):
                        if once.claim() { continuation.resume(throwing: error) }
                        self?.stop()
                    case .cancelled:
                        if once.claim() { continuation.resume(throwing: CancellationError()) }
                    default:
                        break
                    }
                }
                listener.newConnectionHandler = { [weak self] connection in self?.handle(connection) }
                listener.start(queue: queue)
            }
        }
        return self
    }

    func onCallback(_ handler: @escaping @MainActor @Sendable (URL) -> Void) {
        queue.sync { onCallback = handler }
    }

    func stop() {
        for listener in listeners { listener.cancel() }
    }

    private func handle(_ connection: NWConnection) {
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] data, _, _, _ in
            guard let self else { return connection.cancel() }
            let request = String(decoding: data ?? Data(), as: UTF8.self)
            // "GET /auth/callback?code=… HTTP/1.1"
            let parts = request.split(separator: "\r\n").first?.split(separator: " ") ?? []
            let target = parts.count >= 2 ? String(parts[1]) : ""
            guard parts.first == "GET", target.hasPrefix(path), let url = URL(string: "http://127.0.0.1:\(port)\(target)") else {
                return respond(connection, status: "404 Not Found", body: "Not found.")
            }
            respond(connection, status: "200 OK", body: "You can go back to stupid agent to finish signing in.")
            guard !delivered, let onCallback else { return }
            delivered = true
            Task { @MainActor in onCallback(url) }
        }
    }

    private func respond(_ connection: NWConnection, status: String, body: String) {
        let html = "<!doctype html><meta charset=utf-8><meta name=viewport content='width=device-width'><title>stupid agent</title><p style='font:17px system-ui;margin:2em'>\(body)</p>"
        let response = "HTTP/1.1 \(status)\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(html.utf8.count)\r\nConnection: close\r\n\r\n\(html)"
        connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in connection.cancel() })
    }
}

/// True for the first caller only, from any thread.
final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false

    func claim() -> Bool {
        lock.withLock {
            defer { done = true }
            return !done
        }
    }
}

struct AssistantSignInError: Error, LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// Shows a provider's sign-in page in a web authentication sheet and returns the loopback callback URL. The sheet
/// shares Safari's cookies, so someone already signed in to the provider in Safari only approves the app.
@MainActor
final class BrowserSignIn: NSObject, ASWebAuthenticationPresentationContextProviding {
    private var session: ASWebAuthenticationSession?

    func run(url: URL, server: LoopbackServer) async throws -> URL {
        defer {
            server.stop()
            session = nil
        }
        return try await withCheckedThrowingContinuation { continuation in
            let once = Once()
            let finish: @Sendable (Result<URL, Error>) -> Void = { result in
                if once.claim() { continuation.resume(with: result) }
            }
            // The redirect never reaches this scheme: the loopback server takes it, and the sheet is closed then.
            let session = ASWebAuthenticationSession(url: url, callbackURLScheme: "stupidagent") { _, error in
                if let error = error as? ASWebAuthenticationSessionError, error.code == .canceledLogin {
                    finish(.failure(CancellationError()))
                } else {
                    finish(.failure(error ?? AssistantSignInError("The sign-in page closed without signing in.")))
                }
            }
            session.presentationContextProvider = self
            session.prefersEphemeralWebBrowserSession = false
            server.onCallback { [weak session] callback in
                finish(.success(callback))
                session?.cancel()
            }
            self.session = session
            guard session.start() else {
                return finish(.failure(AssistantSignInError("Couldn't open the sign-in page.")))
            }
        }
    }

    /// For a page that answers with a stupidagent:// link, which the sheet hands back.
    func run(url: URL) async throws -> URL {
        defer { session = nil }
        return try await withCheckedThrowingContinuation { continuation in
            let once = Once()
            let finish: @Sendable (Result<URL, Error>) -> Void = { result in
                if once.claim() { continuation.resume(with: result) }
            }
            let session = ASWebAuthenticationSession(url: url, callbackURLScheme: "stupidagent") { callback, error in
                if let callback {
                    finish(.success(callback))
                } else if let error = error as? ASWebAuthenticationSessionError, error.code == .canceledLogin {
                    finish(.failure(CancellationError()))
                } else {
                    finish(.failure(error ?? AssistantSignInError("The sign-in page closed without signing in.")))
                }
            }
            session.presentationContextProvider = self
            session.prefersEphemeralWebBrowserSession = false
            self.session = session
            guard session.start() else {
                return finish(.failure(AssistantSignInError("Couldn't open the sign-in page.")))
            }
        }
    }

    /// For a device-code sign-in: shows the approval page while `work` polls for the result, and closes the page when
    /// it's done. Closing the page first cancels `work`.
    func run<T: Sendable>(url: URL, until work: @escaping @Sendable () async throws -> T) async throws -> T {
        defer { session = nil }
        let worker = Task { try await work() }
        return try await withCheckedThrowingContinuation { continuation in
            let once = Once()
            let finish: @Sendable (Result<T, Error>) -> Void = { result in
                if once.claim() { continuation.resume(with: result) }
            }
            let session = ASWebAuthenticationSession(url: url, callbackURLScheme: "stupidagent") { _, error in
                worker.cancel()
                if let error = error as? ASWebAuthenticationSessionError, error.code == .canceledLogin {
                    finish(.failure(CancellationError()))
                } else {
                    finish(.failure(error ?? AssistantSignInError("The sign-in page closed without signing in.")))
                }
            }
            session.presentationContextProvider = self
            session.prefersEphemeralWebBrowserSession = false
            self.session = session
            guard session.start() else {
                worker.cancel()
                return finish(.failure(AssistantSignInError("Couldn't open the sign-in page.")))
            }
            Task { @MainActor [weak session] in
                do {
                    finish(.success(try await worker.value))
                } catch {
                    finish(.failure(error))
                }
                session?.cancel()
            }
        }
    }

    nonisolated func presentationAnchor(for _: ASWebAuthenticationSession) -> ASPresentationAnchor {
        MainActor.assumeIsolated {
            let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            return scenes.flatMap(\.windows).first(where: \.isKeyWindow) ?? ASPresentationAnchor()
        }
    }
}
#endif
