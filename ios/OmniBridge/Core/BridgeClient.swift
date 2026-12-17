import Foundation
import Combine
import UIKit
import Network

struct DiscoveredRelay: Identifiable, Hashable {
    let id: String
    let name: String
    let wsURL: String
}

@MainActor
final class BridgeClient: ObservableObject {
    @Published var serverURL: String {
        didSet { UserDefaults.standard.set(serverURL, forKey: "omnibridge.serverURL") }
    }
    @Published var authToken: String {
        didSet { UserDefaults.standard.set(authToken, forKey: "omnibridge.authToken") }
    }
    @Published var connectionState: String = "Disconnected"
    @Published var isConnected: Bool = false
    @Published var discoveredRelays: [DiscoveredRelay] = []
    @Published var lastError: String?

    let bus = HardwareBus()
    let runtime = DynamicRuntime()
    let deviceModule = DeviceSystemModule()
    let sensorsModule = SensorsModule()
    let cameraAudioModule = CameraAudioModule()
    let bluetoothModule = BluetoothModule()
    let personalDataModule = PersonalDataModule()
    let networkToolsModule = NetworkToolsModule()

    private var webSocketTask: URLSessionWebSocketTask?
    private var session: URLSession
    private var reconnectTask: Task<Void, Never>?
    private var pingTask: Task<Void, Never>?
    private var shouldStayConnected = false
    private var browser: NWBrowser?
    private var pendingShortcutCallbacks: [String: CheckedContinuation<[String: String], Error>] = [:]

    let deviceId: String

    init() {
        self.serverURL = UserDefaults.standard.string(forKey: "omnibridge.serverURL") ?? "ws://192.168.1.100:8765/ws"
        self.authToken = UserDefaults.standard.string(forKey: "omnibridge.authToken") ?? ""
        if let savedId = UserDefaults.standard.string(forKey: "omnibridge.deviceId") {
            self.deviceId = savedId
        } else {
            let newId = UIDevice.current.identifierForVendor?.uuidString ?? UUID().uuidString
            UserDefaults.standard.set(newId, forKey: "omnibridge.deviceId")
            self.deviceId = newId
        }

        let cfg = URLSessionConfiguration.default
        cfg.waitsForConnectivity = true
        self.session = URLSession(configuration: cfg)

        runtime.bus = bus
        runtime.bridge = self
        bus.runtime = runtime
        bus.bridge = self

        deviceModule.bridge = self
        bus.register(deviceModule)
        bus.register(sensorsModule)
        bus.register(cameraAudioModule)
        bus.register(bluetoothModule)
        bus.register(personalDataModule)
        bus.register(networkToolsModule)

        startBonjourDiscovery()
    }

