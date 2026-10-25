"""Print items from a prior bags.dump result (host-side; no live request)."""

from __future__ import annotations

import json
import os
import sys

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
if ROOT not in sys.path:
    sys.path.insert(0, ROOT)

from bridge import FileBridge  # noqa: E402

DEFAULT_GAME_ROOT = os.environ.get(
    "ROR_GAME_ROOT",
    r"C:\Users\talla\Games\Return of Reckoning",
)


def main() -> int:
    game_root = os.path.abspath(os.environ.get("ROR_GAME_ROOT", DEFAULT_GAME_ROOT))
    request_id = sys.argv[1] if len(sys.argv) > 1 else ""
    if not request_id:
        print("usage: python -m spike.print_last_bags <requestId>", file=sys.stderr)
        return 2

    bridge = FileBridge(game_root)
    res = bridge.collect_result(request_id)
    result = (res.data or {}).get("result") or {}
    items = result.get("items") or []
    print("count", result.get("count"), "encoded", len([i for i in items if isinstance(i, dict)]))
    for item in items:
        if isinstance(item, dict):
            print(f"{item.get('slot'):3}  x{item.get('stack'):<3}  {item.get('name')}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
