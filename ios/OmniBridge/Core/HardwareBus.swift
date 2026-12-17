import Foundation

enum BridgeError: LocalizedError {
    case unknownMethod(String)
    case invalidParams(String)
    case permissionDenied(String)
    case unavailable(String)
    case executionFailed(String)

    var errorDescription: String? {
        switch self {
        case .unknownMethod(let m): return "Unknown method: \(m)"
        case .invalidParams(let msg): return "Invalid params: \(msg)"
        case .permissionDenied(let msg): return "Permission denied: \(msg)"
        case .unavailable(let msg): return "Unavailable: \(msg)"
        case .executionFailed(let msg): return "Execution failed: \(msg)"
        }
    }
}

protocol HardwareModule: AnyObject {
    var namespace: String { get }
    var methods: [String] { get }
    func handle(method: String, params: [String: Any]) async throws -> Any
}

final class HardwareBus {
    private var modules: [String: HardwareModule] = [:]
    weak var runtime: DynamicRuntime?
    weak var bridge: BridgeClient?

    func register(_ module: HardwareModule) {
        modules[module.namespace] = module
    }

    func listCapabilities() -> [String] {
        var caps: [String] = []
        for (ns, mod) in modules.sorted(by: { $0.key < $1.key }) {
            for m in mod.methods {
                caps.append("\(ns).\(m)")
            }
        }
        caps.append(contentsOf: [
            "runtime.list_apps",
            "runtime.install_app",
            "runtime.open_app",
            "runtime.delete_app",
            "runtime.push_html",
            "runtime.eval_js",
            "runtime.list_tools",
            "runtime.register_tool",
            "runtime.unregister_tool",
            "runtime.call_tool",
            "runtime.get_logs",
            "system.capabilities"
        ])
        return caps
    }

    func dispatch(method: String, params: [String: Any]) async throws -> Any {
        if method == "system.capabilities" {
            return [
                "capabilities": listCapabilities(),
                "dynamicTools": runtime?.exportedToolDescriptors() ?? []
            ]
        }

        if method.hasPrefix("runtime.") {
            guard let runtime = runtime else {
                throw BridgeError.unavailable("DynamicRuntime not initialized")
            }
            let sub = String(method.dropFirst("runtime.".count))
            return try await runtime.handle(method: sub, params: params)
        }

        if method.hasPrefix("tool.") {
            guard let runtime = runtime else {
                throw BridgeError.unavailable("DynamicRuntime not initialized")
            }
            let toolName = String(method.dropFirst("tool.".count))
            return try await runtime.invokeDynamicTool(name: toolName, args: params)
        }

        let parts = method.split(separator: ".", maxSplits: 1).map(String.init)
        guard parts.count == 2 else {
            throw BridgeError.unknownMethod(method)
        }
        let namespace = parts[0]
        let action = parts[1]

        guard let module = modules[namespace] else {
            throw BridgeError.unknownMethod(method)
        }
        return try await module.handle(method: action, params: params)
    }
}

enum JSONUtil {
    static func toJSONString(_ object: Any) -> String {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object, options: []),
              let str = String(data: data, encoding: .utf8) else {
            if let s = object as? String {
                if let data = try? JSONSerialization.data(withJSONObject: [s], options: []),
                   let arr = String(data: data, encoding: .utf8), arr.count >= 2 {
                    return String(arr.dropFirst().dropLast())
                }
            }
            return "null"
        }
        return str
    }

    static func sanitize(_ value: Any) -> Any {
        if value is NSNull { return NSNull() }
        if value is String || value is Bool || value is Int || value is Double || value is Float || value is NSNumber {
            if let d = value as? Double, d.isNaN || d.isInfinite { return 0 }
            if let f = value as? Float, f.isNaN || f.isInfinite { return 0 }
            return value
        }
        if let dict = value as? [String: Any] {
            var out: [String: Any] = [:]
            for (k, v) in dict {
                out[k] = sanitize(v)
            }
            return out
        }
        if let arr = value as? [Any] {
            return arr.map { sanitize($0) }
        }
        return String(describing: value)
    }
}
