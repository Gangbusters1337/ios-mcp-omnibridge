"""End-to-end test for OmniBridge MCP Relay Server (simulates an iPhone + MCP AI client)."""

from __future__ import annotations

import asyncio
import json
import tempfile
from pathlib import Path

import aiohttp
from aiohttp import web

from omnibridge_mcp import OmniBridgeRelay, build_web_app
from state_store import RelayStateStore


async def run_tests() -> None:
    with tempfile.TemporaryDirectory() as tmpdir:
        store = RelayStateStore(Path(tmpdir))
        tools_changed_events = 0

        def on_changed() -> None:
            nonlocal tools_changed_events
            tools_changed_events += 1

        relay = OmniBridgeRelay(store=store, auth_token="secret123", on_tools_changed=on_changed)
        app = await build_web_app(relay)
        runner = web.AppRunner(app)
        await runner.setup()
        site = web.TCPSite(runner, "127.0.0.1", 0)
        await site.start()
        port = site._server.sockets[0].getsockname()[1]

        async with aiohttp.ClientSession() as client:
            # 1. Verify auth rejection without token
            async with client.get(f"http://127.0.0.1:{port}/ws") as resp:
                assert resp.status == 401, f"Expected 401, got {resp.status}"

            # 2. Simulate iPhone connecting over WebSocket
            ws = await client.ws_connect(f"http://127.0.0.1:{port}/ws?token=secret123")
            await ws.send_json(
                {
                    "type": "hello",
                    "deviceId": "iphone-sim-01",
                    "deviceName": "Test iPhone 27",
                    "model": "iPhone",
                    "systemVersion": "27.0",
                    "activeApp": "_home",
                    "capabilities": ["device.info", "camera.torch", "runtime.push_html"],
                    "dynamicTools": [],
                }
            )
            welcome = await ws.receive_json()
            assert welcome["type"] == "welcome"

            # Background mock iOS RPC responder
            dynamic_tools: dict[str, str] = {}

            async def mock_iphone_loop() -> None:
                async for msg in ws:
                    if msg.type != aiohttp.WSMsgType.TEXT:
                        continue
                    data = json.loads(msg.data)
                    if data.get("type") != "rpc_request":
                        continue
                    rid = data["id"]
                    method = data["method"]
                    params = data.get("params", {})
                    if method == "device.info":
                        await ws.send_json({"type": "rpc_response", "id": rid, "ok": True, "result": {"batteryLevel": 0.92, "systemVersion": "27.0"}})
                    elif method == "runtime.register_tool":
                        dynamic_tools[params["name"]] = params["script"]
                        await ws.send_json({"type": "rpc_response", "id": rid, "ok": True, "result": {"registered": params["name"]}})
                    elif method == "tool.flash_morse":
                        await ws.send_json({"type": "rpc_response", "id": rid, "ok": True, "result": {"flashed": params.get("text", "")}})
                    elif method == "camera.capture":
                        await ws.send_json({"type": "rpc_response", "id": rid, "ok": True, "result": {"mimeType": "image/jpeg", "bytes": 4, "base64": "AQIDBA=="}})
                    else:
                        await ws.send_json({"type": "rpc_response", "id": rid, "ok": True, "result": {"echo_method": method, "params": params}})

            iphone_task = asyncio.create_task(mock_iphone_loop())

            async def mcp_call(payload: dict) -> dict:
                async with client.post(f"http://127.0.0.1:{port}/mcp", json=payload) as r:
                    assert r.status == 200
                    return await r.json()

            # 3. MCP initialize + tools/list
            init_resp = await mcp_call({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {}})
            assert init_resp["result"]["capabilities"]["tools"]["listChanged"] is True

            # 4. Call ios_list_devices
            devs = await mcp_call({"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": "ios_list_devices", "arguments": {}}})
            dev_data = json.loads(devs["result"]["content"][0]["text"])
            assert dev_data["connected_count"] == 1
            assert dev_data["devices"][0]["device_id"] == "iphone-sim-01"

            # 5. Call hardware method via ios_call
            info = await mcp_call({"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "ios_call", "arguments": {"method": "device.info"}}})
            info_data = json.loads(info["result"]["content"][0]["text"])
            assert info_data["batteryLevel"] == 0.92

            # 6. Verify multimodal image return on camera.capture
            cam = await mcp_call({"jsonrpc": "2.0", "id": 4, "method": "tools/call", "params": {"name": "ios_call", "arguments": {"method": "camera.capture"}}})
            assert cam["result"]["content"][0]["type"] == "image"
            assert cam["result"]["content"][0]["data"] == "AQIDBA=="

            # 7. Register a dynamic custom MCP endpoint on the iPhone and invoke it!
            reg = await mcp_call(
                {
                    "jsonrpc": "2.0",
                    "id": 5,
                    "method": "tools/call",
                    "params": {
                        "name": "ios_register_endpoint",
                        "arguments": {
                            "name": "flash_morse",
                            "description": "Blink torch in Morse code",
                            "script": "return { flashed: args.text };",
                            "input_schema": {"type": "object", "properties": {"text": {"type": "string"}}},
                        },
                    },
                }
            )
            assert reg["result"]["isError"] is False

            # Check that tools/list now dynamically exposes device_flash_morse
            tlist = await mcp_call({"jsonrpc": "2.0", "id": 6, "method": "tools/list"})
            names = [t["name"] for t in tlist["result"]["tools"]]
            assert "device_flash_morse" in names, f"Dynamic tool missing from {names}"

            # Call the newly registered custom MCP endpoint directly!
            dyn_res = await mcp_call(
                {
                    "jsonrpc": "2.0",
                    "id": 7,
                    "method": "tools/call",
                    "params": {"name": "device_flash_morse", "arguments": {"text": "SOS"}},
                }
            )
            dyn_data = json.loads(dyn_res["result"]["content"][0]["text"])
            assert dyn_data["flashed"] == "SOS"
            assert tools_changed_events >= 2

            await ws.close()
            iphone_task.cancel()

        await runner.cleanup()
        print("ALL OMNIBRIDGE MCP RELAY TESTS PASSED!")


if __name__ == "__main__":
    asyncio.run(run_tests())
