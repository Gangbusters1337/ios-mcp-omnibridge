import Foundation
import UIKit
import UserNotifications
import AVFoundation

final class DeviceSystemModule: NSObject, HardwareModule {
    let namespace = "device"
    let methods = [
        "info",
        "brightness",
        "haptic",
        "clipboard_get",
        "clipboard_set",
        "notify",
        "open_url",
        "run_shortcut",
        "keep_alive"
    ]

    weak var bridge: BridgeClient?
    private var keepAlivePlayer: AVAudioPlayer?
    private(set) var keepAliveEnabled: Bool = false

    func handle(method: String, params: [String: Any]) async throws -> Any {
        switch method {
        case "info":
            return await MainActor.run {
                let dev = UIDevice.current
                dev.isBatteryMonitoringEnabled = true
                let stateStr: String
                switch dev.batteryState {
                case .charging: stateStr = "charging"
                case .full: stateStr = "full"
                case .unplugged: stateStr = "unplugged"
                default: stateStr = "unknown"
                }
                let thermalStr: String
                switch ProcessInfo.processInfo.thermalState {
                case .nominal: thermalStr = "nominal"
                case .fair: thermalStr = "fair"
                case .serious: thermalStr = "serious"
                case .critical: thermalStr = "critical"
                @unknown default: thermalStr = "unknown"
                }
                let screen = Self.activeScreen()
                let freeDisk = (try? FileManager.default.attributesOfFileSystem(forPath: NSHomeDirectory())[.systemFreeSize] as? NSNumber)?.int64Value ?? -1
                return [
                    "name": dev.name,
                    "model": dev.model,
                    "systemName": dev.systemName,
                    "systemVersion": dev.systemVersion,
                    "batteryLevel": dev.batteryLevel,
                    "batteryState": stateStr,
                    "lowPowerMode": ProcessInfo.processInfo.isLowPowerModeEnabled,
                    "thermalState": thermalStr,
                    "brightness": screen?.brightness ?? -1,
                    "screenWidth": screen?.bounds.width ?? 0,
                    "screenHeight": screen?.bounds.height ?? 0,
                    "uptimeSeconds": ProcessInfo.processInfo.systemUptime,
                    "freeDiskBytes": freeDisk,
                    "keepAliveEnabled": self.keepAliveEnabled
                ] as [String: Any]
            }

        case "brightness":
            return await MainActor.run {
                guard let screen = Self.activeScreen() else {
                    return ["error": "No active screen"]
                }
                if let level = params["level"] as? Double {
                    screen.brightness = CGFloat(max(0.0, min(1.0, level)))
                }
                return ["brightness": Double(screen.brightness)]
            }

        case "haptic":
            let style = (params["style"] as? String ?? "medium").lowercased()
            await MainActor.run {
                switch style {
                case "light":
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                case "heavy":
                    UIImpactFeedbackGenerator(style: .heavy).impactOccurred()
                case "rigid":
                    UIImpactFeedbackGenerator(style: .rigid).impactOccurred()
                case "soft":
                    UIImpactFeedbackGenerator(style: .soft).impactOccurred()
                case "success":
                    UINotificationFeedbackGenerator().notificationOccurred(.success)
                case "warning":
                    UINotificationFeedbackGenerator().notificationOccurred(.warning)
                case "error":
                    UINotificationFeedbackGenerator().notificationOccurred(.error)
                case "selection":
                    UISelectionFeedbackGenerator().selectionChanged()
                default:
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                }
            }
            return ["ok": true, "style": style]

        case "clipboard_get":
            return await MainActor.run {
                return [
                    "text": UIPasteboard.general.string ?? "",
                    "hasStrings": UIPasteboard.general.hasStrings,
                    "hasURLs": UIPasteboard.general.hasURLs
                ]
            }

        case "clipboard_set":
            guard let text = params["text"] as? String else {
                throw BridgeError.invalidParams("Missing text")
            }
            await MainActor.run {
                UIPasteboard.general.string = text
            }
            return ["ok": true, "length": text.count]

        case "notify":
            let title = params["title"] as? String ?? "OmniBridge"
            let body = params["body"] as? String ?? ""
            let delay = max(0.5, params["delay_seconds"] as? Double ?? 1.0)
            let center = UNUserNotificationCenter.current()
            let granted = try await center.requestAuthorization(options: [.alert, .sound, .badge])
            guard granted else {
                throw BridgeError.permissionDenied("Notification permission denied")
            }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            content.sound = .default
            let trigger = UNTimeIntervalNotificationTrigger(timeInterval: delay, repeats: false)
            let reqId = UUID().uuidString
            let req = UNNotificationRequest(identifier: reqId, content: content, trigger: trigger)
            try await center.add(req)
            return ["scheduled": true, "id": reqId, "delaySeconds": delay]

        case "open_url":
            guard let urlStr = params["url"] as? String,
                  let url = URL(string: urlStr) else {
                throw BridgeError.invalidParams("Invalid url")
            }
            let opened = await MainActor.run { () -> Bool in
                if UIApplication.shared.canOpenURL(url) {
                    UIApplication.shared.open(url, options: [:], completionHandler: nil)
                    return true
                }
                UIApplication.shared.open(url, options: [:], completionHandler: nil)
                return true
            }
            return ["opened": opened, "url": urlStr]

        case "run_shortcut":
            guard let name = params["name"] as? String, !name.isEmpty else {
                throw BridgeError.invalidParams("Missing shortcut name")
            }
            let input = params["input"] as? String ?? ""
            let waitCallback = params["wait_callback"] as? Bool ?? false
            let callbackId = UUID().uuidString

            var comps = URLComponents(string: "shortcuts://run-shortcut")!
            var items = [URLQueryItem(name: "name", value: name)]
            if !input.isEmpty {
                items.append(URLQueryItem(name: "input", value: "text"))
                items.append(URLQueryItem(name: "text", value: input))
            }
            comps.queryItems = items
            guard let shortcutURL = comps.url else {
                throw BridgeError.invalidParams("Could not encode shortcut URL")
            }

            await MainActor.run {
                UIApplication.shared.open(shortcutURL, options: [:], completionHandler: nil)
            }

            if waitCallback, let bridge = bridge {
                let cb = try await bridge.registerShortcutWait(id: callbackId)
                return ["triggered": name, "callbackId": callbackId, "callback": cb]
            }
            return [
                "triggered": name,
                "callbackId": callbackId,
                "hint": "Have your Shortcut open omnibridge://callback?id=\(callbackId)&result=... to return data automatically."
            ]

        case "keep_alive":
            let enable = params["enabled"] as? Bool ?? !keepAliveEnabled
            let preventSleep = params["prevent_screen_sleep"] as? Bool ?? false
            try await setKeepAlive(enabled: enable, preventSleep: preventSleep)
            return ["keepAliveEnabled": keepAliveEnabled, "preventScreenSleep": preventSleep]

        default:
            throw BridgeError.unknownMethod("device.\(method)")
        }
    }

