#!/usr/bin/env python3
"""
OmniBridge MCP Relay Server
---------------------------
Runs a local MCP server (stdio + Streamable HTTP /mcp) on Windows while accepting
outbound WebSocket connections from the sideloaded iOS OmniBridge app (over LAN or Tailscale).
Advertises itself via Bonjour/mDNS (_omnibridge._tcp.local.) for one-tap discovery on iOS.
"""

from __future__ import annotations

import argparse
import asyncio
import json
import os
import socket
import sys
import time
import uuid
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Callable, Dict, List, Optional

from aiohttp import WSMsgType, web

from state_store import RelayStateStore

PROTOCOL_VERSION = "2024-11-05"
SERVER_INFO = {"name": "omnibridge-ios-mcp", "version": "1.0.0"}


def log_err(msg: str) -> None:
    sys.stderr.write(f"[omnibridge-mcp] {msg}\n")
    sys.stderr.flush()


def detect_lan_ip() -> str:
    try:
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
            s.connect(("8.8.8.8", 80))
            return s.getsockname()[0]
    except Exception:
        return "127.0.0.1"


@dataclass
class ConnectedDevice:
    device_id: str
    ws: web.WebSocketResponse
    name: str = "iPhone"
    model: str = "iPhone"
    system_version: str = ""
    active_app: str = "_home"
    capabilities: List[str] = field(default_factory=list)
    dynamic_tools: List[Dict[str, Any]] = field(default_factory=list)
    connected_at: float = field(default_factory=time.time)
    last_seen: float = field(default_factory=time.time)


