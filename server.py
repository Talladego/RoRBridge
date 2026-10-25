#!/usr/bin/env python3
"""RoR MCP Bridge — stdio MCP server for Cursor ↔ live WAR client scripts."""

from __future__ import annotations

import json
import os
import sys
from typing import Any

# Avoid Controlled Folder Access popups when the repo lives under Documents
# (Python otherwise writes tools/ror-mcp/__pycache__ on every MCP start).
os.environ.setdefault("PYTHONDONTWRITEBYTECODE", "1")
sys.dont_write_bytecode = True

# Allow running as `python server.py` from this directory.
_HERE = os.path.dirname(os.path.abspath(__file__))
if _HERE not in sys.path:
    sys.path.insert(0, _HERE)

from bridge import DEFAULT_TIMEOUT_SECONDS, FileBridge  # noqa: E402
from mcp.server.mcpserver import MCPServer  # noqa: E402

DEFAULT_GAME_ROOT = os.environ.get(
    "ROR_GAME_ROOT",
    r"C:\Users\talla\Games\Return of Reckoning",
)


def _game_root() -> str:
    return os.path.abspath(os.environ.get("ROR_GAME_ROOT", DEFAULT_GAME_ROOT))


def _bridge() -> FileBridge:
    return FileBridge(_game_root())


def _as_text(payload: Any) -> str:
    return json.dumps(payload, indent=2, ensure_ascii=True)


mcp = MCPServer(
    name="ror-mcp",
    title="RoR MCP Bridge",
    instructions=(
        "Talk to a running Return of Reckoning client via the RoRBridge addon "
        "(file IPC under <game>/logs). Enable the addon in-game with /rormcp on. "
        "run_script executes Lua through the engine /script command and returns "
        "structured JSON from RoRBridge.Complete. "
        "Whenever you call a tool that sends a request to the game (ping, run_script, "
        "dump_bags, chat_send, dump_sp3, force_build_sp3), pass note: one short "
        "player-facing sentence describing what you are doing. RoRBridge prints it in chat."
    ),
)


@mcp.tool(
    name="bridge_health",
    description="Check RoRBridge addon liveness (status TextLog mtime + enabled flag) and game root paths.",
)
def bridge_health() -> str:
    return _as_text(_bridge().health())


@mcp.tool(
    name="ping",
    description=(
        "Round-trip bridge.ping through the RoRBridge addon (no Lua eval). Requires /rormcp on. "
        "Pass note: a short player-facing sentence; it is printed in game chat."
    ),
)
def ping(note: str = "", timeout_seconds: float = DEFAULT_TIMEOUT_SECONDS) -> str:
    bridge = _bridge()
    request_id = bridge.enqueue_request("bridge.ping", options={"kind": "ping", "note": note})
    result = bridge.wait_for_result(request_id, timeout_seconds=timeout_seconds)
    return _as_text(
        {
            "requestId": result.request_id,
            "status": result.status,
            "error": result.error,
            "data": result.data,
        }
    )


@mcp.tool(
    name="run_script",
    description=(
        "Run arbitrary Lua in the live RoR client via /script and return the pcall result. "
        "Prefer `return <expr>` so the value is captured. Requires WAR + RoRBridge with /rormcp on. "
        "Scripts are length-limited by the engine chat/script command budget. "
        "For bag contents prefer dump_bags (native addon path). "
        "Pass note: a short player-facing sentence; it is printed in game chat."
    ),
)
def run_script(code: str, note: str = "", timeout_seconds: float = DEFAULT_TIMEOUT_SECONDS) -> str:
    if code is None or str(code).strip() == "":
        return _as_text({"status": "ERROR", "error": "EMPTY_CODE"})
    bridge = _bridge()
    request_id = bridge.enqueue_script(
        str(code),
        op="script.run",
        options={"kind": "script.run", "note": note},
    )
    result = bridge.wait_for_result(request_id, timeout_seconds=timeout_seconds)
    return _as_text(
        {
            "requestId": result.request_id,
            "status": result.status,
            "error": result.error,
            "data": result.data,
        }
    )


