import Foundation
import Network

final class NetworkToolsModule: HardwareModule {
    let namespace = "net"
    let methods = [
        "http_request",
        "tcp_probe"
    ]

    func handle(method: String, params: [String: Any]) async throws -> Any {
        switch method {
        case "http_request":
            guard let urlStr = params["url"] as? String,
                  let url = URL(string: urlStr) else {
                throw BridgeError.invalidParams("Invalid url")
            }
            var req = URLRequest(url: url)
            req.httpMethod = (params["method"] as? String ?? "GET").uppercased()
            req.timeoutInterval = params["timeout"] as? Double ?? 15.0
            if let headers = params["headers"] as? [String: String] {
                for (k, v) in headers {
                    req.setValue(v, forHTTPHeaderField: k)
                }
            }
            if let body = params["body"] as? String {
                req.httpBody = body.data(using: .utf8)
            }
            let (data, resp) = try await URLSession.shared.data(for: req)
            let http = resp as? HTTPURLResponse
            var respHeaders: [String: String] = [:]
            for (k, v) in http?.allHeaderFields ?? [:] {
                respHeaders[String(describing: k)] = String(describing: v)
            }
            let maxBytes = min(data.count, 128_000)
            let bodyStr = String(data: data.prefix(maxBytes), encoding: .utf8) ?? data.prefix(maxBytes).base64EncodedString()
            return [
                "status": http?.statusCode ?? 0,
                "headers": respHeaders,
                "body": bodyStr,
                "bytes": data.count
            ]

        case "tcp_probe":
            guard let host = params["host"] as? String,
                  let portInt = params["port"] as? Int,
                  portInt > 0 && portInt <= 65535,
                  let port = NWEndpoint.Port(rawValue: UInt16(portInt)) else {
                throw BridgeError.invalidParams("Requires valid host and port")
            }
            let timeout = max(0.5, min(10.0, params["timeout"] as? Double ?? 3.0))
            return try await probeTCP(host: host, port: port, timeout: timeout)

        default:
            throw BridgeError.unknownMethod("net.\(method)")
        }
    }

    private func probeTCP(host: String, port: NWEndpoint.Port, timeout: Double) async throws -> [String: Any] {
        let start = Date()
        return try await withCheckedThrowingContinuation { cont in
            let conn = NWConnection(host: NWEndpoint.Host(host), port: port, using: .tcp)
            let queue = DispatchQueue(label: "com.omnibridge.tcpprobe")
            var finished = false

            func finish(_ dict: [String: Any]) {
                guard !finished else { return }
                finished = true
                conn.cancel()
                cont.resume(returning: dict)
            }

            conn.stateUpdateHandler = { state in
                let ms = Date().timeIntervalSince(start) * 1000.0
                switch state {
                case .ready:
                    finish(["reachable": true, "host": host, "port": Int(port.rawValue), "latencyMs": ms])
                case .failed(let err):
                    finish(["reachable": false, "host": host, "port": Int(port.rawValue), "error": err.localizedDescription])
                default:
                    break
                }
            }
            conn.start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeout) {
                finish(["reachable": false, "host": host, "port": Int(port.rawValue), "error": "timeout"])
            }
        }
    }
}
