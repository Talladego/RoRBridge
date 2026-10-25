# RoR MCP Bridge — Phase 0 spike notes

Live-client verification checklist (run while logged into WAR with `RoRBridge` enabled via `/rormcp on`):

1. **Host CSV → addon:** MCP/`bridge.py` writes `logs/rormcp_requests.csv` + `rm_<id>.script.csv`; addon polls with `BuildTableFromCSV` (discard first row).
2. **Addon → host TextLog:** replies land in UTF-16 `logs/rormcp_results.log`; Python reads via utf-16/utf-8 fallback.
3. **Eval:** no `loadstring` in client Lua — scripts run only via `SendChatText(L"/script " .. wrap, L"")`.
4. **Length:** `maxScriptCommandChars` (default 1800) bounds the wrapped `/script` line; oversized scripts return `SCRIPT_TOO_LONG` without calling `SendChatText`.

Automated host-side coverage: `python -m spike.test_csv_roundtrip` (from the repo root).

## Known constraints (confirmed without needing a login)

| Item | Result |
| :--- | :--- |
| `loadstring` | Unavailable (global dump + AceTimer comment) |
| Host → game files | UTF-8 CSV + ignored first row + 64-char chunks |
| Game → host files | UTF-16 TextLog only (no arbitrary file write API) |
| Status heartbeat | TextLog `rormcp_status.log` (addon cannot atomically rewrite a CSV) |