class OmniBridgeRelay:
    def __init__(
        self,
        store: RelayStateStore,
        auth_token: str = "",
        on_tools_changed: Optional[Callable[[], None]] = None,
    ) -> None:
        self.store = store
        self.auth_token = auth_token
        self.on_tools_changed = on_tools_changed
        self.devices: Dict[str, ConnectedDevice] = {}
        self.pending_rpc: Dict[str, asyncio.Future[Any]] = {}

    def _pick_device(self, device_id: Optional[str] = None) -> ConnectedDevice:
        if not self.devices:
            raise RuntimeError(
                "No iOS device is currently connected. Open OmniBridge on your iPhone and tap Connect "
                "(or use ios_queue_command to queue an action for when it reconnects)."
            )
        if device_id:
            if device_id not in self.devices:
                raise RuntimeError(f"Device '{device_id}' is not connected. Connected: {list(self.devices.keys())}")
            return self.devices[device_id]
        # Default to most recently seen device
        return sorted(self.devices.values(), key=lambda d: d.last_seen, reverse=True)[0]

    async def rpc(
        self,
        method: str,
        params: Optional[Dict[str, Any]] = None,
        device_id: Optional[str] = None,
        timeout: float = 45.0,
    ) -> Any:
        dev = self._pick_device(device_id)
        req_id = f"rpc_{uuid.uuid4().hex[:12]}"
        loop = asyncio.get_running_loop()
        fut: asyncio.Future[Any] = loop.create_future()
        self.pending_rpc[req_id] = fut

        payload = {
            "type": "rpc_request",
            "id": req_id,
            "method": method,
            "params": params or {},
        }
        try:
            await dev.ws.send_str(json.dumps(payload))
            return await asyncio.wait_for(fut, timeout=timeout)
        finally:
            self.pending_rpc.pop(req_id, None)

    async def handle_ws(self, request: web.Request) -> web.WebSocketResponse:
        if self.auth_token:
            token = request.query.get("token") or request.headers.get("X-OmniBridge-Token", "")
            if token != self.auth_token:
                raise web.HTTPUnauthorized(text="Invalid OmniBridge token")

        ws = web.WebSocketResponse(heartbeat=25.0, max_msg_size=25 * 1024 * 1024)
        await ws.prepare(request)

        device_id: Optional[str] = None
        log_err(f"WebSocket connected from {request.remote}")
        try:
            async for msg in ws:
                if msg.type == WSMsgType.TEXT:
                    try:
                        data = json.loads(msg.data)
                    except json.JSONDecodeError:
                        continue
                    mtype = data.get("type")
                    if mtype == "hello":
                        device_id = str(data.get("deviceId") or f"ios_{uuid.uuid4().hex[:6]}")
                        dev = ConnectedDevice(
                            device_id=device_id,
                            ws=ws,
                            name=str(data.get("deviceName", "iPhone")),
                            model=str(data.get("model", "iPhone")),
                            system_version=str(data.get("systemVersion", "")),
                            active_app=str(data.get("activeApp", "_home")),
                            capabilities=list(data.get("capabilities", [])),
                            dynamic_tools=list(data.get("dynamicTools", [])),
                        )
                        self.devices[device_id] = dev
                        self.store.sync_device_tools(dev.dynamic_tools)
                        await ws.send_str(json.dumps({"type": "welcome", "server": SERVER_INFO}))
                        log_err(f"Device registered: {dev.name} ({device_id}, iOS {dev.system_version})")
                        if self.on_tools_changed:
                            self.on_tools_changed()
                        asyncio.create_task(self._flush_queued(device_id))

                    elif mtype == "rpc_response":
                        req_id = str(data.get("id", ""))
                        fut = self.pending_rpc.get(req_id)
                        if device_id and device_id in self.devices:
                            self.devices[device_id].last_seen = time.time()
                        if fut and not fut.done():
                            if data.get("ok"):
                                fut.set_result(data.get("result"))
                            else:
                                fut.set_exception(RuntimeError(str(data.get("error", "Unknown iOS RPC error"))))

                    elif mtype == "event":
                        ev_name = str(data.get("event", "unknown"))
                        ev_dev = str(data.get("deviceId") or device_id or "unknown")
                        ev_data = data.get("data", {})
                        self.store.record_event(ev_name, ev_dev, ev_data)
                        if ev_name == "tools_changed" and isinstance(ev_data, dict):
                            tools_list = ev_data.get("tools", [])
                            if device_id and device_id in self.devices:
                                self.devices[device_id].dynamic_tools = tools_list
                            self.store.sync_device_tools(tools_list)
                            if self.on_tools_changed:
                                self.on_tools_changed()

                    elif mtype == "pong":
                        if device_id and device_id in self.devices:
                            self.devices[device_id].last_seen = time.time()

                elif msg.type == WSMsgType.ERROR:
                    log_err(f"WebSocket error: {ws.exception()}")
        finally:
            if device_id and self.devices.get(device_id) and self.devices[device_id].ws is ws:
                del self.devices[device_id]
                log_err(f"Device disconnected: {device_id}")
        return ws

    async def _flush_queued(self, device_id: str) -> None:
        queued = self.store.pop_queued_for(device_id)
        for item in queued:
            try:
                res = await self.rpc(item["method"], item.get("params", {}), device_id=device_id, timeout=30.0)
                self.store.record_event(
                    "queued_command_completed",
                    device_id,
                    {"id": item["id"], "method": item["method"], "result": res},
                )
            except Exception as exc:
                self.store.record_event(
                    "queued_command_failed",
                    device_id,
                    {"id": item["id"], "method": item["method"], "error": str(exc)},
                )

    # ------------------------------------------------------------------
    # MCP Tool Definitions & Execution
    # ------------------------------------------------------------------
    def list_mcp_tools(self) -> List[Dict[str, Any]]:
        tools: List[Dict[str, Any]] = [
            {
                "name": "ios_list_devices",
                "description": (
                    "List connected iOS OmniBridge devices, their hardware capabilities, active mini-app, "
                    "and registered dynamic endpoints."
                ),
                "inputSchema": {"type": "object", "properties": {}},
            },
            {
                "name": "ios_call",
                "description": (
                    "Invoke any native iOS hardware, sensor, data, network, or Shortcuts method on the connected iPhone. "
                    "Examples: device.info, device.haptic, device.brightness, device.notify, device.clipboard_get, "
                    "device.clipboard_set, device.run_shortcut, device.keep_alive, sensors.location, sensors.heading, "
                    "sensors.motion_snapshot, sensors.barometer, sensors.pedometer, camera.torch, camera.capture, "
                    "camera.ocr, camera.scan_barcodes, camera.speak, camera.record_audio, ble.scan, ble.connect, "
                    "ble.read, ble.write, data.contacts_search, data.calendar_events, data.calendar_create, "
                    "data.reminders_list, data.reminders_create, data.file_list, data.file_read, data.file_write, "
                    "data.sql_exec, net.http_request, net.tcp_probe, system.capabilities."
                ),
                "inputSchema": {
                    "type": "object",
                    "properties": {
                        "method": {"type": "string", "description": "Namespaced method, e.g. 'device.info' or 'camera.capture'"},
                        "params": {"type": "object", "description": "JSON parameter object for the method"},
                        "device_id": {"type": "string", "description": "Optional target device ID (defaults to active device)"},
                        "timeout": {"type": "number", "description": "Optional timeout in seconds (default 45)"},
                    },
                    "required": ["method"],
                },
            },
            {
                "name": "ios_push_ui",
                "description": (
                    "Dynamically push live HTML/CSS/JavaScript UI straight into the iPhone app's WKWebView "
                    "without rebuilding or re-sideloading the IPA. The page can call `await window.OmniBridge.call(method, params)` "
                    "to control all native iOS hardware and `window.OmniBridge.emit(event, data)` to send events back."
                ),
                "inputSchema": {
                    "type": "object",
                    "properties": {
                        "html": {"type": "string", "description": "Full HTML document to render on the iPhone"},
                        "app_id": {"type": "string", "description": "Persistent mini-app slot name (default 'live')"},
                        "device_id": {"type": "string"},
                    },
                    "required": ["html"],
                },
            },
            {
                "name": "ios_manage_apps",
                "description": "List, install multi-file mini-apps, open/switch, or delete persisted mini-apps on the iPhone.",
                "inputSchema": {
                    "type": "object",
                    "properties": {
                        "action": {"type": "string", "enum": ["list", "install", "open", "delete"]},
                        "app_id": {"type": "string"},
                        "html": {"type": "string", "description": "index.html content (for install)"},
                        "files": {
                            "type": "object",
                            "additionalProperties": {"type": "string"},
                            "description": "Map of relative file paths to UTF-8 contents (for install)",
                        },
                        "open": {"type": "boolean", "description": "Open immediately after install (default true)"},
                        "device_id": {"type": "string"},
                    },
                    "required": ["action"],
                },
            },
            {
                "name": "ios_register_endpoint",
                "description": (
                    "Create or update a custom dynamic MCP tool/endpoint that runs directly on the iPhone! "
                    "Once registered, it appears as `device_<name>` in MCP tools/list. "
                    "The JS script receives `(args, OmniBridge)` — in webview mode use `await OmniBridge.call(method, params)`; "
                    "in headless `jsc` mode use `OmniBridge.callSync(method, params)`."
                ),
                "inputSchema": {
                    "type": "object",
                    "properties": {
                        "name": {"type": "string", "description": "Tool name (alphanumeric/underscore), exposed as device_<name>"},
                        "description": {"type": "string", "description": "What this custom iOS endpoint does"},
                        "script": {"type": "string", "description": "JavaScript function body returning JSON-serializable output"},
                        "input_schema": {"type": "object", "description": "JSON Schema for tool arguments"},
                        "mode": {"type": "string", "enum": ["auto", "webview", "jsc"], "description": "Execution runtime (default 'auto')"},
                        "device_id": {"type": "string"},
                    },
                    "required": ["name", "script"],
                },
            },
            {
                "name": "ios_unregister_endpoint",
                "description": "Remove a previously registered dynamic custom MCP endpoint from the iPhone.",
                "inputSchema": {
                    "type": "object",
                    "properties": {
                        "name": {"type": "string"},
                        "device_id": {"type": "string"},
                    },
                    "required": ["name"],
                },
            },
            {
                "name": "ios_eval_js",
                "description": "Evaluate JavaScript directly on the iPhone (inside the live WKWebView or headless JavaScriptCore).",
                "inputSchema": {
                    "type": "object",
                    "properties": {
                        "script": {"type": "string", "description": "JavaScript body (can use await OmniBridge.call in webview mode)"},
                        "mode": {"type": "string", "enum": ["webview", "jsc"], "description": "Default 'webview'"},
                        "args": {"type": "object"},
                        "device_id": {"type": "string"},
                    },
                    "required": ["script"],
                },
            },
            {
                "name": "ios_get_events",
                "description": "Read recent asynchronous events pushed from the iPhone (UI button events, Apple Shortcuts callbacks, queued results).",
                "inputSchema": {
                    "type": "object",
                    "properties": {
                        "limit": {"type": "integer", "description": "Max events to return (default 30)"},
                        "event": {"type": "string", "description": "Optional event type filter (e.g. 'shortcut_callback')"},
                    },
                },
            },
            {
                "name": "ios_queue_command",
                "description": "Queue an RPC command or UI update to execute automatically the next time the iPhone connects.",
                "inputSchema": {
                    "type": "object",
                    "properties": {
                        "method": {"type": "string"},
                        "params": {"type": "object"},
                        "device_id": {"type": "string"},
                    },
                    "required": ["method"],
                },
            },
        ]

        # Mirror all registered dynamic iPhone tools as first-class MCP tools!
        for t in self.store.list_tools():
            t_name = t.get("name")
            if not t_name:
                continue
            tools.append(
                {
                    "name": f"device_{t_name}",
                    "description": f"[Dynamic iOS Endpoint] {t.get('description', t_name)}",
                    "inputSchema": t.get("inputSchema", {"type": "object", "properties": {}}),
                }
            )
        return tools

    async def execute_mcp_tool(self, name: str, arguments: Dict[str, Any]) -> Dict[str, Any]:
        args = arguments or {}
        try:
            if name == "ios_list_devices":
                devices_out = [
                    {
                        "device_id": d.device_id,
                        "name": d.name,
                        "model": d.model,
                        "system_version": d.system_version,
                        "active_app": d.active_app,
                        "connected_seconds": round(time.time() - d.connected_at, 1),
                        "capabilities_count": len(d.capabilities),
                        "capabilities": d.capabilities,
                        "dynamic_tools": d.dynamic_tools,
                    }
                    for d in self.devices.values()
                ]
                return self._text_result(
                    {
                        "connected_count": len(devices_out),
                        "devices": devices_out,
                        "persisted_dynamic_tools": self.store.list_tools(),
                        "queued_commands_count": len(self.store.state["queued_commands"]),
                    }
                )

            if name == "ios_call":
                method = args.get("method")
                if not method:
                    raise ValueError("Missing required parameter 'method'")
                res = await self.rpc(
                    method,
                    args.get("params") or {},
                    device_id=args.get("device_id"),
                    timeout=float(args.get("timeout", 45.0)),
                )
                # Return multimodal MCP image block automatically for camera captures
                if isinstance(res, dict) and res.get("mimeType") == "image/jpeg" and res.get("base64"):
                    b64 = res["base64"]
                    meta = {k: v for k, v in res.items() if k != "base64"}
                    return {
                        "content": [
                            {"type": "image", "data": b64, "mimeType": "image/jpeg"},
                            {"type": "text", "text": json.dumps(meta, indent=2)},
                        ],
                        "isError": False,
                    }
                return self._text_result(res)

            if name == "ios_push_ui":
                res = await self.rpc(
                    "runtime.push_html",
                    {"html": args["html"], "app_id": args.get("app_id", "live")},
                    device_id=args.get("device_id"),
                )
                return self._text_result(res)

            if name == "ios_manage_apps":
                action = args["action"]
                method_map = {
                    "list": "runtime.list_apps",
                    "install": "runtime.install_app",
                    "open": "runtime.open_app",
                    "delete": "runtime.delete_app",
                }
                if action not in method_map:
                    raise ValueError(f"Unsupported action: {action}")
                params = {k: v for k, v in args.items() if k not in ("action", "device_id")}
                res = await self.rpc(method_map[action], params, device_id=args.get("device_id"))
                return self._text_result(res)

            if name == "ios_register_endpoint":
                t_name = str(args["name"]).strip()
                t_desc = str(args.get("description") or f"Dynamic iOS endpoint {t_name}")
                t_schema = args.get("input_schema") or {"type": "object", "properties": {}}
                t_mode = str(args.get("mode") or "auto")
                res = await self.rpc(
                    "runtime.register_tool",
                    {
                        "name": t_name,
                        "description": t_desc,
                        "script": args["script"],
                        "input_schema": t_schema,
                        "mode": t_mode,
                    },
                    device_id=args.get("device_id"),
                )
                self.store.upsert_tool(
                    {
                        "name": t_name,
                        "description": t_desc,
                        "inputSchema": t_schema,
                        "mode": t_mode,
                    }
                )
                if self.on_tools_changed:
                    self.on_tools_changed()
                return self._text_result({"mcp_tool_name": f"device_{t_name}", "device_result": res})

            if name == "ios_unregister_endpoint":
                t_name = str(args["name"]).strip()
                self.store.remove_tool(t_name)
                dev_res = None
                if self.devices:
                    dev_res = await self.rpc("runtime.unregister_tool", {"name": t_name}, device_id=args.get("device_id"))
                if self.on_tools_changed:
                    self.on_tools_changed()
                return self._text_result({"removed": t_name, "device_result": dev_res})

            if name == "ios_eval_js":
                res = await self.rpc(
                    "runtime.eval_js",
                    {
                        "script": args["script"],
                        "mode": args.get("mode", "webview"),
                        "args": args.get("args") or {},
                    },
                    device_id=args.get("device_id"),
                )
                return self._text_result(res)

            if name == "ios_get_events":
                events = self.store.recent_events(
                    limit=int(args.get("limit", 30)),
                    event_filter=args.get("event"),
                )
                return self._text_result({"count": len(events), "events": events})

            if name == "ios_queue_command":
                item = self.store.enqueue_command(
                    method=str(args["method"]),
                    params=args.get("params") or {},
                    device_id=args.get("device_id"),
                )
                return self._text_result({"queued": item})

            if name.startswith("device_"):
                tool_name = name[len("device_") :]
                res = await self.rpc(f"tool.{tool_name}", args)
                return self._text_result(res)

            raise ValueError(f"Unknown MCP tool: {name}")
        except Exception as exc:
            return {
                "content": [{"type": "text", "text": f"Error: {exc}"}],
                "isError": True,
            }

    @staticmethod
    def _text_result(obj: Any) -> Dict[str, Any]:
        return {
            "content": [{"type": "text", "text": json.dumps(obj, indent=2, default=str)}],
            "isError": False,
        }

    # ------------------------------------------------------------------
    # JSON-RPC 2.0 MCP Dispatcher
    # ------------------------------------------------------------------
    async def handle_mcp_jsonrpc(self, msg: Dict[str, Any]) -> Optional[Dict[str, Any]]:
        req_id = msg.get("id")
        method = msg.get("method")
        params = msg.get("params") or {}

        # Notifications have no id and expect no reply
        if req_id is None:
            return None

        try:
            if method == "initialize":
                return {
                    "jsonrpc": "2.0",
                    "id": req_id,
                    "result": {
                        "protocolVersion": PROTOCOL_VERSION,
                        "capabilities": {
                            "tools": {"listChanged": True},
                        },
                        "serverInfo": SERVER_INFO,
                    },
                }
            if method == "ping":
                return {"jsonrpc": "2.0", "id": req_id, "result": {}}
            if method == "tools/list":
                return {
                    "jsonrpc": "2.0",
                    "id": req_id,
                    "result": {"tools": self.list_mcp_tools()},
                }
            if method == "tools/call":
                tool_name = params.get("name", "")
                tool_args = params.get("arguments") or {}
                result = await self.execute_mcp_tool(tool_name, tool_args)
                return {"jsonrpc": "2.0", "id": req_id, "result": result}
            if method == "resources/list":
                return {"jsonrpc": "2.0", "id": req_id, "result": {"resources": []}}
            if method == "prompts/list":
                return {"jsonrpc": "2.0", "id": req_id, "result": {"prompts": []}}

            return {
                "jsonrpc": "2.0",
                "id": req_id,
                "error": {"code": -32601, "message": f"Method not found: {method}"},
            }
        except Exception as exc:
            return {
                "jsonrpc": "2.0",
                "id": req_id,
                "error": {"code": -32000, "message": str(exc)},
            }


