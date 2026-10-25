"""Host-side protocol tests for chunked request CSVs (no game client required)."""

from __future__ import annotations

import os
import sys
import tempfile
import unittest

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
if ROOT not in sys.path:
    sys.path.insert(0, ROOT)

from bridge import (  # noqa: E402
    CHUNK_SIZE,
    PROTOCOL_VERSION,
    FileBridge,
    sanitize_activity_note,
    write_chunked_payload_csv,
)


class CsvRoundtripTests(unittest.TestCase):
    def test_chunked_payload_roundtrip(self):
        payload = ("abcdef" * 40) + "END"
        with tempfile.TemporaryDirectory() as tmp:
            path = os.path.join(tmp, "rm_test.script.csv")
            write_chunked_payload_csv(path, payload)
            bridge = FileBridge(tmp)
            joined = bridge.read_chunked_payload(path)
            self.assertEqual(joined, payload)
            # Ensure we actually chunked.
            self.assertGreater(len(payload), CHUNK_SIZE)

    def test_enqueue_request_writes_index(self):
        with tempfile.TemporaryDirectory() as tmp:
            logs = os.path.join(tmp, "logs")
            os.makedirs(logs)
            # Point bridge at a fake game root whose logs/ we own.
            bridge = FileBridge(tmp)
            rid = bridge.enqueue_script("return 1+1", op="script.run")
            self.assertTrue(rid)
            index_path = os.path.join(logs, "rormcp_requests.csv")
            self.assertTrue(os.path.isfile(index_path))
            script_path = os.path.join(logs, f"rm_{rid}.script.csv")
            self.assertTrue(os.path.isfile(script_path))
            body = bridge.read_chunked_payload(script_path)
            self.assertEqual(body, "return 1+1")
            self.assertEqual(PROTOCOL_VERSION, 1)

    def test_finalize_request_deletes_payload_and_orphans(self):
        with tempfile.TemporaryDirectory() as tmp:
            logs = os.path.join(tmp, "logs")
            os.makedirs(logs)
            stale = os.path.join(logs, "rm_staleold0000001.script.csv")
            write_chunked_payload_csv(stale, "old")
            bridge = FileBridge(tmp)
            # __init__ sweep should already remove orphan with no PENDING index.
            self.assertFalse(os.path.isfile(stale))

            rid = bridge.enqueue_script("return 9", op="script.run")
            script_path = os.path.join(logs, f"rm_{rid}.script.csv")
            self.assertTrue(os.path.isfile(script_path))

            # Simulate another leftover created while this request is pending.
            leftover = os.path.join(logs, "rm_leftoverdeadbeef1.script.csv")
            write_chunked_payload_csv(leftover, "x")

            info = bridge.finalize_request(rid)
            self.assertGreaterEqual(info["deletedCount"], 1)
            self.assertFalse(os.path.isfile(script_path))
            self.assertFalse(os.path.isfile(leftover))
            # Index should no longer list the finished request as PENDING.
            self.assertEqual(bridge._pending_index_rows(), [])

    def test_activity_note_is_sanitized_into_options(self):
        self.assertEqual(sanitize_activity_note('  hello   "world"  '), "hello 'world'")
        self.assertEqual(sanitize_activity_note(""), "")
        with tempfile.TemporaryDirectory() as tmp:
            os.makedirs(os.path.join(tmp, "logs"))
            bridge = FileBridge(tmp)
            bridge.enqueue_request("bags.dump", options={"kind": "bags.dump", "note": 'Check "bags"'})
            rows = bridge._pending_index_rows()
            self.assertEqual(len(rows), 1)
            import base64
            import json

            options = json.loads(base64.b64decode(rows[0][4]))
            self.assertEqual(options["note"], "Check 'bags'")


if __name__ == "__main__":
    unittest.main()