    func connect() {
        shouldStayConnected = true
        disconnectInternal()
        lastError = nil

        guard var components = URLComponents(string: serverURL.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = components.scheme, (scheme == "ws" || scheme == "wss") else {
            lastError = "Invalid WebSocket URL (use ws:// or wss://)"
            connectionState = "Invalid URL"
            return
        }

        if !authToken.isEmpty {
            var items = components.queryItems ?? []
            if !items.contains(where: { $0.name == "token" }) {
                items.append(URLQueryItem(name: "token", value: authToken))
                components.queryItems = items
            }
        }

        guard let finalURL = components.url else {
            lastError = "Could not build URL"
            return
        }

        connectionState = "Connecting..."
        runtime.appendLog("Connecting to \(finalURL.absoluteString)")
        let task = session.webSocketTask(with: finalURL)
        self.webSocketTask = task
        task.resume()

        sendHello()
        receiveLoop(for: task)
        startPingLoop(for: task)
    }

    func disconnect() {
        shouldStayConnected = false
        reconnectTask?.cancel()
        disconnectInternal()
        connectionState = "Disconnected"
        isConnected = false
    }

    private func disconnectInternal() {
        pingTask?.cancel()
        pingTask = nil
        webSocketTask?.cancel(with: .goingAway, reason: nil)
        webSocketTask = nil
    }

    private func sendHello() {
        UIDevice.current.isBatteryMonitoringEnabled = true
        let payload: [String: Any] = [
            "type": "hello",
            "deviceId": deviceId,
            "deviceName": UIDevice.current.name,
            "model": UIDevice.current.model,
            "systemName": UIDevice.current.systemName,
            "systemVersion": UIDevice.current.systemVersion,
            "activeApp": runtime.activeAppId,
            "capabilities": bus.listCapabilities(),
            "dynamicTools": runtime.exportedToolDescriptors()
        ]
        sendJSON(payload)
    }

    func sendEvent(_ event: String, data: [String: Any]) {
        sendJSON([
            "type": "event",
            "event": event,
            "deviceId": deviceId,
            "data": JSONUtil.sanitize(data)
        ])
    }

    private func sendJSON(_ obj: [String: Any]) {
        guard let task = webSocketTask else { return }
        let text = JSONUtil.toJSONString(JSONUtil.sanitize(obj))
        task.send(.string(text)) { [weak self] error in
            if let error = error {
                Task { @MainActor in
                    self?.handleDisconnect(error.localizedDescription)
                }
            }
        }
    }

    private func receiveLoop(for task: URLSessionWebSocketTask) {
        task.receive { [weak self] result in
            Task { @MainActor in
                guard let self = self, self.webSocketTask === task else { return }
                switch result {
                case .success(let message):
                    if !self.isConnected {
                        self.isConnected = true
                        self.connectionState = "Connected"
                        self.lastError = nil
                        self.runtime.appendLog("Connected to MCP relay")
                    }
                    switch message {
                    case .string(let text):
                        self.handleIncomingText(text)
                    case .data(let data):
                        if let text = String(data: data, encoding: .utf8) {
                            self.handleIncomingText(text)
                        }
                    @unknown default:
                        break
                    }
                    self.receiveLoop(for: task)
                case .failure(let error):
                    self.handleDisconnect(error.localizedDescription)
                }
            }
        }
    }

    private func startPingLoop(for task: URLSessionWebSocketTask) {
        pingTask?.cancel()
        pingTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 20_000_000_000)
                guard let self = self, self.webSocketTask === task else { break }
                task.sendPing { err in
                    if let err = err {
                        Task { @MainActor in
                            self.handleDisconnect(err.localizedDescription)
                        }
                    }
                }
            }
        }
    }

    private func handleDisconnect(_ reason: String) {
        isConnected = false
        lastError = reason
        connectionState = shouldStayConnected ? "Reconnecting..." : "Disconnected"
        runtime.appendLog("WS disconnected: \(reason)")
        disconnectInternal()

        guard shouldStayConnected else { return }
        reconnectTask?.cancel()
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard !Task.isCancelled else { return }
            self?.connect()
        }
    }

    private func handleIncomingText(_ text: String) {
        guard let data = text.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = json["type"] as? String else { return }

        switch type {
        case "welcome":
            isConnected = true
            connectionState = "Connected"
            lastError = nil
        case "ping":
            sendJSON(["type": "pong", "ts": Date().timeIntervalSince1970])
        case "rpc_request":
            guard let id = json["id"] as? String,
                  let method = json["method"] as? String else { return }
            let params = json["params"] as? [String: Any] ?? [:]
            runtime.appendLog("RPC ← \(method)")
            Task {
                do {
                    let result = try await self.bus.dispatch(method: method, params: params)
                    await MainActor.run {
                        self.sendJSON([
                            "type": "rpc_response",
                            "id": id,
                            "ok": true,
                            "result": JSONUtil.sanitize(result)
                        ])
                    }
                } catch {
                    await MainActor.run {
                        self.runtime.appendLog("RPC error (\(method)): \(error.localizedDescription)")
                        self.sendJSON([
                            "type": "rpc_response",
                            "id": id,
                            "ok": false,
                            "error": error.localizedDescription
                        ])
                    }
                }
            }
        default:
            break
        }
    }

    // MARK: - Shortcuts Callback URL Support
    func registerShortcutWait(id: String) async throws -> [String: String] {
        return try await withCheckedThrowingContinuation { cont in
            pendingShortcutCallbacks[id] = cont
            Task {
                try? await Task.sleep(nanoseconds: 45_000_000_000)
                if let pending = self.pendingShortcutCallbacks.removeValue(forKey: id) {
                    pending.resume(throwing: BridgeError.executionFailed("Timed out waiting for omnibridge://callback"))
                }
            }
        }
    }

    func handleIncomingURL(_ url: URL) {
        guard url.scheme?.lowercased() == "omnibridge" else { return }
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        var queryMap: [String: String] = [:]
        for item in components?.queryItems ?? [] {
            queryMap[item.name] = item.value ?? ""
        }
        runtime.appendLog("Callback URL: \(url.absoluteString)")
        if let id = queryMap["id"], let cont = pendingShortcutCallbacks.removeValue(forKey: id) {
            cont.resume(returning: queryMap)
        }
        sendEvent("shortcut_callback", data: [
            "host": url.host ?? "",
            "path": url.path,
            "query": queryMap
        ])
    }

    // MARK: - Bonjour Discovery
    func startBonjourDiscovery() {
        browser?.cancel()
        let params = NWParameters.tcp
        params.includePeerToPeer = true
        let b = NWBrowser(for: .bonjourWithTXTRecord(type: "_omnibridge._tcp", domain: nil), using: params)
        b.browseResultsChangedHandler = { [weak self] results, _ in
            var found: [DiscoveredRelay] = []
            for r in results {
                if case .service(let name, _, _, _) = r.endpoint {
                    if case .bonjour(let txt) = r.metadata, let wsURL = txt["ws_url"] {
                        found.append(DiscoveredRelay(id: wsURL, name: name, wsURL: wsURL))
                    }
                }
            }
            Task { @MainActor in
                self?.discoveredRelays = found.sorted(by: { $0.name < $1.name })
            }
        }
        b.start(queue: .main)
        browser = b
    }
}
