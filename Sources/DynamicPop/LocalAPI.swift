import Foundation
import Network

/// Tiny HTTP server bound to 127.0.0.1 only, so scripts and hooks can push events:
///   GET /notify?app=WhatsApp&group=Project%20Team&sender=Rina&text=Hi
///   GET /ai?tool=codex&state=thinking|running|done|idle|error&detail=...
///   GET /media?title=...&artist=...&app=Music&playing=1   (or &clear=1)
///   GET /health
final class LocalAPI {
    typealias Handler = @MainActor (_ path: String, _ query: [String: String]) -> (status: Int, body: String)

    private var listener: NWListener?

    init?(port: UInt16, handler: @escaping Handler) {
        let params = NWParameters.tcp
        params.requiredInterfaceType = .loopback
        guard let nwPort = NWEndpoint.Port(rawValue: port),
              let listener = try? NWListener(using: params, on: nwPort) else { return nil }

        listener.newConnectionHandler = { connection in
            connection.start(queue: .main)
            // Drop connections that never finish their request, so they can't pile up.
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { connection.cancel() }
            connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { data, _, _, _ in
                let request = String(decoding: data ?? Data(), as: UTF8.self)
                let lines = request.components(separatedBy: "\r\n")
                let requestLine = lines.first ?? ""
                let parts = requestLine.split(separator: " ")

                // Only local tools should talk to this API. A web page in a browser can't reach it:
                // cross-site requests and any request with an Origin header are refused, and the Host
                // must be localhost (this also blocks DNS-rebinding tricks).
                let headers = Dictionary(lines.dropFirst().compactMap { line -> (String, String)? in
                    guard let colon = line.firstIndex(of: ":") else { return nil }
                    let name = line[..<colon].lowercased()
                    let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                    return (name, value)
                }, uniquingKeysWith: { first, _ in first })
                let host = headers["host"] ?? ""
                let allowedHosts = ["127.0.0.1:\(port)", "localhost:\(port)", "127.0.0.1", "localhost"]
                let fromWebPage = headers["origin"] != nil || headers["sec-fetch-site"] == "cross-site"
                let badHost = !host.isEmpty && !allowedHosts.contains(host)

                var result = (status: 400, body: "bad request")
                if fromWebPage || badHost {
                    result = (403, "forbidden")
                } else if parts.count >= 2, let comps = URLComponents(string: "http://127.0.0.1" + String(parts[1])) {
                    var query: [String: String] = [:]
                    // Form-encoded values write a space as "+", which URLComponents leaves as "+". A real plus
                    // sign is sent as %2B, so turning "+" into a space is safe.
                    for item in comps.queryItems ?? [] {
                        query[item.name] = (item.value ?? "").replacingOccurrences(of: "+", with: " ")
                    }
                    // Connections run on the main queue, so we are on the main actor here.
                    let path = comps.path
                    result = MainActor.assumeIsolated { handler(path, query) }
                }

                let reason = result.status == 200 ? "OK" : "Error"
                let response = """
                HTTP/1.1 \(result.status) \(reason)\r
                Content-Type: text/plain; charset=utf-8\r
                Content-Length: \(result.body.utf8.count)\r
                Connection: close\r
                \r
                \(result.body)
                """
                connection.send(content: Data(response.utf8),
                                completion: .contentProcessed { _ in connection.cancel() })
            }
        }
        listener.start(queue: .main)
        self.listener = listener
    }

    func stop() {
        listener?.cancel()
        listener = nil
    }
}
