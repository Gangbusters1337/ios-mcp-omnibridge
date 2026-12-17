import json
import time
from pathlib import Path
from typing import Any, Dict, List


class RelayStateStore:
    """Persists dynamic tool definitions, queued offline commands, and recent events."""

    def __init__(self, data_dir: Path) -> None:
        self.data_dir = data_dir
        self.data_dir.mkdir(parents=True, exist_ok=True)
        self.state_file = self.data_dir / "relay_state.json"
        self.state: Dict[str, Any] = {
            "dynamic_tools": {},
            "queued_commands": [],
            "events": [],
        }
        self._load()

    def _load(self) -> None:
        if self.state_file.exists():
            try:
                loaded = json.loads(self.state_file.read_text(encoding="utf-8"))
                if isinstance(loaded, dict):
                    self.state["dynamic_tools"] = loaded.get("dynamic_tools", {})
                    self.state["queued_commands"] = loaded.get("queued_commands", [])
                    self.state["events"] = loaded.get("events", [])[-200:]
            except Exception:
                pass

    def _save(self) -> None:
        tmp = self.state_file.with_suffix(".tmp")
        tmp.write_text(json.dumps(self.state, indent=2), encoding="utf-8")
        tmp.replace(self.state_file)

    def upsert_tool(self, tool_def: Dict[str, Any]) -> None:
        name = tool_def["name"]
        self.state["dynamic_tools"][name] = tool_def
        self._save()

    def remove_tool(self, name: str) -> bool:
        existed = name in self.state["dynamic_tools"]
        self.state["dynamic_tools"].pop(name, None)
        if existed:
            self._save()
        return existed

    def sync_device_tools(self, descriptors: List[Dict[str, Any]]) -> None:
        # Merge tool metadata reported by the iOS device
        changed = False
        for desc in descriptors:
            name = desc.get("name")
            if not name:
                continue
            existing = self.state["dynamic_tools"].get(name, {})
            merged = {
                "name": name,
                "description": desc.get("description", existing.get("description", f"Dynamic iOS tool {name}")),
                "inputSchema": desc.get("inputSchema", existing.get("inputSchema", {"type": "object", "properties": {}})),
                "mode": desc.get("mode", existing.get("mode", "auto")),
            }
            if existing != merged:
                self.state["dynamic_tools"][name] = merged
                changed = True
        if changed:
            self._save()

    def list_tools(self) -> List[Dict[str, Any]]:
        return list(self.state["dynamic_tools"].values())

    def enqueue_command(self, method: str, params: Dict[str, Any], device_id: str | None = None) -> Dict[str, Any]:
        item = {
            "id": f"q_{int(time.time() * 1000)}_{len(self.state['queued_commands'])}",
            "method": method,
            "params": params,
            "device_id": device_id,
            "queued_at": time.time(),
        }
        self.state["queued_commands"].append(item)
        self._save()
        return item

    def pop_queued_for(self, device_id: str) -> List[Dict[str, Any]]:
        matched: List[Dict[str, Any]] = []
        remaining: List[Dict[str, Any]] = []
        for item in self.state["queued_commands"]:
            target = item.get("device_id")
            if target is None or target == device_id:
                matched.append(item)
            else:
                remaining.append(item)
        if matched:
            self.state["queued_commands"] = remaining
            self._save()
        return matched

    def record_event(self, event_name: str, device_id: str, data: Any) -> Dict[str, Any]:
        entry = {
            "ts": time.time(),
            "event": event_name,
            "device_id": device_id,
            "data": data,
        }
        self.state["events"].append(entry)
        self.state["events"] = self.state["events"][-200:]
        self._save()
        return entry

    def recent_events(self, limit: int = 30, event_filter: str | None = None) -> List[Dict[str, Any]]:
        events = self.state["events"]
        if event_filter:
            events = [e for e in events if e.get("event") == event_filter]
        return events[-max(1, min(limit, 200)) :]
