#!/usr/bin/env python3
"""Host-side StockPiler3 snapshot via RoRBridge (no Cursor MCP reload needed)."""

from __future__ import annotations

import argparse
import json
import os
import sys

_HERE = os.path.dirname(os.path.abspath(__file__))
if _HERE not in sys.path:
    sys.path.insert(0, _HERE)

from bridge import DEFAULT_TIMEOUT_SECONDS, FileBridge  # noqa: E402

DEFAULT_GAME_ROOT = os.environ.get(
    "ROR_GAME_ROOT",
    r"C:\Users\talla\Games\Return of Reckoning",
)


def main() -> int:
    parser = argparse.ArgumentParser(description="Dump live StockPiler3 via RoRBridge")
    parser.add_argument(
        "action",
        choices=("snapshot", "force", "health", "ping"),
        help="snapshot | force (Planner.Build force) | health | ping",
    )
    parser.add_argument(
        "--timeout",
        type=float,
        default=DEFAULT_TIMEOUT_SECONDS,
        help="seconds to wait for addon reply",
    )
    args = parser.parse_args()
    bridge = FileBridge(os.path.abspath(os.environ.get("ROR_GAME_ROOT", DEFAULT_GAME_ROOT)))

    if args.action == "health":
        print(json.dumps(bridge.health(), indent=2, ensure_ascii=True))
        return 0
    if args.action == "ping":
        rid = bridge.enqueue_ping()
        result = bridge.wait_for_result(rid, timeout_seconds=args.timeout)
    elif args.action == "force":
        rid = bridge.enqueue_sp3_force_build()
        result = bridge.wait_for_result(rid, timeout_seconds=args.timeout)
    else:
        rid = bridge.enqueue_sp3_snapshot()
        result = bridge.wait_for_result(rid, timeout_seconds=args.timeout)

    print(
        json.dumps(
            {
                "requestId": result.request_id,
                "status": result.status,
                "error": result.error,
                "data": result.data,
            },
            indent=2,
            ensure_ascii=True,
        )
    )
    return 0 if result.status == "DONE" and not result.error else 1


if __name__ == "__main__":
    raise SystemExit(main())