def start_bonjour(port: int, lan_ip: str) -> Any:
    try:
        from zeroconf import ServiceInfo, Zeroconf

        hostname = socket.gethostname()
        ws_url = f"ws://{lan_ip}:{port}/ws"
        info = ServiceInfo(
            "_omnibridge._tcp.local.",
            f"OmniBridge ({hostname})._omnibridge._tcp.local.",
            addresses=[socket.inet_aton(lan_ip)],
            port=port,
            properties={"ws_url": ws_url, "host": hostname},
        )
        zc = Zeroconf()
        zc.register_service(info)
        log_err(f"Bonjour advertised: _omnibridge._tcp.local. -> {ws_url}")
        return (zc, info)
    except Exception as exc:
        log_err(f"Bonjour disabled ({exc})")
        return None


async def build_web_app(relay: OmniBridgeRelay) -> web.Application:
    app = web.Application()

    async def health(_req: web.Request) -> web.Response:
        return web.json_response(
            {
                "ok": True,
                "server": SERVER_INFO,
                "connected_devices": [
                    {"id": d.device_id, "name": d.name, "ios": d.system_version, "active_app": d.active_app}
                    for d in relay.devices.values()
                ],
                "dynamic_tools": [t["name"] for t in relay.store.list_tools()],
            }
        )

    async def mcp_http(req: web.Request) -> web.Response:
        try:
            payload = await req.json()
        except Exception:
            return web.json_response({"error": "Invalid JSON"}, status=400)
        resp = await relay.handle_mcp_jsonrpc(payload)
        if resp is None:
            return web.Response(status=202)
        return web.json_response(resp)

    app.router.add_get("/health", health)
    app.router.add_get("/ws", relay.handle_ws)
    app.router.add_post("/mcp", mcp_http)
    return app


