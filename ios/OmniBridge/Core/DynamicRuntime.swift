import Foundation
import Combine
import WebKit
import JavaScriptCore

struct DynamicToolDefinition: Codable {
    var name: String
    var description: String
    var inputSchemaJSON: String
    var script: String
    var mode: String // "auto", "webview", or "jsc"
}

final class DynamicRuntime: NSObject, ObservableObject, WKScriptMessageHandler {
    @Published var activeAppId: String = "_home"
    @Published var logs: [String] = []

    weak var bus: HardwareBus?
    weak var bridge: BridgeClient?
    weak var webView: WKWebView?

    private var tools: [String: DynamicToolDefinition] = [:]
    private var pendingWebCalls: [String: CheckedContinuation<Any, Error>] = [:]
    private let fileManager = FileManager.default
    private let stateLock = NSLock()

    private var appsRootURL: URL {
        let docs = fileManager.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let url = docs.appendingPathComponent("OmniBridgeApps", isDirectory: true)
        try? fileManager.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private var toolsFileURL: URL {
        let docs = fileManager.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = docs.appendingPathComponent("OmniBridgeTools", isDirectory: true)
        try? fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("tools.json")
    }

    override init() {
        super.init()
        loadPersistedTools()
    }

    func appendLog(_ line: String) {
        let formatter = ISO8601DateFormatter()
        let entry = "[\(formatter.string(from: Date()))] \(line)"
        DispatchQueue.main.async {
            self.logs.append(entry)
            if self.logs.count > 300 {
                self.logs.removeFirst(self.logs.count - 300)
            }
        }
    }

    func makeWebViewConfiguration() -> WKWebViewConfiguration {
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        let ucc = WKUserContentController()
        ucc.add(self, name: "omniBridge")

        let shimJS = """
        (function() {
            if (window.OmniBridge) return;
            const pending = {};
            const localTools = {};
            let seq = 0;

            window.OmniBridge = {
                call: function(method, params) {
                    return new Promise((resolve, reject) => {
                        const id = 'wb_' + (++seq) + '_' + Date.now();
                        pending[id] = { resolve, reject };
                        window.webkit.messageHandlers.omniBridge.postMessage({
                            type: 'call',
                            id: id,
                            method: method,
                            params: params || {}
                        });
                    });
                },
                emit: function(event, data) {
                    window.webkit.messageHandlers.omniBridge.postMessage({
                        type: 'emit',
                        event: event,
                        data: data || {}
                    });
                },
                log: function(msg) {
                    window.webkit.messageHandlers.omniBridge.postMessage({
                        type: 'log',
                        message: String(msg)
                    });
                },
                registerLocalHandler: function(name, fn) {
                    localTools[name] = fn;
                },
                _resolve: function(id, ok, payload) {
                    const p = pending[id];
                    if (!p) return;
                    delete pending[id];
                    if (ok) p.resolve(payload);
                    else p.reject(new Error(String(payload)));
                },
                _invokeTool: async function(callId, name, script, args) {
                    try {
                        let result;
                        if (localTools[name]) {
                            result = await localTools[name](args || {});
                        } else {
                            const AsyncFunction = Object.getPrototypeOf(async function(){}).constructor;
                            const fn = new AsyncFunction('args', 'OmniBridge', script);
                            result = await fn(args || {}, window.OmniBridge);
                        }
                        window.webkit.messageHandlers.omniBridge.postMessage({
                            type: 'eval_result',
                            id: callId,
                            ok: true,
                            result: result === undefined ? null : result
                        });
                    } catch (err) {
                        window.webkit.messageHandlers.omniBridge.postMessage({
                            type: 'eval_result',
                            id: callId,
                            ok: false,
                            error: err && err.stack ? String(err.stack) : String(err)
                        });
                    }
                },
                _evalAsync: async function(callId, script) {
                    try {
                        const AsyncFunction = Object.getPrototypeOf(async function(){}).constructor;
                        const fn = new AsyncFunction('OmniBridge', script);
                        const result = await fn(window.OmniBridge);
                        window.webkit.messageHandlers.omniBridge.postMessage({
                            type: 'eval_result',
                            id: callId,
                            ok: true,
                            result: result === undefined ? null : result
                        });
                    } catch (err) {
                        window.webkit.messageHandlers.omniBridge.postMessage({
                            type: 'eval_result',
                            id: callId,
                            ok: false,
                            error: err && err.stack ? String(err.stack) : String(err)
                        });
                    }
                }
            };
        })();
        """
        ucc.addUserScript(WKUserScript(source: shimJS, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        config.userContentController = ucc
        return config
    }

    func loadDefaultOrLastApp() {
        let savedApp = UserDefaults.standard.string(forKey: "omnibridge.activeAppId") ?? "_home"
        if savedApp != "_home", appIndexURL(savedApp) != nil {
            openAppSync(savedApp)
        } else {
            loadBuiltInHome()
        }
    }

    func loadBuiltInHome() {
        DispatchQueue.main.async {
            self.activeAppId = "_home"
            UserDefaults.standard.set("_home", forKey: "omnibridge.activeAppId")
            self.webView?.loadHTMLString(Self.defaultDashboardHTML, baseURL: self.appsRootURL)
        }
    }

    // MARK: - WKScriptMessageHandler
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any],
              let type = body["type"] as? String else { return }

        switch type {
        case "log":
            if let msg = body["message"] as? String {
                appendLog("[JS] \(msg)")
            }
        case "emit":
            if let ev = body["event"] as? String {
                let data = body["data"] as? [String: Any] ?? [:]
                Task { @MainActor in
                    self.bridge?.sendEvent(ev, data: data)
                }
            }
        case "eval_result":
            guard let id = body["id"] as? String else { return }
            stateLock.lock()
            let cont = pendingWebCalls.removeValue(forKey: id)
            stateLock.unlock()
            let ok = body["ok"] as? Bool ?? false
            if ok {
                cont?.resume(returning: body["result"] ?? NSNull())
            } else {
                let err = body["error"] as? String ?? "Unknown JS error"
                cont?.resume(throwing: BridgeError.executionFailed(err))
            }
        case "call":
            guard let id = body["id"] as? String,
                  let method = body["method"] as? String else { return }
            let params = body["params"] as? [String: Any] ?? [:]
            Task {
                do {
                    guard let bus = self.bus else { throw BridgeError.unavailable("Bus unavailable") }
                    let result = try await bus.dispatch(method: method, params: params)
                    let payloadJSON = JSONUtil.toJSONString(["v": JSONUtil.sanitize(result)])
                    let js = "window.OmniBridge && window.OmniBridge._resolve(\(JSONUtil.toJSONString(id)), true, (\(payloadJSON)).v);"
                    await MainActor.run {
                        self.webView?.evaluateJavaScript(js, completionHandler: nil)
                    }
                } catch {
                    let errJSON = JSONUtil.toJSONString(error.localizedDescription)
                    let js = "window.OmniBridge && window.OmniBridge._resolve(\(JSONUtil.toJSONString(id)), false, \(errJSON));"
                    await MainActor.run {
                        self.webView?.evaluateJavaScript(js, completionHandler: nil)
                    }
                }
            }
        default:
            break
        }
    }

    // MARK: - Runtime RPC Handler
    func handle(method: String, params: [String: Any]) async throws -> Any {
        switch method {
        case "list_apps":
            return ["activeApp": activeAppId, "apps": listInstalledApps()]

        case "install_app":
            guard let appId = params["app_id"] as? String, !appId.isEmpty else {
                throw BridgeError.invalidParams("Missing app_id")
            }
            let safeId = sanitizeAppId(appId)
            let appDir = appsRootURL.appendingPathComponent(safeId, isDirectory: true)
            try fileManager.createDirectory(at: appDir, withIntermediateDirectories: true)

            if let html = params["html"] as? String {
                try html.write(to: appDir.appendingPathComponent("index.html"), atomically: true, encoding: .utf8)
            }
            if let files = params["files"] as? [String: String] {
                for (relPath, content) in files {
                    let cleanRel = relPath.replacingOccurrences(of: "..", with: "")
                    let fileURL = appDir.appendingPathComponent(cleanRel)
                    try fileManager.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try content.write(to: fileURL, atomically: true, encoding: .utf8)
                }
            }
            let openNow = params["open"] as? Bool ?? true
            if openNow {
                openAppSync(safeId)
            }
            appendLog("Installed mini-app '\(safeId)'")
            return ["installed": safeId, "opened": openNow]

        case "open_app":
            let appId = params["app_id"] as? String ?? "_home"
            if appId == "_home" {
                loadBuiltInHome()
                return ["activeApp": "_home"]
            }
            let safeId = sanitizeAppId(appId)
            guard appIndexURL(safeId) != nil else {
                throw BridgeError.invalidParams("App '\(safeId)' not installed")
            }
            openAppSync(safeId)
            return ["activeApp": safeId]

        case "delete_app":
            guard let appId = params["app_id"] as? String else {
                throw BridgeError.invalidParams("Missing app_id")
            }
            let safeId = sanitizeAppId(appId)
            let appDir = appsRootURL.appendingPathComponent(safeId, isDirectory: true)
            if fileManager.fileExists(atPath: appDir.path) {
                try fileManager.removeItem(at: appDir)
            }
            if activeAppId == safeId {
                loadBuiltInHome()
            }
            return ["deleted": safeId]

        case "push_html":
            guard let html = params["html"] as? String else {
                throw BridgeError.invalidParams("Missing html")
            }
            let appId = sanitizeAppId(params["app_id"] as? String ?? "live")
            let appDir = appsRootURL.appendingPathComponent(appId, isDirectory: true)
            try fileManager.createDirectory(at: appDir, withIntermediateDirectories: true)
            try html.write(to: appDir.appendingPathComponent("index.html"), atomically: true, encoding: .utf8)
            openAppSync(appId)
            appendLog("Pushed live HTML to '\(appId)'")
            return ["activeApp": appId, "bytes": html.utf8.count]

        case "eval_js":
            guard let script = params["script"] as? String else {
                throw BridgeError.invalidParams("Missing script")
            }
            let mode = params["mode"] as? String ?? "webview"
            if mode == "jsc" {
                return try await evalInJSC(script: script, args: params["args"] as? [String: Any] ?? [:])
            }
            return try await evalInWebView(script: script)

        case "list_tools":
            return ["tools": exportedToolDescriptors()]

        case "register_tool":
            guard let name = params["name"] as? String, !name.isEmpty,
                  let script = params["script"] as? String, !script.isEmpty else {
                throw BridgeError.invalidParams("Requires name and script")
            }
            let description = params["description"] as? String ?? "Dynamic on-device tool \(name)"
            let schemaObj = params["input_schema"] as? [String: Any] ?? [
                "type": "object",
                "properties": [String: Any]()
            ]
            let mode = params["mode"] as? String ?? "auto"
            let def = DynamicToolDefinition(
                name: name,
                description: description,
                inputSchemaJSON: JSONUtil.toJSONString(schemaObj),
                script: script,
                mode: mode
            )
            stateLock.lock()
            tools[name] = def
            stateLock.unlock()
            persistTools()
            appendLog("Registered dynamic tool '\(name)'")
            await MainActor.run {
                self.bridge?.sendEvent("tools_changed", data: ["tools": self.exportedToolDescriptors()])
            }
            return ["registered": name, "totalTools": tools.count]

        case "unregister_tool":
            guard let name = params["name"] as? String else {
                throw BridgeError.invalidParams("Missing name")
            }
            stateLock.lock()
            let removed = tools.removeValue(forKey: name) != nil
            stateLock.unlock()
            persistTools()
            await MainActor.run {
                self.bridge?.sendEvent("tools_changed", data: ["tools": self.exportedToolDescriptors()])
            }
            return ["removed": removed, "name": name]

        case "call_tool":
            guard let name = params["name"] as? String else {
                throw BridgeError.invalidParams("Missing name")
            }
            let args = params["args"] as? [String: Any] ?? [:]
            return try await invokeDynamicTool(name: name, args: args)

        case "get_logs":
            let limit = params["limit"] as? Int ?? 100
            let slice = Array(logs.suffix(max(1, min(limit, 300))))
            return ["logs": slice]

        default:
            throw BridgeError.unknownMethod("runtime.\(method)")
        }
    }

    func invokeDynamicTool(name: String, args: [String: Any]) async throws -> Any {
        stateLock.lock()
        let def = tools[name]
        stateLock.unlock()

        guard let tool = def else {
            throw BridgeError.unknownMethod("tool.\(name)")
        }
        if tool.mode == "jsc" {
            return try await evalInJSC(script: tool.script, args: args)
        }
        if tool.mode == "webview" || webView != nil {
            return try await invokeToolInWebView(name: tool.name, script: tool.script, args: args)
        }
        return try await evalInJSC(script: tool.script, args: args)
    }

    func exportedToolDescriptors() -> [[String: Any]] {
        stateLock.lock()
        let snapshot = Array(tools.values).sorted(by: { $0.name < $1.name })
        stateLock.unlock()

        return snapshot.map { t in
            var schema: Any = ["type": "object", "properties": [String: Any]()]
            if let data = t.inputSchemaJSON.data(using: .utf8),
               let parsed = try? JSONSerialization.jsonObject(with: data) {
                schema = parsed
            }
            return [
                "name": t.name,
                "description": t.description,
                "inputSchema": schema,
                "mode": t.mode
            ]
        }
    }

    // MARK: - Execution Helpers
    private func evalInWebView(script: String) async throws -> Any {
        guard let webView = webView else {
            throw BridgeError.unavailable("WKWebView not mounted")
        }
        let callId = UUID().uuidString
        return try await withCheckedThrowingContinuation { cont in
            stateLock.lock()
            pendingWebCalls[callId] = cont
            stateLock.unlock()

            let js = "window.OmniBridge._evalAsync(\(JSONUtil.toJSONString(callId)), \(JSONUtil.toJSONString(script)));"
            DispatchQueue.main.async {
                webView.evaluateJavaScript(js) { _, err in
                    if let err = err {
                        self.stateLock.lock()
                        let c = self.pendingWebCalls.removeValue(forKey: callId)
                        self.stateLock.unlock()
                        c?.resume(throwing: BridgeError.executionFailed(err.localizedDescription))
                    }
                }
            }
        }
    }

    private func invokeToolInWebView(name: String, script: String, args: [String: Any]) async throws -> Any {
        guard let webView = webView else {
            return try await evalInJSC(script: script, args: args)
        }
        let callId = UUID().uuidString
        return try await withCheckedThrowingContinuation { cont in
            stateLock.lock()
            pendingWebCalls[callId] = cont
            stateLock.unlock()

            let js = "window.OmniBridge._invokeTool(\(JSONUtil.toJSONString(callId)), \(JSONUtil.toJSONString(name)), \(JSONUtil.toJSONString(script)), \(JSONUtil.toJSONString(args)));"
            DispatchQueue.main.async {
                webView.evaluateJavaScript(js) { _, err in
                    if let err = err {
                        self.stateLock.lock()
                        let c = self.pendingWebCalls.removeValue(forKey: callId)
                        self.stateLock.unlock()
                        c?.resume(throwing: BridgeError.executionFailed(err.localizedDescription))
                    }
                }
            }
        }
    }

    private func evalInJSC(script: String, args: [String: Any]) async throws -> Any {
        return try await withCheckedThrowingContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                guard let ctx = JSContext() else {
                    cont.resume(throwing: BridgeError.executionFailed("Failed to create JSContext"))
                    return
                }
                var jsError: String?
                ctx.exceptionHandler = { _, exception in
                    jsError = exception?.toString() ?? "JS exception"
                }

                let callBridge: @convention(block) (String, String) -> String = { method, paramsJSON in
                    var params: [String: Any] = [:]
                    if let data = paramsJSON.data(using: .utf8),
                       let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                        params = parsed
                    }
                    let sem = DispatchSemaphore(value: 0)
                    var outJSON = "{\"ok\":false,\"error\":\"No bus\"}"
                    Task {
                        do {
                            guard let bus = self.bus else { throw BridgeError.unavailable("No bus") }
                            let res = try await bus.dispatch(method: method, params: params)
                            outJSON = JSONUtil.toJSONString(["ok": true, "result": JSONUtil.sanitize(res)])
                        } catch {
                            outJSON = JSONUtil.toJSONString(["ok": false, "error": error.localizedDescription])
                        }
                        sem.signal()
                    }
                    sem.wait()
                    return outJSON
                }
                ctx.setObject(callBridge, forKeyedSubscript: "_nativeCall" as NSString)
                ctx.evaluateScript("""
                    const OmniBridge = {
                        callSync: function(method, params) {
                            const raw = _nativeCall(method, JSON.stringify(params || {}));
                            const parsed = JSON.parse(raw);
                            if (!parsed.ok) throw new Error(parsed.error || 'Bridge error');
                            return parsed.result;
                        }
                    };
                """)

                let wrapper = """
                (function() {
                    const args = \(JSONUtil.toJSONString(args));
                    const __fn = function(args, OmniBridge) { \(script) };
                    const __res = __fn(args, OmniBridge);
                    return JSON.stringify({ result: __res === undefined ? null : __res });
                })();
                """
                let val = ctx.evaluateScript(wrapper)
                if let err = jsError {
                    cont.resume(throwing: BridgeError.executionFailed(err))
                    return
                }
                if let str = val?.toString(),
                   let data = str.data(using: .utf8),
                   let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    cont.resume(returning: obj["result"] ?? NSNull())
                } else {
                    cont.resume(returning: val?.toObject() ?? NSNull())
                }
            }
        }
    }

    // MARK: - Persistence
    private func sanitizeAppId(_ id: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let cleaned = id.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" }
        return String(cleaned)
    }

    private func appIndexURL(_ appId: String) -> URL? {
        let index = appsRootURL.appendingPathComponent(appId, isDirectory: true).appendingPathComponent("index.html")
        return fileManager.fileExists(atPath: index.path) ? index : nil
    }

    private func listInstalledApps() -> [String] {
        guard let items = try? fileManager.contentsOfDirectory(at: appsRootURL, includingPropertiesForKeys: nil) else {
            return []
        }
        return items.filter { url in
            fileManager.fileExists(atPath: url.appendingPathComponent("index.html").path)
        }.map { $0.lastPathComponent }.sorted()
    }

    private func openAppSync(_ appId: String) {
        guard let indexURL = appIndexURL(appId) else { return }
        DispatchQueue.main.async {
            self.activeAppId = appId
            UserDefaults.standard.set(appId, forKey: "omnibridge.activeAppId")
            self.webView?.loadFileURL(indexURL, allowingReadAccessTo: self.appsRootURL)
        }
    }

    private func loadPersistedTools() {
        guard let data = try? Data(contentsOf: toolsFileURL),
              let decoded = try? JSONDecoder().decode([DynamicToolDefinition].self, from: data) else { return }
        stateLock.lock()
        for t in decoded {
            tools[t.name] = t
        }
        stateLock.unlock()
    }

    private func persistTools() {
        stateLock.lock()
        let arr = Array(tools.values)
        stateLock.unlock()
        if let data = try? JSONEncoder().encode(arr) {
            try? data.write(to: toolsFileURL, options: .atomic)
        }
    }

    static let defaultDashboardHTML = """
    <!doctype html>
    <html>
    <head>
      <meta name="viewport" content="width=device-width, initial-scale=1, viewport-fit=cover" />
      <style>
        :root { color-scheme: dark; --bg: #0b0f17; --card: #141b29; --accent: #4f8cff; --text: #eef2ff; --muted: #8ea0c0; }
        body { margin: 0; font-family: -apple-system, BlinkMacSystemFont, sans-serif; background: var(--bg); color: var(--text); padding: 18px; }
        h1 { font-size: 22px; margin: 0 0 6px; }
        p { color: var(--muted); font-size: 14px; margin: 0 0 18px; line-height: 1.45; }
        .grid { display: grid; grid-template-columns: 1fr 1fr; gap: 10px; margin-bottom: 16px; }
        button { background: var(--card); color: var(--text); border: 1px solid #25324b; border-radius: 12px; padding: 14px 10px; font-size: 14px; font-weight: 600; }
        button:active { background: var(--accent); }
        pre { background: #070a10; border: 1px solid #1d273b; border-radius: 12px; padding: 12px; font-size: 12px; overflow: auto; max-height: 45vh; white-space: pre-wrap; word-break: break-word; }
      </style>
    </head>
    <body>
      <h1>OmniBridge Shell Ready</h1>
      <p>Your AI MCP server can push live apps, UI updates, and custom tools straight into this view without rebuilding the IPA.</p>
      <div class="grid">
        <button onclick="run('device.info')">Device Info</button>
        <button onclick="run('device.haptic', {style:'medium'})">Haptic Pulse</button>
        <button onclick="toggleTorch()">Toggle Torch</button>
        <button onclick="run('sensors.motion_snapshot')">Motion Snapshot</button>
        <button onclick="run('sensors.location')">GPS Location</button>
        <button onclick="run('ble.scan', {duration: 3})">Scan BLE (3s)</button>
      </div>
      <pre id="out">Tap a quick test or connect your PC MCP relay in Settings...</pre>
      <script>
        let torchOn = false;
        async function run(method, params) {
          const el = document.getElementById('out');
          el.textContent = 'Running ' + method + '...';
          try {
            const res = await window.OmniBridge.call(method, params || {});
            el.textContent = JSON.stringify(res, null, 2);
          } catch (e) {
            el.textContent = 'Error: ' + e.message;
          }
        }
        async function toggleTorch() {
          torchOn = !torchOn;
          await run('camera.torch', { on: torchOn, level: 0.7 });
        }
      </script>
    </body>
    </html>
    """
}
