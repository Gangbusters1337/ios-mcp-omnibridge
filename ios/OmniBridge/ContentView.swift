import SwiftUI
import WebKit

struct DynamicWebView: UIViewRepresentable {
    let runtime: DynamicRuntime

    func makeUIView(context: Context) -> WKWebView {
        let config = runtime.makeWebViewConfiguration()
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.isOpaque = false
        webView.backgroundColor = UIColor(red: 0.043, green: 0.059, blue: 0.090, alpha: 1.0)
        webView.scrollView.contentInsetAdjustmentBehavior = .automatic
        runtime.webView = webView
        runtime.loadDefaultOrLastApp()
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

struct ContentView: View {
    @ObservedObject var bridge: BridgeClient
    @ObservedObject var runtime: DynamicRuntime
    @State private var showSettings = false
    @State private var keepAliveOn = false

    var body: some View {
        VStack(spacing: 0) {
            // Compact control bar
            HStack(spacing: 10) {
                Circle()
                    .fill(bridge.isConnected ? Color.green : Color.orange)
                    .frame(width: 10, height: 10)

                VStack(alignment: .leading, spacing: 1) {
                    Text(runtime.activeAppId == "_home" ? "OmniBridge" : runtime.activeAppId)
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(.white)
                    Text(bridge.connectionState)
                        .font(.caption2)
                        .foregroundColor(.gray)
                }

                Spacer()

                if runtime.activeAppId != "_home" {
                    Button {
                        runtime.loadBuiltInHome()
                    } label: {
                        Image(systemName: "house.fill")
                            .foregroundColor(.white.opacity(0.85))
                    }
                }

                Button {
                    if bridge.isConnected {
                        bridge.disconnect()
                    } else {
                        bridge.connect()
                    }
                } label: {
                    Image(systemName: bridge.isConnected ? "bolt.horizontal.fill" : "bolt.horizontal")
                        .foregroundColor(bridge.isConnected ? .green : .orange)
                }

                Button {
                    showSettings = true
                } label: {
                    Image(systemName: "slider.horizontal.3")
                        .foregroundColor(.white)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(Color(red: 0.07, green: 0.10, blue: 0.16))

            DynamicWebView(runtime: runtime)
                .ignoresSafeArea(edges: .bottom)
        }
        .background(Color(red: 0.043, green: 0.059, blue: 0.090))
        .preferredColorScheme(.dark)
        .sheet(isPresented: $showSettings) {
            SettingsSheet(bridge: bridge, runtime: runtime, keepAliveOn: $keepAliveOn)
        }
    }
}

struct SettingsSheet: View {
    @ObservedObject var bridge: BridgeClient
    @ObservedObject var runtime: DynamicRuntime
    @Binding var keepAliveOn: Bool
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationView {
            Form {
                Section("Discovered Local PC Relays (Bonjour)") {
                    if bridge.discoveredRelays.isEmpty {
                        Text("Scanning LAN for _omnibridge._tcp...")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    } else {
                        ForEach(bridge.discoveredRelays) { relay in
                            Button {
                                bridge.serverURL = relay.wsURL
                                bridge.connect()
                            } label: {
                                VStack(alignment: .leading) {
                                    Text(relay.name).font(.body.weight(.medium))
                                    Text(relay.wsURL).font(.caption).foregroundColor(.secondary)
                                }
                            }
                        }
                    }
                }

                Section("MCP Relay Connection") {
                    TextField("ws://192.168.1.100:8765/ws", text: $bridge.serverURL)
                        .autocapitalization(.none)
                        .disableAutocorrection(true)
                        .keyboardType(.URL)
                    SecureField("Auth Token (optional)", text: $bridge.authToken)
                        .autocapitalization(.none)
                        .disableAutocorrection(true)

                    HStack {
                        Button(bridge.isConnected ? "Reconnect" : "Connect") {
                            bridge.connect()
                        }
                        Spacer()
                        if bridge.isConnected {
                            Button("Disconnect", role: .destructive) {
                                bridge.disconnect()
                            }
                        }
                    }
                    if let err = bridge.lastError {
                        Text(err).font(.caption).foregroundColor(.red)
                    }
                }

                Section("Background & Power") {
                    Toggle("Pocket Keep-Alive (Silent Audio)", isOn: $keepAliveOn)
                        .onChange(of: keepAliveOn) { newVal in
                            Task {
                                try? await bridge.deviceModule.setKeepAlive(enabled: newVal, preventSleep: false)
                            }
                        }
                    Text("Keeps the outbound WebSocket reachable by your PC MCP server even when the screen locks.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }

                Section("Bridge Logs") {
                    if runtime.logs.isEmpty {
                        Text("No logs yet").foregroundColor(.secondary)
                    } else {
                        ForEach(Array(runtime.logs.suffix(25).reversed().enumerated()), id: \.offset) { _, line in
                            Text(line).font(.system(size: 11, design: .monospaced))
                        }
                    }
                }
            }
            .navigationTitle("OmniBridge Relay")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}
