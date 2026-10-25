"""File IPC bridge for RoR MCP (LibQuery-style CSV + TextLog)."""

from __future__ import annotations

import base64
import csv
import glob
import json
import os
import re
import threading
import time
import uuid
from dataclasses import dataclass
from datetime import datetime, timezone
from typing import Any

PROTOCOL_VERSION = 1
CHUNK_SIZE = 64
DEFAULT_TIMEOUT_SECONDS = 30.0
HEARTBEAT_MAX_AGE_SECONDS = 8.0
SCRIPT_CSV_GLOB = "rm_*.script.csv"

REQUEST_HEADER = ["ID", "RequestId", "Op", "Status", "ScriptRef", "OptionsB64"]
# Result TextLog / parsed rows (addon → host)
# Seq/Total/Chunk support multi-line base64 payloads.
RESULT_COLUMNS = 7  # ID,RequestId,Status,Error,Seq,Total,Chunk

_SAFE_ID_RE = re.compile(r"[^A-Za-z0-9_\-]")


def now_utc_text() -> str:
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def sanitize_activity_note(note: str | None, limit: int = 120) -> str:
    """Player-facing one-liner stored in request options (shown in game chat)."""
    text = " ".join(str(note or "").split())
    text = text.replace('"', "'").replace("\\", "/").replace("\x00", "")
    if len(text) > limit:
        text = text[: limit - 1].rstrip() + "..."
    return text


def now_epoch_ms() -> int:
    return int(time.time() * 1000)


def safe_request_id(prefix: str = "r") -> str:
    raw = f"{prefix}{uuid.uuid4().hex[:16]}"
    return _SAFE_ID_RE.sub("_", raw)


def safe_ref_name(request_id: str) -> str:
    text = _SAFE_ID_RE.sub("_", str(request_id or "req"))
    if not text:
        text = "req"
    return "rm_" + text[:100]


def encode_b64_text(text: str) -> str:
    return base64.b64encode((text or "").encode("utf-8")).decode("ascii")


def decode_b64_text(payload: str) -> str:
    if not payload:
        return ""
    return base64.b64decode(str(payload).encode("ascii")).decode("utf-8")


def encode_b64_json(payload: Any) -> str:
    text = json.dumps(payload if payload is not None else {}, separators=(",", ":"), ensure_ascii=True)
    return base64.b64encode(text.encode("utf-8")).decode("ascii")


def decode_b64_json(payload: str) -> Any:
    if not payload:
        return None
    decoded = base64.b64decode(str(payload).encode("ascii")).decode("utf-8")
    if not decoded:
        return None
    return json.loads(decoded)


def is_war_unicode_textlog(path: str) -> bool:
    try:
        with open(path, "rb") as handle:
            head = handle.read(4)
    except OSError:
        return False
    if not head:
        return False
    return head.startswith(b"\xff\xfe") or head.startswith(b"\xfe\xff")


def rotate_blocking_textlog(path: str) -> bool:
    if not os.path.exists(path):
        return False
    if is_war_unicode_textlog(path):
        return False
    bak = path + f".blocked-{int(time.time())}.bak"
    try:
        os.replace(path, bak)
        return True
    except OSError:
        return False


def write_chunked_payload_csv(path: str, payload: str) -> None:
    directory = os.path.dirname(path)
    if directory:
        os.makedirs(directory, exist_ok=True)
    temp_path = path + ".tmp"
    body = str(payload or "")
    with open(temp_path, "w", newline="", encoding="utf-8") as handle:
        writer = csv.writer(handle, lineterminator="\n")
        writer.writerow(["Ignored by BuildTableFromCSV", "", ""])
        writer.writerow(["ID", "Seq", "Chunk"])
        if not body:
            writer.writerow([1, 0, ""])
        else:
            seq = 0
            for offset in range(0, len(body), CHUNK_SIZE):
                writer.writerow([seq + 1, seq, body[offset : offset + CHUNK_SIZE]])
                seq += 1
    os.replace(temp_path, path)