    func setKeepAlive(enabled: Bool, preventSleep: Bool) async throws {
        await MainActor.run {
            UIApplication.shared.isIdleTimerDisabled = enabled && preventSleep
        }
        if enabled {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
            let wavData = Self.makeSilentWAV(durationSeconds: 1.0, sampleRate: 8000)
            let player = try AVAudioPlayer(data: wavData)
            player.numberOfLoops = -1
            player.volume = 0.0
            player.prepareToPlay()
            player.play()
            keepAlivePlayer = player
            keepAliveEnabled = true
        } else {
            keepAlivePlayer?.stop()
            keepAlivePlayer = nil
            keepAliveEnabled = false
        }
    }

    @MainActor
    private static func activeScreen() -> UIScreen? {
        if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first {
            return scene.screen
        }
        return nil
    }

    private static func makeSilentWAV(durationSeconds: Double, sampleRate: UInt32) -> Data {
        let numSamples = UInt32(durationSeconds * Double(sampleRate))
        let dataSize = numSamples * 2
        var data = Data()
        func appendLE<T: FixedWidthInteger>(_ value: T) {
            var v = value.littleEndian
            withUnsafeBytes(of: &v) { data.append(contentsOf: $0) }
        }
        data.append("RIFF".data(using: .ascii)!)
        appendLE(UInt32(36 + dataSize))
        data.append("WAVE".data(using: .ascii)!)
        data.append("fmt ".data(using: .ascii)!)
        appendLE(UInt32(16))
        appendLE(UInt16(1)) // PCM
        appendLE(UInt16(1)) // Mono
        appendLE(sampleRate)
        appendLE(sampleRate * 2)
        appendLE(UInt16(2))
        appendLE(UInt16(16))
        data.append("data".data(using: .ascii)!)
        appendLE(dataSize)
        data.append(Data(count: Int(dataSize)))
        return data
    }
}