async def stdio_loop(relay: OmniBridgeRelay, write_lock: asyncio.Lock) -> None:
    loop = asyncio.get_running_loop()

    def read_line() -> bytes:
        return sys.stdin.buffer.readline()

    while True:
        raw = await loop.run_in_executor(None, read_line)
        if not raw:
            break
        line = raw.decode("utf-8", errors="replace").strip()
        if not line:
            continue
        try:
            msg = json.loads(line)
        except json.JSONDecodeError:
            continue
        resp = await relay.handle_mcp_jsonrpc(msg)
        if resp is not None:
            async with write_lock:
                sys.stdout.write(json.dumps(resp) + "\n")
                sys.stdout.flush()


async def main_async(args: argparse.Namespace) -> None:
    data_dir = Path(args.data_dir)
    store = RelayStateStore(data_dir)
    write_lock = asyncio.Lock()

    def notify_tools_changed() -> None:
        if args.http_only:
            return
        note = {"jsonrpc": "2.0", "method": "notifications/tools/list_changed"}

        async def _send() -> None:
            async with write_lock:
                sys.stdout.write(json.dumps(note) + "\n")
                sys.stdout.flush()

        try:
            asyncio.get_running_loop().create_task(_send())
        except RuntimeError:
            pass

    relay = OmniBridgeRelay(
        store=store,
        auth_token=args.token or os.environ.get("OMNIBRIDGE_TOKEN", ""),
        on_tools_changed=notify_tools_changed,
    )

    app = await build_web_app(relay)
    runner = web.AppRunner(app)
    await runner.setup()
    site = web.TCPSite(runner, args.host, args.port)
    await site.start()

    lan_ip = detect_lan_ip()
    log_err(f"WebSocket & HTTP MCP listening on ws://{lan_ip}:{args.port}/ws and http://127.0.0.1:{args.port}/mcp")

    bonjour_handle = None if args.no_bonjour else start_bonjour(args.port, lan_ip)

    try:
        if args.http_only:
            await asyncio.Event().wait()
        else:
            await stdio_loop(relay, write_lock)
    finally:
        if bonjour_handle:
            zc, info = bonjour_handle
            try:
                zc.unregister_service(info)
                zc.close()
            except Exception:
                pass
        await runner.cleanup()


def parse_args() -> argparse.Namespace:
    default_data = str(Path(__file__).resolve().parent / "data")
    p = argparse.ArgumentParser(description="OmniBridge iOS MCP Relay Server")
    p.add_argument("--host", default="0.0.0.0", help="Bind host for iOS WebSocket / HTTP MCP (default 0.0.0.0)")
    p.add_argument("--port", type=int, default=8765, help="Bind port (default 8765)")
    p.add_argument("--token", default="", help="Optional shared auth token for iOS WebSocket")
    p.add_argument("--data-dir", default=default_data, help="Directory for persisted tools/events")
    p.add_argument("--http-only", action="store_true", help="Run only WebSocket + HTTP /mcp without stdio loop")
    p.add_argument("--no-bonjour", action="store_true", help="Disable mDNS/Bonjour LAN advertising")
    return p.parse_args()


if __name__ == "__main__":
    try:
        asyncio.run(main_async(parse_args()))
    except KeyboardInterrupt:
        pass