def write_requests_index(path: str, rows: list[list[Any]]) -> None:
    directory = os.path.dirname(path)
    if directory:
        os.makedirs(directory, exist_ok=True)
    temp_path = path + ".tmp"
    with open(temp_path, "w", newline="", encoding="utf-8") as handle:
        writer = csv.writer(handle, lineterminator="\n")
        writer.writerow(["Ignored by BuildTableFromCSV"] + [""] * (len(REQUEST_HEADER) - 1))
        writer.writerow(REQUEST_HEADER)
        for index, row in enumerate(rows, start=1):
            padded = [index] + list(row)[:5]
            while len(padded) < 6:
                padded.append("")
            writer.writerow(padded[:6])
    os.replace(temp_path, path)


def normalize_row(raw_row: list[Any]) -> list[str]:
    return ["" if cell is None else str(cell).strip() for cell in raw_row]


def read_csv_rows(path: str, expected_columns: int) -> list[list[str]]:
    rows: list[list[str]] = []
    if not os.path.exists(path):
        return rows

    for encoding in ("utf-16", "utf-8-sig", "utf-8"):
        try:
            with open(path, "r", newline="", encoding=encoding) as handle:
                reader = csv.reader(handle)
                for raw_row in reader:
                    row = normalize_row(raw_row)
                    if len(row) < expected_columns:
                        continue
                    if row[0] in ("ID", "Ignored by BuildTableFromCSV"):
                        continue
                    if len(row) > expected_columns:
                        row = row[-expected_columns:]
                    rows.append(row)
            return rows
        except UnicodeError:
            continue

    raise UnicodeError(f"Unable to decode CSV: {path}")


def read_chunked_payload_file(path: str) -> str:
    chunks: list[tuple[int, str]] = []
    for row in read_csv_rows(path, 3):
        try:
            seq = int(float(row[1]))
        except (TypeError, ValueError):
            try:
                seq = int(float(row[0])) - 1
            except (TypeError, ValueError):
                continue
        chunk = row[2]
        if chunk == "Chunk":
            continue
        chunks.append((seq, chunk))
    chunks.sort(key=lambda item: item[0])
    return "".join(item[1] for item in chunks)


@dataclass
class BridgeResult:
    request_id: str
    status: str
    error: str | None
    data: Any
    raw_json: str | None = None