@mcp.tool(
    name="dump_bags",
    description=(
        "Read the player's inventory backpack via GetInventoryItemData in the RoRBridge addon "
        "(OnUpdate context — more reliable than run_script for bags). Returns slot/name/stack/uniqueID. "
        "Pass note: a short player-facing sentence; it is printed in game chat."
    ),
)
def dump_bags(note: str = "", timeout_seconds: float = DEFAULT_TIMEOUT_SECONDS) -> str:
    bridge = _bridge()
    request_id = bridge.enqueue_bags_dump({"kind": "bags.dump", "note": note})
    result = bridge.wait_for_result(request_id, timeout_seconds=timeout_seconds)
    return _as_text(
        {
            "requestId": result.request_id,
            "status": result.status,
            "error": result.error,
            "data": result.data,
        }
    )


@mcp.tool(
    name="chat_send",
    description=(
        "Send plain chat text via SendChatText(text, L\"\") in the addon OnUpdate context "
        "(no /script, no /say prefix). Channel depends on client default for empty channel arg. "
        "Pass note: a short player-facing sentence; it is printed in game chat (separate from text)."
    ),
)
def chat_send(text: str, note: str = "", timeout_seconds: float = DEFAULT_TIMEOUT_SECONDS) -> str:
    if text is None or str(text).strip() == "":
        return _as_text({"status": "ERROR", "error": "EMPTY_CHAT_TEXT"})
    bridge = _bridge()
    request_id = bridge.enqueue_chat_send(str(text), options={"kind": "chat.send", "note": note})
    result = bridge.wait_for_result(request_id, timeout_seconds=timeout_seconds)
    return _as_text(
        {
            "requestId": result.request_id,
            "status": result.status,
            "error": result.error,
            "data": result.data,
        }
    )


@mcp.tool(
    name="dump_sp3",
    description=(
        "Live StockPiler3 snapshot from the RoRBridge addon (OnUpdate): version, Optimistic/"
        "AutoGrow/AutoBuy flags, plan rows (status/stock/craftable), brew ready/canBrew/session, "
        "flask counts, buy jobs. Prefer this over run_script for SP3 (avoids /script length cap). "
        "Pass note: a short player-facing sentence; it is printed in game chat."
    ),
)
def dump_sp3(note: str = "", timeout_seconds: float = DEFAULT_TIMEOUT_SECONDS) -> str:
    bridge = _bridge()
    request_id = bridge.enqueue_sp3_snapshot({"kind": "sp3.snapshot", "note": note})
    result = bridge.wait_for_result(request_id, timeout_seconds=timeout_seconds)
    return _as_text(
        {
            "requestId": result.request_id,
            "status": result.status,
            "error": result.error,
            "data": result.data,
        }
    )


@mcp.tool(
    name="force_build_sp3",
    description=(
        "Force StockPiler3 Planner.Build({force=true}) in-client, then return the same snapshot "
        "as dump_sp3. Use when Watch UI looks stale vs bags (same effect as /sp3 dumpall's "
        "watchplan rebuild, without dumping bags to uilog). "
        "Pass note: a short player-facing sentence; it is printed in game chat."
    ),
)
def force_build_sp3(note: str = "", timeout_seconds: float = DEFAULT_TIMEOUT_SECONDS) -> str:
    bridge = _bridge()
    request_id = bridge.enqueue_sp3_force_build({"kind": "sp3.force_build", "note": note})
    result = bridge.wait_for_result(request_id, timeout_seconds=timeout_seconds)
    return _as_text(
        {
            "requestId": result.request_id,
            "status": result.status,
            "error": result.error,
            "data": result.data,
        }
    )


def main() -> None:
    # MCP 2.x stdio entrypoint
    mcp.run()


if __name__ == "__main__":
    main()
