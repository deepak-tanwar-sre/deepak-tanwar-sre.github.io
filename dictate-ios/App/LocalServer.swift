import Foundation
import Network

/// Minimal HTTP server bound to the loopback interface (127.0.0.1), so only apps on this iPhone
/// can connect, and only with the shared secret. Keeps running while the app is alive in the
/// background (the audio session keeps it alive).
@MainActor
final class LocalServer {
    typealias Handler = (_ path: String, _ query: [String: String]) async -> LocalLink.Reply

    private var listener: NWListener?
    private let handler: Handler
    private let log: (String) -> Void

    init(log: @escaping (String) -> Void, handler: @escaping Handler) {
        self.log = log
        self.handler = handler
    }

    func start() {
        guard listener == nil, let port = NWEndpoint.Port(rawValue: LocalLink.port) else { return }
        let params = NWParameters.tcp
        params.requiredInterfaceType = .loopback      // never reachable from Wi-Fi or other devices
        params.allowLocalEndpointReuse = true
        do {
            let l = try NWListener(using: params, on: port)
            l.newConnectionHandler = { [weak self] connection in
                MainActor.assumeIsolated { self?.serve(connection) }
            }
            l.stateUpdateHandler = { [weak self] state in
                MainActor.assumeIsolated {
                    switch state {
                    case .ready: self?.log("Keyboard link ready")
                    case .failed(let error):
                        self?.log("Keyboard link failed: \(error.localizedDescription). Restarting")
                        self?.restart()
                    default: break
                    }
                }
            }
            l.start(queue: .main)
            listener = l
        } catch {
            log("Keyboard link could not start: \(error.localizedDescription)")
        }
    }

    private func restart() {
        listener?.cancel()
        listener = nil
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            MainActor.assumeIsolated { self?.start() }
        }
    }

    private func serve(_ connection: NWConnection) {
        connection.start(queue: .main)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, _, _ in
            MainActor.assumeIsolated {
                guard let self else { connection.cancel(); return }
                guard let data, let request = String(data: data, encoding: .utf8),
                      let parsed = Self.parse(request) else {
                    return self.send(status: "400 Bad Request", body: Data(), on: connection)
                }
                let (path, query) = parsed
                guard query["token"] == LocalLink.secret, !LocalLink.secret.isEmpty else {
                    return self.send(status: "403 Forbidden", body: Data(), on: connection)
                }
                Task { @MainActor in
                    let reply = await self.handler(path, query)
                    let body = (try? JSONEncoder().encode(reply)) ?? Data()
                    self.send(status: "200 OK", body: body, on: connection)
                }
            }
        }
    }

    /// "GET /stop?token=abc HTTP/1.1" -> ("/stop", ["token": "abc"])
    private static func parse(_ request: String) -> (String, [String: String])? {
        guard let line = request.split(separator: "\r\n", maxSplits: 1).first else { return nil }
        let parts = line.split(separator: " ")
        guard parts.count >= 2, let components = URLComponents(string: String(parts[1])) else { return nil }
        var query: [String: String] = [:]
        for item in components.queryItems ?? [] { query[item.name] = item.value ?? "" }
        return (components.path, query)
    }

    private func send(status: String, body: Data, on connection: NWConnection) {
        var response = Data("HTTP/1.1 \(status)\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n".utf8)
        response.append(body)
        connection.send(content: response, completion: .contentProcessed { _ in connection.cancel() })
    }
}