class FileBridge:
    """Host-side file IPC against a RoR game root."""

    def __init__(self, game_root: str):
        self.game_root = os.path.abspath(game_root)
        self.logs_dir = os.path.join(self.game_root, "logs")
        self.requests_csv = os.path.join(self.logs_dir, "rormcp_requests.csv")
        self.results_log = os.path.join(self.logs_dir, "rormcp_results.log")
        self.status_log = os.path.join(self.logs_dir, "rormcp_status.log")
        self._lock = threading.Lock()
        self._seen_result_keys: set[str] = set()
        os.makedirs(self.logs_dir, exist_ok=True)
        rotate_blocking_textlog(self.results_log)
        rotate_blocking_textlog(self.status_log)
        # Drop leftover payload CSVs from prior sessions (keep only current PENDING refs).
        self.sweep_orphan_script_csvs()

    def read_chunked_payload(self, path: str) -> str:
        return read_chunked_payload_file(path)

    def script_csv_path(self, request_id: str) -> str:
        return os.path.join(self.logs_dir, safe_ref_name(request_id) + ".script.csv")

    def _list_script_csv_paths(self) -> list[str]:
        return sorted(glob.glob(os.path.join(self.logs_dir, SCRIPT_CSV_GLOB)))

    def _pending_index_rows(self) -> list[list[str]]:
        """Return pending request rows as [RequestId, Op, Status, ScriptRef, OptionsB64]."""
        if not os.path.exists(self.requests_csv):
            return []
        pending: list[list[str]] = []
        for row in read_csv_rows(self.requests_csv, 6):
            # CSV columns: ID, RequestId, Op, Status, ScriptRef, OptionsB64
            request_id = row[1]
            status = row[3]
            if not request_id or request_id == "RequestId":
                continue
            if str(status).upper() != "PENDING":
                continue
            pending.append([row[1], row[2], row[3], row[4], row[5] if len(row) > 5 else ""])
        return pending

    def _pending_script_refs(self) -> set[str]:
        refs: set[str] = set()
        for row in self._pending_index_rows():
            ref = str(row[3] or "").replace("\\", "/")
            if ref.startswith("logs/"):
                ref = ref[5:]
            if ref:
                refs.add(os.path.basename(ref))
        return refs

    def _unlink_quiet(self, path: str) -> bool:
        try:
            if os.path.isfile(path):
                os.remove(path)
                return True
        except OSError:
            return False
        return False

    def sweep_orphan_script_csvs(self, keep_refs: set[str] | None = None) -> list[str]:
        """Delete rm_*.script.csv files not referenced by a PENDING request."""
        with self._lock:
            keep = set(keep_refs) if keep_refs is not None else self._pending_script_refs()
            deleted: list[str] = []
            for path in self._list_script_csv_paths():
                name = os.path.basename(path)
                if name in keep:
                    continue
                if self._unlink_quiet(path):
                    deleted.append(name)
            return deleted

    def finalize_request(self, request_id: str) -> dict[str, Any]:
        """Drop completed request from the index and delete its payload (+ other orphans)."""
        rid = str(request_id or "")
        deleted: list[str] = []
        with self._lock:
            script_path = self.script_csv_path(rid)
            if self._unlink_quiet(script_path):
                deleted.append(os.path.basename(script_path))

            remaining = [row for row in self._pending_index_rows() if row[0] != rid]
            write_requests_index(self.requests_csv, remaining)

            keep = {os.path.basename(str(row[3] or "")) for row in remaining if row[3]}
            for path in self._list_script_csv_paths():
                name = os.path.basename(path)
                if name in keep:
                    continue
                if self._unlink_quiet(path):
                    deleted.append(name)

        return {"requestId": rid, "deleted": deleted, "deletedCount": len(deleted)}

    def enqueue_request(self, op: str, code: str = "", options: dict | None = None) -> str:
        prefix = "s"
        if op == "bridge.ping":
            prefix = "p"
        elif op == "bags.dump":
            prefix = "b"
        elif op == "chat.send":
            prefix = "c"
        elif op.startswith("sp3."):
            prefix = "sp"
        request_id = safe_request_id(prefix)
        script_name = safe_ref_name(request_id) + ".script.csv"
        script_path = os.path.join(self.logs_dir, script_name)
        options = dict(options or {})
        options.setdefault("protocolVersion", PROTOCOL_VERSION)
        options.setdefault("enqueuedUtc", now_utc_text())
        note = sanitize_activity_note(options.get("note"))
        if note:
            options["note"] = note
        else:
            options.pop("note", None)

        with self._lock:
            # Drop stale payloads from finished requests before writing a new one.
            keep_while_write = {script_name}
            for path in self._list_script_csv_paths():
                name = os.path.basename(path)
                if name in keep_while_write:
                    continue
                self._unlink_quiet(path)

            # Script body is raw Lua source (UTF-8), chunked for BuildTableFromCSV.
            # Non-script ops still write an empty payload file for path consistency.
            write_chunked_payload_csv(script_path, code or "")
            write_requests_index(
                self.requests_csv,
                [
                    [
                        request_id,
                        op,
                        "PENDING",
                        script_name,
                        encode_b64_json(options),
                    ]
                ],
            )
        return request_id

    def enqueue_script(self, code: str, op: str = "script.run", options: dict | None = None) -> str:
        return self.enqueue_request(op, code=code, options=options)

    def enqueue_ping(self) -> str:
        return self.enqueue_request("bridge.ping", options={"kind": "ping"})

    def enqueue_bags_dump(self, options: dict | None = None) -> str:
        return self.enqueue_request("bags.dump", options=options or {"kind": "bags.dump"})

    def enqueue_chat_send(self, text: str, options: dict | None = None) -> str:
        return self.enqueue_request(
            "chat.send",
            code=str(text or ""),
            options=options or {"kind": "chat.send"},
        )

    def enqueue_sp3_snapshot(self, options: dict | None = None) -> str:
        return self.enqueue_request(
            "sp3.snapshot",
            options=options or {"kind": "sp3.snapshot"},
        )

    def enqueue_sp3_force_build(self, options: dict | None = None) -> str:
        return self.enqueue_request(
            "sp3.force_build",
            options=options or {"kind": "sp3.force_build"},
        )

    def _parse_result_rows(self) -> list[list[str]]:
        if not os.path.exists(self.results_log):
            return []
        return read_csv_rows(self.results_log, RESULT_COLUMNS)

    def collect_result(self, request_id: str) -> BridgeResult | None:
        """Assemble chunked result rows for request_id if complete."""
        rows = self._parse_result_rows()
        matching = [row for row in rows if row[1] == request_id]
        if not matching:
            return None

        # Prefer highest Total we have seen; wait until all Seq present.
        by_seq: dict[int, list[str]] = {}
        status = ""
        error = ""
        total = None
        for row in matching:
            try:
                seq = int(float(row[4]))
            except (TypeError, ValueError):
                continue
            try:
                total = int(float(row[5]))
            except (TypeError, ValueError):
                pass
            st = row[2]
            if st:
                status = st
            err = row[3]
            if err:
                error = err
            by_seq[seq] = row

        if total is None:
            total = max(by_seq.keys()) + 1 if by_seq else 0
        if len(by_seq) < total:
            return None

        parts = []
        for seq in range(total):
            row = by_seq.get(seq)
            if row is None:
                return None
            parts.append(row[6])

        payload_b64 = "".join(parts)
        data = None
        raw_json = None
        if payload_b64:
            try:
                raw_json = decode_b64_text(payload_b64)
                data = json.loads(raw_json) if raw_json else None
            except (ValueError, json.JSONDecodeError, UnicodeError):
                data = {"rawB64": payload_b64}
                raw_json = None

        return BridgeResult(
            request_id=request_id,
            status=status or "DONE",
            error=error or None,
            data=data,
            raw_json=raw_json,
        )

    def wait_for_result(self, request_id: str, timeout_seconds: float = DEFAULT_TIMEOUT_SECONDS) -> BridgeResult:
        deadline = time.time() + max(0.1, float(timeout_seconds))
        try:
            while time.time() < deadline:
                result = self.collect_result(request_id)
                if result is not None:
                    return result
                time.sleep(0.2)
            return BridgeResult(
                request_id=request_id,
                status="ERROR",
                error="TIMEOUT",
                data={
                    "message": "No reply from RoRBridge before timeout",
                    "hint": "Is WAR running with RoRBridge enabled (/rormcp on)?",
                    "timeoutSeconds": timeout_seconds,
                },
            )
        finally:
            # Payload CSVs are only needed until the addon reads them; always tidy up.
            self.finalize_request(request_id)

    def latest_status(self) -> dict[str, Any] | None:
        if not os.path.exists(self.status_log):
            return None
        rows = read_csv_rows(self.status_log, 8)
        if not rows:
            return None
        row = rows[-1]
        # ID,SessionId,StartedUtc,LastHeartbeatUtc,LastHeartbeatEpochMs,ProtocolVersion,Enabled,LastRequestId
        # Client Lua has no portable UTC epoch — prefer status log mtime for liveness.
        try:
            mtime_age = max(0.0, time.time() - os.path.getmtime(self.status_log))
        except OSError:
            mtime_age = None
        try:
            heartbeat_ms = int(float(row[4]))
        except (TypeError, ValueError):
            heartbeat_ms = 0
        enabled = str(row[6]).lower() in ("1", "true", "yes", "on")
        healthy = (
            mtime_age is not None
            and mtime_age <= HEARTBEAT_MAX_AGE_SECONDS
            and enabled
        )
        return {
            "sessionId": row[1],
            "startedUtc": row[2],
            "lastHeartbeatUtc": row[3],
            "lastHeartbeatEpochMs": heartbeat_ms,
            "protocolVersion": row[5],
            "enabled": row[6],
            "lastRequestId": row[7] if len(row) > 7 else "",
            "heartbeatAgeSeconds": mtime_age,
            "healthy": healthy,
        }

    def health(self) -> dict[str, Any]:
        status = self.latest_status()
        orphan_sweep = self.sweep_orphan_script_csvs()
        return {
            "gameRoot": self.game_root,
            "logsDir": self.logs_dir,
            "protocolVersion": PROTOCOL_VERSION,
            "addonStatus": status,
            "requestsCsvExists": os.path.exists(self.requests_csv),
            "resultsLogExists": os.path.exists(self.results_log),
            "statusLogExists": os.path.exists(self.status_log),
            "bridgeHealthy": bool(status and status.get("healthy")),
            "scriptCsvCount": len(self._list_script_csv_paths()),
            "orphansDeleted": orphan_sweep,
        }
