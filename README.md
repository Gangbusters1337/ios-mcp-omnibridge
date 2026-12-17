# OmniBridge iOS MCP

Build, sideload, and dynamically control an iOS app from **Windows for \$0 (no Mac, no paid Apple Developer account)** — wired straight into **Antigravity** (or any MCP-compatible AI) so the AI can control your iPhone's hardware, push live UI updates/mini-apps with zero rebuilds, and register custom on-device MCP endpoints on the fly.

---

## Architecture

```text
[Antigravity / Any AI] <--(stdio or HTTP /mcp)--> [server/omnibridge_mcp.py on Windows]
                                                              ^
                                                              | Outbound WebSocket (LAN Bonjour or Tailscale)
                                                              v
                                                [OmniBridge iOS App (Swift)]
                                                 ├── Dynamic Runtime (WKWebView + JavaScriptCore)
                                                 └── Hardware Bus (Camera/OCR/Torch, GPS, Motion,
                                                     BLE, Audio, Contacts, Calendar, SQLite,
                                                     LAN Net, Apple Shortcuts Bridge)
```

---

## Step 1 — Compile the Unsigned `.ipa` in GitHub Actions (\$0, No Mac)

1. Push this repo to GitHub (a **public** repo gets unlimited free `macos-26` minutes; a private repo uses GitHub's free monthly minutes):
   ```powershell
   git init
   git add .
   git commit -m "Initial OmniBridge iOS MCP scaffold"
   gh repo create ios-mcp-omnibridge --public --source=. --push
   ```
2. Open the **Actions** tab on GitHub → **Build Unsigned iOS IPA** → **Run workflow** (or it runs automatically on pushes touching `ios/`).
3. Download the **`OmniBridge-unsigned-ipa`** artifact and unzip **`OmniBridge-unsigned.ipa`**.

---

## Step 2 — Sideload onto iOS 27 for Free

1. On your iPhone, enable **Settings → Privacy & Security → Developer Mode**.
2. Use a **free burner Apple ID** with either:
   * **SideStore** (recommended — refreshes every 7 days directly on your iPhone over Wi-Fi via LocalDevVPN/StosVPN, no PC cable needed after initial setup), or
   * **Sideloadly** on Windows (drag & drop `OmniBridge-unsigned.ipa`, enter your free Apple ID).
3. Trust your Apple ID profile in **Settings → General → VPN & Device Management**.

---

## Step 3 — Connect to Antigravity / Any AI via MCP

Add this server to your MCP client config (e.g., Antigravity MCP config):

```json
{
  "mcpServers": {
    "omnibridge-ios": {
      "command": "python",
      "args": [
        "C:/Users/willm/.gemini/antigravity/scratch/ios-mcp-omnibridge/server/omnibridge_mcp.py",
        "--port",
        "8765"
      ]
    }
  }
}
```

> **Windows Firewall Note:** The first time the server starts, allow Python on your Private Wi-Fi network (or open TCP port `8765`), or use **Tailscale** so the iPhone can connect from anywhere over 5G.

### Connect from your iPhone
1. Open **OmniBridge** on your iPhone and tap the **Sliders icon** (top-right).
2. Under **Discovered Local PC Relays (Bonjour)**, tap your PC — or type `ws://<YOUR-PC-IP-OR-TAILSCALE-IP>:8765/ws` manually.
3. Optional: flip on **Pocket Keep-Alive (Silent Audio)** to keep the WebSocket alive even when the screen locks.

---

## What Your AI Can Do Immediately (Zero Rebuilds)

| MCP Tool | What It Does |
| :--- | :--- |
| `ios_list_devices` | Lists connected iPhones, iOS versions, hardware capabilities, and dynamic tools |
| `ios_call` | Calls any native hardware module (`camera.capture` returns an MCP image block the AI can see!, `camera.ocr`, `camera.torch`, `sensors.location`, `sensors.motion_snapshot`, `ble.scan`/`connect`/`read`/`write`, `data.sql_exec`, `device.run_shortcut`, `net.http_request`, etc.) |
| `ios_push_ui` | Pushes live HTML/CSS/JS apps directly into the iPhone screen with full `window.OmniBridge.call(...)` hardware access |
| `ios_manage_apps` | Installs, switches, lists, and deletes persistent multi-file mini-apps on the phone |
| `ios_register_endpoint` | Dynamically creates a new custom MCP tool on the phone (`device_<name>`) and notifies the AI immediately |
| `ios_eval_js` | Runs live JS inside the phone's `WKWebView` or headless `JavaScriptCore` |
| `ios_get_events` | Reads UI events and **Apple Shortcuts** callbacks (`omnibridge://callback?id=...&result=...`) |
| `ios_queue_command` | Queues commands/UI pushes for automatic execution the next time the phone connects |
