"""Unit & integration tests for python/server.py HTTP security, SSE, and stdio."""

from __future__ import annotations

import copy
import http.client
import json
import os
import queue
import re
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from unittest import mock

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

import render
import server


def _drain(sse) -> list:
    items = []
    while True:
        try:
            items.append(sse.get(timeout=0))
        except server.queue.Empty:
            return items


class TestEventMailbox(unittest.TestCase):
    def test_stalled_client_keeps_the_latest_render_of_each_cell(self):
        session = server.NotebookSession(emit_fn=lambda e: None)
        self.addCleanup(session.close)
        session.cmd_render(
            {"cells": [{"cell_type": "code", "source": "a"}, {"cell_type": "code", "source": "b"}]}
        )
        sse = session.add_sse_client()
        for i in range(400):
            session.cells[i % 2]["outputs"] = [
                {"output_type": "stream", "name": "stdout", "text": f"step {i}\n"}
            ]
            session._broadcast_cell(i % 2)
            session.cmd_cursor({"index": i % 2})
        pending = _drain(sse)
        self.assertEqual(sorted(event for event, _ in pending), ["cell", "cell", "cursor"])
        cells = {json.loads(d)["index"]: json.loads(d)["html"] for e, d in pending if e == "cell"}
        self.assertIn("step 398", cells[0])
        self.assertIn("step 399", cells[1])

        # a full render replaces the cell renders queued before it, not after it
        session._broadcast_cell(0)
        session._broadcast_full()
        session._broadcast_cell(1)
        self.assertEqual([event for event, _ in _drain(sse)], ["full", "cell"])


class TestHTTPAndSecurity(unittest.TestCase):
    def setUp(self):
        self.tmpdir = tempfile.TemporaryDirectory()
        self.events: list[dict] = []
        self.session = server.NotebookSession(emit_fn=self.events.append)
        self.session.notebook_dir = self.tmpdir.name
        self.httpd = server.start_http_server(self.session)
        self.port = self.session.port
        self.token = self.session.token

    def tearDown(self):
        self.session.close()
        self.httpd.shutdown()
        self.httpd.server_close()
        self.tmpdir.cleanup()

    def _req(self, method: str, path: str, headers=None, body=None):
        conn = http.client.HTTPConnection("127.0.0.1", self.port, timeout=5)
        try:
            conn.request(method, path, body=body, headers=headers or {})
            resp = conn.getresponse()
            data = resp.read()
            return resp.status, data, dict(resp.getheaders())
        finally:
            conn.close()

    def test_rejects_bad_host_and_missing_token(self):
        st, _, _ = self._req("GET", f"/?token={self.token}", headers={"Host": "evil.com:1"})
        self.assertEqual(st, 403)
        st, _, _ = self._req("GET", "/")
        self.assertEqual(st, 403)
        st, _, _ = self._req("GET", "/?token=wrong")
        self.assertEqual(st, 403)
        st, body, headers = self._req("GET", f"/?token={self.token}")
        self.assertEqual(st, 200)
        self.assertIn(b"EventSource", body)
        self.assertEqual(headers.get("Referrer-Policy"), "no-referrer")
        nonce = re.search(rb'<script nonce="([^"]+)">', body).group(1).decode()
        csp = headers.get("Content-Security-Policy", "")
        self.assertIn(f"script-src 'nonce-{nonce}'", csp)
        for directive in ("object-src 'none'", "base-uri 'none'", "frame-ancestors 'none'"):
            self.assertIn(directive, csp)
        frame_src = re.search(r"frame-src ([^;]+)", csp).group(1).split()
        self.assertIn("http://127.0.0.1:*", frame_src)
        self.assertIn("http://localhost:*", frame_src)
        self.assertFalse([s for s in frame_src if "*" in s.split(":")[0] or s in ("'self'", "*")])
        _, body2, _ = self._req("GET", f"/?token={self.token}")
        self.assertNotIn(nonce.encode(), body2)

    def test_post_action_checks_origin_and_emits_jump(self):
        payload = json.dumps(
            {"action": "jump", "kind": "file", "path": "/a.py", "line": 7}
        ).encode()
        st, _, _ = self._req("POST", f"/action?token={self.token}", body=payload)
        self.assertEqual(st, 403)

        st, _, _ = self._req(
            "POST",
            f"/action?token={self.token}",
            headers={"Origin": "http://evil.com"},
            body=payload,
        )
        self.assertEqual(st, 403)

        st, _, _ = self._req(
            "POST",
            f"/action?token={self.token}",
            headers={"Origin": f"http://127.0.0.1:{self.port}"},
            body=payload,
        )
        self.assertEqual(st, 200)
        self.assertTrue(
            any(
                e.get("type") == "open_file" and e.get("path") == "/a.py" and e.get("line") == 7
                for e in self.events
            )
        )

    def test_asset_blocks_path_traversal_and_serves_inside_dir(self):
        img_path = os.path.join(self.tmpdir.name, "pic.png")
        with open(img_path, "wb") as fh:
            fh.write(b"hello-asset")

        st, data, headers = self._req("GET", f"/asset?path=pic.png&token={self.token}")
        self.assertEqual(st, 200)
        self.assertEqual(data, b"hello-asset")
        self.assertEqual(headers.get("Content-Type"), "image/png")
        self.assertEqual(headers.get("Content-Security-Policy"), "sandbox")

        st, _, _ = self._req("GET", f"/asset?path=../../etc/passwd&token={self.token}")
        self.assertEqual(st, 403)

        outside = tempfile.NamedTemporaryFile(delete=False)
        outside.write(b"secret")
        outside.close()
        try:
            link_path = os.path.join(self.tmpdir.name, "escape.png")
            os.symlink(outside.name, link_path)
            st, _, _ = self._req("GET", f"/asset?path=escape.png&token={self.token}")
            self.assertEqual(st, 403)
        finally:
            os.unlink(outside.name)

    def test_asset_serves_project_images_only(self):
        root = self.tmpdir.name
        os.mkdir(os.path.join(root, ".git"))
        os.mkdir(os.path.join(root, "assets"))
        nb_dir = os.path.join(root, "week1")
        os.mkdir(nb_dir)
        self.session.notebook_dir = nb_dir
        for name, body in (("assets/pic.png", b"png"), ("assets/pic.svg", b"<svg/>"), (".env", b"KEY=1")):
            with open(os.path.join(root, name), "wb") as fh:
                fh.write(body)

        st, data, _ = self._req("GET", f"/asset?path=../assets/pic.png&token={self.token}")
        self.assertEqual((st, data), (200, b"png"))
        st, _, headers = self._req("GET", f"/asset?path=../assets/pic.svg&token={self.token}")
        self.assertEqual(st, 200)
        self.assertEqual(headers.get("Content-Security-Policy"), "sandbox")
        st, _, _ = self._req("GET", f"/asset?path=../.env&token={self.token}")
        self.assertEqual(st, 403)
        st, _, _ = self._req("GET", f"/asset?path=../../outside.png&token={self.token}")
        self.assertEqual(st, 403)

    def test_asset_serves_image_types_only(self):
        nb_dir = self.tmpdir.name
        for name in ("evil.html", "evil.xhtml", "x.png#.html", "notes.txt", "a.svg"):
            with open(os.path.join(nb_dir, name), "wb") as fh:
                fh.write(b"<script>alert(1)</script>")
        os.symlink(os.path.join(nb_dir, "evil.html"), os.path.join(nb_dir, "alias.png"))
        for rel in ("evil.html", "evil.xhtml", "x.png%23.html", "notes.txt", "alias.png"):
            st, _, _ = self._req("GET", f"/asset?path={rel}&token={self.token}")
            self.assertEqual(st, 403, rel)
        st, _, _ = self._req("GET", f"/asset?path=a.svg%00.png&token={self.token}")
        self.assertEqual(st, 400)
        st, _, headers = self._req("GET", f"/asset?path=a.svg&token={self.token}")
        self.assertEqual((st, headers.get("Content-Security-Policy")), (200, "sandbox"))

    def test_sse_streams_initial_and_cursor_events(self):
        self.session.cmd_render(
            {
                "cells": [{"cell_type": "code", "source": "x = 1"}],
                "dir": self.tmpdir.name,
                "path": os.path.join(self.tmpdir.name, "test.ipynb"),
            }
        )
        received: list[str] = []
        self.session.cmd_cursor({"index": 0, "line": 1, "lines": 1, "ratio": 2})

        def reader():
            conn = http.client.HTTPConnection("127.0.0.1", self.port, timeout=5)
            conn.request("GET", f"/events?token={self.token}")
            resp = conn.getresponse()
            self.assertEqual(resp.status, 200)
            while True:
                line = resp.readline()
                if not line:
                    break
                decoded = line.decode("utf-8", errors="replace")
                received.append(decoded)
                if "event: shutdown" in decoded:
                    break
            conn.close()

        t = threading.Thread(target=reader, daemon=True)
        t.start()
        time.sleep(0.1)
        self.session.cmd_cursor({"index": 0})
        time.sleep(0.05)
        self.session.close()
        t.join(timeout=3)
        joined = "".join(received)
        self.assertIn("event: full", joined)
        self.assertIn("event: cursor", joined)
        # the last cursor is replayed right after the first render
        replay = 'data: {"index": 0, "line": 1, "lines": 1, "ratio": 1.0}'
        self.assertLess(joined.index("event: full"), joined.index(replay))
        self.assertIn('data: {"index": 0}', joined)
        self.assertIn("event: shutdown", joined)

    def test_export_sanitizes_content_disposition_and_cmd_export(self):
        nb_path = os.path.join(self.tmpdir.name, 'bad "name" café.ipynb')
        self.session.cmd_render(
            {
                "cells": [
                    {"cell_type": "markdown", "source": "# Hi"},
                    {"cell_type": "code", "source": "a = 1"},
                ],
                "path": nb_path,
            }
        )
        st, body, hdrs = self._req("GET", f"/export?report=1&token={self.token}")
        self.assertEqual(st, 200)
        self.assertIn(b"<h1>Hi</h1>", body)
        self.assertNotIn(b"EventSource", body)
        self.assertNotIn(b'class="cell-input"', body)
        cd = hdrs.get("Content-Disposition", "")
        self.assertIn('filename="bad__name__caf.report.html"', cd)

        res = self.session.cmd_export({"mode": "html"})
        self.assertTrue(res["ok"])
        self.assertTrue(os.path.isfile(res["path"]))

    def test_cmd_sync_reconciles_insert_above_and_remaps_running_msgs(self):
        nb = {
            "cells": [
                {
                    "cell_type": "code",
                    "source": "x = 1",
                    "execution_count": 3,
                    "outputs": [{"output_type": "stream", "name": "stdout", "text": "one\n"}],
                },
                {
                    "cell_type": "code",
                    "source": "y = x + 1",
                    "execution_count": 4,
                    "outputs": [],
                },
            ]
        }
        self.assertTrue(self.session.cmd_render({"notebook": json.dumps(nb)})["ok"])
        self.session._running_msgs["m1"] = {"index": 1, "code_hash": "h", "start_time": 0.0}

        # Insert a brand-new cell at index 0 above existing cells
        res = self.session.cmd_sync(
            {
                "cells": [
                    {"cell_type": "code", "source": "z = 0"},
                    {"cell_type": "code", "source": "x = 1"},
                    {"cell_type": "code", "source": "y = x + 1"},
                ]
            }
        )
        self.assertTrue(res["ok"])
        # Cell 0 is brand-new (no outputs); old cell 0 shifted to 1; old cell 1 shifted to 2
        self.assertIsNone(self.session.cells[0]["execution_count"])
        self.assertEqual(self.session.cells[1]["execution_count"], 3)
        self.assertEqual(len(self.session.cells[1]["outputs"]), 1)
        self.assertEqual(self.session.cells[2]["execution_count"], 4)
        self.assertEqual(self.session.exec_count_to_cell[3], 1)
        self.assertEqual(self.session.exec_count_to_cell[4], 2)
        self.assertEqual(self.session._running_msgs["m1"]["index"], 2)
        self.assertIn(1, self.session.exec_state)
        self.assertIn(2, self.session.exec_state)
        self.assertNotIn(0, self.session.exec_state)

    def test_kernel_death_marks_running_cells_errored_and_idle(self):
        self.session.cmd_render({"cells": [{"cell_type": "code", "source": "1"}]})
        self.session.cells[0]["status"] = "busy"
        self.session._running_msgs["dead1"] = {"index": 0, "code_hash": "h", "start_time": 0.0}
        self.events.clear()

        self.session._handle_kernel_death()

        self.assertEqual(self.session.cells[0]["status"], "idle")
        self.assertTrue(self.session.cells[0]["has_error"])
        self.assertEqual(self.session._running_msgs, {})
        self.assertTrue(
            any(
                e.get("type") == "cell_status"
                and e.get("index") == 0
                and e.get("status") == "idle"
                and e.get("has_error") is True
                for e in self.events
            )
        )
        self.assertTrue(
            any(e.get("type") == "kernel" and e.get("running") is False for e in self.events)
        )

    def _iopub(self, parent: str, msg_type: str, **content):
        self.session._handle_iopub_msg(
            {"parent_header": {"msg_id": parent}, "msg_type": msg_type, "content": content}
        )

    def _display(self, parent: str, msg_type: str, display_id: str, data: dict):
        self._iopub(parent, msg_type, data=data, metadata={}, transient={"display_id": display_id})

    def _cell_outputs_events(self) -> list[dict]:
        return [e for e in self.events if e.get("type") == "cell_outputs"]

    def test_post_action_rejects_local_app_frames(self):
        payload = json.dumps({"action": "jump", "kind": "file", "path": "/a.py", "line": 1})
        for origin in ("http://127.0.0.1:7860", "http://localhost:7860", "null"):
            st, _, _ = self._req(
                "POST",
                f"/action?token={self.token}",
                headers={"Origin": origin, "Content-Type": "text/plain"},
                body=payload.encode(),
            )
            self.assertEqual(st, 403, origin)
        self.assertFalse([e for e in self.events if e.get("type") == "jump"])

    def test_only_kernel_outputs_embed_local_frames(self):
        frame = '<iframe src="http://127.0.0.1:7860/" width="100%" height="500"></iframe>'
        own = f'<iframe src="http://127.0.0.1:{self.port}/"></iframe>'
        saved = {"output_type": "display_data", "data": {"text/html": frame}, "metadata": {}}
        self.session.cmd_render(
            {"cells": [{"cell_type": "code", "source": "launch()", "outputs": [saved]}]}
        )
        page = self.session.render_notebook_html()
        self.assertNotIn("<iframe", page)
        self.assertIn('<a href="http://127.0.0.1:7860/"', page)

        self.session._running_msgs["m1"] = {"index": 0, "code_hash": "h", "start_time": 0.0}
        self._iopub("m1", "display_data", data={"text/html": frame + own}, metadata={})
        page = self.session.render_notebook_html()
        self.assertEqual(page.count("<iframe"), 1)
        self.assertIn('sandbox="allow-scripts', page)
        self.assertNotIn(f":{self.port}/", page)
        self.session.cmd_sync({"cells": [{"cell_type": "code", "source": "launch()"}]})
        self.assertEqual(self.session.render_page().count("<iframe"), 1)
        self.assertNotIn("<iframe", self.session.render_page(export=True))

        self.session.cmd_render({"cells": [{"cell_type": "code", "source": "launch()"}]})
        self.assertEqual(self.session._live_outputs, {})

    def test_update_display_data_rewrites_output_in_place(self):
        self.session.cmd_render({"cells": [{"cell_type": "code", "source": "stream()"}]})
        self.session._running_msgs["m1"] = {"index": 0, "code_hash": "h", "start_time": 0.0}
        sse = self.session.add_sse_client()
        self.events.clear()

        self._display("m1", "display_data", "d1", {"text/markdown": ""})
        self._iopub("m1", "stream", name="stdout", text="between\n")
        self._display("m1", "update_display_data", "d1", {"text/markdown": "Hello **world**"})
        self._display("m1", "update_display_data", "unknown", {"text/plain": "ignored"})

        outputs = self.session.cells[0]["outputs"]
        self.assertEqual([o["output_type"] for o in outputs], ["display_data", "stream"])
        self.assertEqual(outputs[0]["data"], {"text/markdown": "Hello **world**"})
        self.assertNotIn("transient", outputs[0])
        # Within one interval nvim hears of it with the idle event, the preview when due
        self.assertEqual(self._cell_outputs_events(), [])
        self.session._clock = lambda: time.monotonic() + server.LIVE_OUTPUTS_INTERVAL
        self.session._flush_preview()
        last_event, last_data = _drain(sse)[-1]
        self.assertEqual(last_event, "cell")
        self.assertIn("<strong>world</strong>", json.loads(last_data)["html"])

        self._iopub("m1", "status", execution_state="idle")
        reported = self._cell_outputs_events()
        self.assertEqual(len(reported), 1)
        self.assertEqual(reported[0]["outputs"][0]["data"], {"text/markdown": "Hello **world**"})

    def test_update_display_data_reaches_other_cells_and_follows_sync(self):
        shown, update = "h = display(1, display_id=True)", "h.update(2)"
        self.session.cmd_render(
            {
                "cells": [
                    {"cell_type": "code", "source": shown},
                    {"cell_type": "code", "source": update},
                ]
            }
        )
        self.session._running_msgs["m1"] = {"index": 0, "code_hash": "h", "start_time": 0.0}
        self._iopub("m1", "execute_input", execution_count=1)
        self._display("m1", "display_data", "d1", {"text/plain": "1"})
        self._iopub("m1", "status", execution_state="idle")

        # A cell inserted above moves the displayed output to index 1
        self.session.cmd_sync(
            {
                "cells": [
                    {"cell_type": "code", "source": "z = 0"},
                    {"cell_type": "code", "source": shown},
                    {"cell_type": "code", "source": update},
                ]
            }
        )
        self.session._running_msgs["m2"] = {"index": 2, "code_hash": "h", "start_time": 0.0}
        self.events.clear()
        self.session._clock = lambda: 0.0
        self._display("m2", "update_display_data", "d1", {"text/plain": "2"})
        self.session._clock = lambda: server.LIVE_OUTPUTS_INTERVAL
        self.session._flush_live_outputs()

        self.assertEqual(self.session.cells[1]["outputs"][0]["data"], {"text/plain": "2"})
        reported = self._cell_outputs_events()
        self.assertEqual([(e["index"], e["execution_count"]) for e in reported], [(1, 1)])
        self.assertEqual(reported[0]["outputs"][0]["data"], {"text/plain": "2"})

        # Re-running the display cell drops the old output; late updates are ignored
        self.session._running_msgs["m3"] = {"index": 1, "code_hash": "h", "start_time": 0.0}
        self._iopub("m3", "status", execution_state="busy")
        self._iopub("m3", "execute_input", execution_count=2)
        self.events.clear()
        self._display("m2", "update_display_data", "d1", {"text/plain": "3"})
        self.assertEqual(self.session.cells[1]["outputs"], [])
        self.assertEqual(self._cell_outputs_events(), [])

        self._display("m3", "display_data", "d2", {"text/plain": "4"})
        self.assertEqual(list(self.session._display_outputs), ["d2"])

    def test_defensive_validation_rejects_malformed_inputs(self):
        self.assertFalse(self.session.cmd_render({"notebook": "[]"})["ok"])
        self.assertFalse(self.session.cmd_sync({"cells": "not-a-list"})["ok"])
        self.assertFalse(self.session.cmd_execute({"index": -1, "code": "1"})["ok"])

    def test_theme_reaches_page_events_and_export(self):
        self.session.cmd_render({"cells": [{"cell_type": "code", "source": "x = 1"}]})
        sse = self.session.add_sse_client()
        palette = {"mode": "dark", "colors": {"bg": "#1e2127", "k": "#c678dd"}}
        self.assertTrue(self.session.dispatch({"type": "theme", **palette})["ok"])
        event, data = _drain(sse)[-1]
        self.assertEqual(event, "theme")
        self.assertIn("--bg:#1e2127", data)
        _, body, _ = self._req("GET", f"/?token={self.token}")
        self.assertIn(b'<style id="theme">:root{color-scheme:dark;--bg:#1e2127', body)
        _, export, _ = self._req("GET", f"/export?token={self.token}")
        self.assertIn(b"--hl-k:#c678dd", export)

        self.session.dispatch({"type": "theme", "mode": "auto"})
        self.assertEqual(_drain(sse)[-1], ("theme", ":root{}"))
        _, body, _ = self._req("GET", f"/?token={self.token}")
        self.assertIn(b'<style id="theme"></style>', body)


class TestLiveOutputs(unittest.TestCase):
    """cell_outputs reach Neovim while a cell runs, at most one per cell per interval."""

    def setUp(self):
        # Outputs are mutated in place, so keep each event as it was sent.
        self.events: list[dict] = []
        self.session = server.NotebookSession(
            emit_fn=lambda e: self.events.append(copy.deepcopy(e))
        )
        self.now = 0.0
        self.session._clock = lambda: self.now
        self.session.cmd_render(
            {"cells": [{"cell_type": "code", "source": "a"}, {"cell_type": "code", "source": "b"}]}
        )

    def tearDown(self):
        self.session.close()

    def _iopub(self, parent: str, msg_type: str, **content):
        self.session._handle_iopub_msg(
            {"parent_header": {"msg_id": parent}, "msg_type": msg_type, "content": content}
        )

    def _start(self, parent: str, idx: int, ec: int):
        self.session._running_msgs[parent] = {"index": idx, "code_hash": "h", "start_time": 0.0}
        self._iopub(parent, "status", execution_state="busy")
        self._iopub(parent, "execute_input", execution_count=ec)

    def _print(self, parent: str, text: str):
        self._iopub(parent, "stream", name="stdout", text=text)

    def _update(self, parent: str, display_id: str, data: dict):
        transient = {"display_id": display_id}
        self._iopub(parent, "update_display_data", data=data, metadata={}, transient=transient)

    def _tick(self, seconds: float):
        self.now += seconds
        self.session._flush_live_outputs()

    def test_duration_leaves_out_the_time_queued_behind_another_cell(self):
        queued_at = time.monotonic() - 5.0
        self.session._running_msgs["p"] = {"index": 0, "code_hash": "h", "start_time": queued_at}
        self._iopub("p", "status", execution_state="busy")
        self._iopub("p", "execute_input", execution_count=1)
        self._iopub("p", "status", execution_state="idle")
        self.assertLess(self.session.cells[0]["duration_ms"], 1000)

    def test_stream_stores_what_a_terminal_shows(self):
        self._start("m1", 0, 1)
        for i in range(2000):
            self._print("m1", f"\r{i:5d}/2000")
        self._print("m1", " done\n")
        self.assertEqual(self.session.cells[0]["outputs"][0]["text"], " 1999/2000 done\n")

        raw = "a\r\nloading 10%\rloading 100%\nab\bc 1\r 2\nlast\rpar"
        shown = "a\nloading 100%\n 2 1\npart\rpar"
        for cut in range(len(raw) + 1):
            for cut2 in range(cut, len(raw) + 1):
                text = ""
                for chunk in (raw[:cut], raw[cut:cut2], raw[cut2:]):
                    text = server._append_stream(text, chunk)
                self.assertEqual(text, shown, (cut, cut2))
        self.assertEqual(server._append_stream("x\n", "y\tz"), "x\ny\tz")
        colored = "".join(f"\r\x1b[32m{p:3d}%\x1b[0m" for p in range(0, 101, 10))
        self.assertEqual(server._append_stream("", colored + "\n"), "\x1b[32m100%\x1b[0m\n")
        self.assertEqual(
            server._append_stream("", "\x1b[1mlong frame\x1b[0m\r\x1b[1mshort\x1b[0m\n"),
            "\x1b[1mshort\x1b[0m\n",
        )
        # the preview still shows the frame being written
        self.assertEqual(render.apply_carriage_returns(shown).split("\n")[-1], "par")

    def test_stream_settles_by_cell_as_neovim_replays_it(self):
        bar = "".join(
            f"\r{i % 100:3d}%|{'█' * (i % 100 // 10 + 1)}{' ' * (9 - i % 100 // 10)}| {i:4d}/2000"
            for i in range(1, 2001)
        )
        # chunks and the lines tests/output_spec.lua expects Neovim to show for them
        cases = [
            (["\r  0%|  | 0/2\r 50%|# | 1/2", "\r100%|##| 2/2\n"], ["100%|##| 2/2"]),
            (["abcdef\rXY\nab\bc\n"], ["XYcdef", "ac"]),
            (
                ["日本語\rab\n日本語\ra\n日本\bx\nab\b\b日\na日b\rxy\n"],
                ["ab本語", "a 本語", "日 x", "日", "xy b"],
            ),
            (
                [bar + "\n" + bar + "\rdone\n"],
                ["  0%|█         | 2000/2000", "done|█         | 2000/2000"],
            ),
            (["loading 12345\rok\nreading\r\rab\néx\rcd\n"], ["okading 12345", "abading", "cd"]),
            (["日本語テキスト\r", "ab\n", "日本\b\bX\n"], ["ab本語テキスト", "日X"]),
            (["日本\b", "\bX", "\n"], ["日X"]),
        ]
        for chunks, shown in cases:
            text = ""
            for chunk in chunks:
                text = server._append_stream(text, chunk)
            lines = [line.rstrip() for line in text.split("\n")[:-1]]
            self.assertEqual(lines, shown, chunks)

    def test_preview_renders_a_burst_once_and_ends_on_the_final_state(self):
        sse = self.session.add_sse_client()
        with mock.patch.object(
            server.render, "render_cell_html", wraps=server.render.render_cell_html
        ) as renders:
            self._start("m1", 0, 1)
            for i in range(300):
                self._iopub("m1", "display_data", data={"text/html": f"<p>{i}</p>"}, metadata={})
            self.session._flush_preview()
            self._tick(server.LIVE_OUTPUTS_INTERVAL)
            self.session._flush_preview()
            self._iopub("m1", "status", execution_state="idle")
            self.session._flush_preview()
        self.assertLessEqual(renders.call_count, 3)
        self.assertEqual(self.session._preview_due, {})
        cells = [json.loads(data) for event, data in _drain(sse) if event == "cell"]
        self.assertIn("<p>299</p>", cells[-1]["html"])

    def test_aborted_request_leaves_the_cell_as_it_was(self):
        session = self.session
        session._ensure_kernel = lambda: None
        session._kc = mock.Mock()
        session._kc.execute.side_effect = ["m1", "m2"]
        session.cmd_execute({"index": 1, "code": "y = 1"})
        self._iopub("m1", "status", execution_state="busy")
        self._iopub("m1", "execute_input", execution_count=1)
        self._print("m1", "old\n")
        self._iopub("m1", "status", execution_state="idle")
        ran = copy.deepcopy(session.cells[1])
        state = dict(session.exec_state[1])
        self.assertNotIn(1, session.stale_map)

        # queued behind a cell that fails: the kernel aborts it
        session.cmd_execute({"index": 1, "code": "y = 2"})
        self.assertEqual(session.cells[1]["outputs"], ran["outputs"])
        self._iopub("m2", "status", execution_state="busy")
        self._iopub("m2", "status", execution_state="idle")

        cell = session.cells[1]
        for key in ("execution_count", "outputs", "has_error", "duration_ms"):
            self.assertEqual(cell[key], ran[key], key)
        self.assertEqual(session.exec_state[1], state)
        self.assertIn(1, session.stale_map)
        status = [e for e in self.events if e.get("type") == "cell_status" and e["index"] == 1]
        self.assertEqual((status[-1]["status"], status[-1].get("aborted")), ("idle", True))
        self.assertNotIn("aborted", [s for s in status if s["status"] == "idle"][0])
        self.assertEqual(self._reported(1)[-1]["outputs"], ran["outputs"])

    def _reported(self, idx: int | None = None) -> list[dict]:
        return [
            e
            for e in self.events
            if e.get("type") == "cell_outputs" and (idx is None or e["index"] == idx)
        ]

    def test_stream_chunks_within_an_interval_make_one_event(self):
        interval = server.LIVE_OUTPUTS_INTERVAL
        self._start("m1", 0, 1)
        for i in range(5):
            self._print("m1", f"{i}\n")
            self._tick(interval / 10)
        self.assertEqual(self._reported(), [])

        self._tick(interval * 0.6)
        reported = self._reported()
        self.assertEqual(len(reported), 1)
        self.assertEqual(reported[0]["execution_count"], 1)
        self.assertEqual(reported[0]["outputs"][0]["text"], "0\n1\n2\n3\n4\n")

        self._tick(interval * 2)
        self.assertEqual(len(self._reported()), 1, "nothing changed, nothing sent")
        self._print("m1", "5\n")
        self._tick(interval * 0.6)
        self.assertEqual(len(self._reported()), 1)
        self._tick(interval * 0.6)
        self.assertEqual(self._reported()[-1]["outputs"][0]["text"], "0\n1\n2\n3\n4\n5\n")

    def test_idle_event_carries_full_outputs_and_ends_the_cell(self):
        self._start("m1", 0, 3)
        self._print("m1", "partial\n")
        self._tick(server.LIVE_OUTPUTS_INTERVAL)
        self._iopub("m1", "display_data", data={"text/plain": "shown"}, metadata={})
        self._iopub("m1", "error", ename="ValueError", evalue="bad", traceback=["tb"])
        self._iopub("m1", "status", execution_state="idle")

        reported = self._reported()
        self.assertEqual(len(reported), 2)
        self.assertEqual([o["output_type"] for o in reported[0]["outputs"]], ["stream"])
        final = reported[-1]
        self.assertEqual(final["execution_count"], 3)
        self.assertEqual(final["outputs"], self.session.cells[0]["outputs"])
        self.assertEqual(
            [o["output_type"] for o in final["outputs"]], ["stream", "display_data", "error"]
        )
        idle_at = self.events.index(final)
        self.assertEqual(self.events[idle_at + 1]["type"], "cell_status")

        self._tick(10)
        self.assertEqual(len(self._reported()), 2)

    def test_quick_cell_reports_once(self):
        self._start("m1", 0, 1)
        self._print("m1", "hi\n")
        self._iopub("m1", "status", execution_state="idle")
        self._tick(10)
        self.assertEqual(
            [(e["index"], e["outputs"][0]["text"]) for e in self._reported()], [(0, "hi\n")]
        )

    def test_clear_output_is_reported(self):
        self._start("m1", 0, 1)
        self._print("m1", "old\n")
        self._tick(server.LIVE_OUTPUTS_INTERVAL)
        self._iopub("m1", "clear_output", wait=False)
        self._tick(server.LIVE_OUTPUTS_INTERVAL)
        self.assertEqual(self._reported()[-1]["outputs"], [])

        self._iopub("m1", "clear_output", wait=True)
        self._print("m1", "new\n")
        self._tick(server.LIVE_OUTPUTS_INTERVAL)
        self.assertEqual(self._reported()[-1]["outputs"][0]["text"], "new\n")

    def test_update_display_burst_coalesces(self):
        interval = server.LIVE_OUTPUTS_INTERVAL
        self._start("m1", 0, 1)
        shown = {"data": {"text/plain": "0"}, "metadata": {}, "transient": {"display_id": "d1"}}
        self._iopub("m1", "display_data", **shown)
        for i in range(1, 41):
            self._update("m1", "d1", {"text/plain": str(i)})
            self._tick(interval / 32)
        reported = self._reported()
        self.assertEqual(len(reported), 1)
        self.assertIn(reported[0]["outputs"][0]["data"]["text/plain"], ("32", "33"))
        self._iopub("m1", "status", execution_state="idle")
        self.assertEqual(len(self._reported()), 2)
        self.assertEqual(self._reported()[-1]["outputs"][0]["data"], {"text/plain": "40"})

        # Cell 1 updating cell 0's handle: cell 0 never goes idle, so its last report is final
        self.events.clear()
        self._start("m2", 1, 2)
        for i in range(41, 81):
            self._update("m2", "d1", {"text/plain": str(i)})
            self._tick(interval / 4)
        self._iopub("m2", "status", execution_state="idle")
        to_cell0 = self._reported(0)
        self.assertLessEqual(len(to_cell0), 40 // 4 + 1)
        self.assertEqual(to_cell0[-1]["execution_count"], 1)
        self.assertEqual(to_cell0[-1]["outputs"][0]["data"], {"text/plain": "80"})
        order = [e["index"] for e in self._reported()]
        self.assertEqual(order[-2:], [0, 1], "cell 0's last report comes before cell 1's final")
        self._tick(10)
        self.assertEqual(len(self._reported(0)), len(to_cell0))

    def test_interleaved_cells_report_separately_and_stop_at_idle(self):
        interval = server.LIVE_OUTPUTS_INTERVAL
        self._start("m1", 0, 1)
        self._start("m2", 1, 2)
        for i in range(4):
            self._print("m1", f"a{i}\n")
            self._print("m2", f"b{i}\n")
            self._tick(interval * 0.3)
        self.assertEqual([e["index"] for e in self._reported()], [0, 1])

        self._print("m1", "a-last\n")
        self._iopub("m1", "status", execution_state="idle")
        final_at = len(self.events)
        for i in range(4, 8):
            self._print("m2", f"b{i}\n")
            self._tick(interval * 0.7)
        self._iopub("m2", "status", execution_state="idle")
        self._tick(10)

        cell0, cell1 = self._reported(0), self._reported(1)
        self.assertEqual(len(cell0), 2)
        self.assertEqual(cell0[-1]["outputs"][0]["text"], "a0\na1\na2\na3\na-last\n")
        self.assertEqual(cell1[-1]["outputs"][0]["text"], "".join(f"b{i}\n" for i in range(8)))
        self.assertGreater(len(cell1), 2)
        later = [e for e in self.events[final_at:] if e.get("type") == "cell_outputs"]
        self.assertEqual({e["index"] for e in later}, {1})

    def test_pending_report_follows_a_cell_moved_by_sync(self):
        self._start("m1", 0, 1)
        self._print("m1", "x\n")
        self.session.cmd_sync(
            {
                "cells": [
                    {"cell_type": "code", "source": "new"},
                    {"cell_type": "code", "source": "a"},
                    {"cell_type": "code", "source": "b"},
                ]
            }
        )
        self._tick(server.LIVE_OUTPUTS_INTERVAL)
        reported = [(e["index"], e["outputs"][0]["text"]) for e in self._reported()]
        self.assertEqual(reported, [(1, "x\n")])

    def test_restart_mid_run_reports_the_outputs_so_far(self):
        self._start("m1", 0, 1)
        self._print("m1", "a\n")
        self._tick(server.LIVE_OUTPUTS_INTERVAL)
        self._print("m1", "b\n")
        with mock.patch.object(self.session, "_ensure_kernel"):
            self.session.cmd_restart({})
        self._tick(10)
        reported = self._reported(0)
        self.assertEqual(len(reported), 2)
        self.assertEqual(reported[-1]["outputs"], self.session.cells[0]["outputs"])
        self.assertEqual(reported[-1]["outputs"][0]["text"], "a\nb\n")

    def test_restart_marks_cut_and_queued_runs_aborted_and_starts_a_kernel(self):
        self._start("m1", 0, 2)
        self._print("m1", "slow 1\n")
        self.session._running_msgs["m2"] = {"index": 1, "code_hash": "h", "start_time": 0.0}
        with mock.patch.object(self.session, "_ensure_kernel") as ensure:
            reply = self.session.cmd_restart({})
        ensure.assert_called_once_with()
        self.assertEqual(reply, {"ok": True, "stopped": [0, 1], "started": True})
        cut = self._reported(0)[-1]
        self.assertIsNone(cut["execution_count"])
        self.assertEqual(cut["outputs"][0]["text"], "slow 1\n")
        statuses = [e for e in self.events if e.get("type") == "cells_status"][-1]["cells"]
        self.assertEqual([s.get("aborted") for s in statuses], [True, True])
        self.assertEqual([s["execution_count"] for s in statuses], [None, None])

    def test_interrupt_outside_the_cells_code_leaves_it_not_run(self):
        self.session._km = mock.Mock()
        self._start("m1", 0, 1)
        self.session.cmd_interrupt({})
        self._iopub("m1", "status", execution_state="idle")
        status = [e for e in self.events if e.get("type") == "cell_status"][-1]
        self.assertEqual((status["execution_count"], status.get("aborted")), (None, True))
        self.assertNotIn(0, self.session.exec_state)
        self.assertNotIn(1, self.session.exec_count_to_cell)
        self.session._km = None

    def test_interrupted_cell_with_a_keyboard_interrupt_error_keeps_its_count(self):
        self.session._km = mock.Mock()
        self._start("m1", 0, 1)
        self.session.cmd_interrupt({})
        self._iopub("m1", "error", ename="KeyboardInterrupt", evalue="", traceback=[])
        self._iopub("m1", "status", execution_state="idle")
        status = [e for e in self.events if e.get("type") == "cell_status"][-1]
        self.assertEqual((status["execution_count"], status["has_error"]), (1, True))
        self.assertNotIn("aborted", status)
        self.session._km = None

    def test_restart_says_when_the_new_kernel_does_not_start(self):
        with mock.patch.object(self.session, "_ensure_kernel", side_effect=RuntimeError("no kernel")):
            reply = self.session.cmd_restart({})
        self.assertEqual(reply, {"ok": True, "stopped": [], "started": False, "error": "no kernel"})

    def test_a_stopped_kernels_loop_leaves_the_next_kernel_alone(self):
        old_km, new_km = mock.Mock(), mock.Mock()
        self.session._km, self.session._kc = new_km, mock.Mock()
        self.session._handle_kernel_death(old_km)
        self.assertIs(self.session._km, new_km)
        new_km.shutdown_kernel.assert_not_called()

    def test_kernel_death_reports_a_pending_handle_update_in_a_finished_cell(self):
        shown = {"data": {"text/plain": "0"}, "metadata": {}, "transient": {"display_id": "d1"}}
        self._start("m1", 0, 1)
        self._iopub("m1", "display_data", **shown)
        self._iopub("m1", "status", execution_state="idle")
        self._start("m2", 1, 2)
        self._print("m2", "working\n")
        self._update("m2", "d1", {"text/plain": "1"})
        self.session._handle_kernel_death()
        self._tick(10)

        self.assertEqual(self._reported(0)[-1]["outputs"][0]["data"], {"text/plain": "1"})
        dying = self._reported(1)
        self.assertEqual(len(dying), 1, "the running cell gets only its KernelDied report")
        self.assertEqual([o["output_type"] for o in dying[0]["outputs"]], ["stream", "error"])

    def test_large_outputs_are_reported_less_often(self):
        interval = server.LIVE_OUTPUTS_INTERVAL
        self._start("m1", 0, 1)
        self._print("m1", "x" * (server.LIVE_OUTPUTS_CHARS_PER_SECOND // 2) + "\n")
        self._tick(interval)
        self.assertEqual(len(self._reported()), 1)

        # Each report now resends half a second's worth, so the next one waits that long
        self._print("m1", "y\n")
        self._tick(interval * 4)
        self.assertEqual(len(self._reported()), 1)
        self._tick(interval * 2)
        self.assertEqual(len(self._reported()), 2)

        self._print("m1", "z\n")
        self._iopub("m1", "status", execution_state="idle")
        reported = self._reported()
        self.assertEqual(len(reported), 3)
        self.assertEqual(reported[-1]["outputs"], self.session.cells[0]["outputs"])
        self.assertTrue(reported[-1]["outputs"][0]["text"].endswith("x\ny\nz\n"))


class TestExecuteReply(unittest.TestCase):
    """The kernel's execute_reply says whether a finished request ran."""

    def setUp(self):
        self.events: list[dict] = []
        self.session = server.NotebookSession(emit_fn=lambda e: self.events.append(copy.deepcopy(e)))
        old = {"output_type": "stream", "name": "stdout", "text": "old\n"}
        self.session.cmd_render(
            {"cells": [{"cell_type": "code", "source": "x = 1", "execution_count": 7, "outputs": [old]}]}
        )
        self.replies: list[dict] = []
        self.kc = mock.Mock()
        self.kc.get_shell_msg.side_effect = self._shell_msg
        self.session._kc = self.kc

    def tearDown(self):
        self.session._kc = None
        self.session.close()

    def _shell_msg(self, timeout: float) -> dict:
        self.assertEqual(timeout, 0)
        if not self.replies:
            raise queue.Empty
        return self.replies.pop(0)

    def _reply(self, parent: str, status: str, **content):
        content["status"] = status
        self.replies.append(
            {"msg_type": "execute_reply", "parent_header": {"msg_id": parent}, "content": content}
        )

    def _run(self, parent: str, *msgs: tuple[str, dict], interrupted: bool = False) -> dict:
        self.session._running_msgs[parent] = {
            "index": 0, "code_hash": "h", "start_time": 0.0, "interrupted": interrupted,
        }
        busy, idle = ("status", {"execution_state": "busy"}), ("status", {"execution_state": "idle"})
        for msg_type, content in (busy, *msgs, idle):
            msg = {"parent_header": {"msg_id": parent}, "msg_type": msg_type, "content": content}
            self.session._await_execute_reply(self.kc, msg)
            self.session._handle_iopub_msg(msg)
        return [e for e in self.events if e.get("type") == "cell_status"][-1]

    def test_silent_cell_on_a_kernel_without_execute_input_ran(self):
        self.replies.append({"msg_type": "kernel_info_reply", "parent_header": {}, "content": {}})
        self._reply("p", "ok", execution_count=3)
        status = self._run("p")
        self.assertNotIn("aborted", status)
        self.assertEqual(status["execution_count"], 3)
        self.assertEqual(self.session.cells[0]["outputs"], [])
        self.assertEqual(self.session.exec_state[0]["execution_count"], 3)

    def test_cell_that_catches_the_interrupt_ran(self):
        self._reply("p", "ok", execution_count=8)
        caught = ("stream", {"name": "stdout", "text": "caught\n"})
        status = self._run("p", ("execute_input", {"execution_count": 8}), caught, interrupted=True)
        self.assertNotIn("aborted", status)
        self.assertEqual((status["execution_count"], status["has_error"]), (8, False))

    def test_aborted_reply_leaves_the_cell_as_it_was(self):
        self._reply("p", "aborted")
        status = self._run("p")
        self.assertTrue(status["aborted"])
        self.assertEqual(status["execution_count"], 7)
        self.assertEqual(self.session.cells[0]["outputs"][0]["text"], "old\n")

    def test_reply_to_a_queued_run_is_kept_for_its_own_idle(self):
        self.session._running_msgs["q"] = {"index": 0, "code_hash": "h", "start_time": 0.0}
        self._reply("p", "error", execution_count=8)
        self._reply("q", "aborted")
        failed = self._run("p", ("execute_input", {"execution_count": 8}))
        self.assertTrue(failed["has_error"])
        self.assertEqual(self.session._running_msgs["q"]["reply"], {"status": "aborted"})

    def test_without_a_reply_an_interrupted_run_with_no_error_did_not_run(self):
        with mock.patch.object(server, "EXECUTE_REPLY_WAIT", 0.05):
            status = self._run("p", ("execute_input", {"execution_count": 8}), interrupted=True)
        self.assertTrue(status["aborted"])
        self.assertIsNone(status["execution_count"])


class TestInputRequest(unittest.TestCase):
    """input() reaches Neovim and the preview; the first answer goes to the kernel."""

    def setUp(self):
        self.events: list[dict] = []
        self.session = server.NotebookSession(emit_fn=self.events.append)
        self.session.cmd_render({"cells": [{"cell_type": "code", "source": "input()"}]})
        self.session._kc = mock.Mock()
        self.events.clear()
        self.sse = self.session.add_sse_client()

    def tearDown(self):
        self.session._kc = None
        self.session.close()

    def _ask(self, request: str, parent: str = "run-1", password: bool = False):
        self.session._handle_stdin_msg(
            {
                "msg_type": "input_request",
                "header": {"msg_id": request},
                "parent_header": {"msg_id": parent},
                "content": {"prompt": "name? ", "password": password},
            }
        )

    def _sse(self, event: str) -> list[dict]:
        return [json.loads(data) for name, data in _drain(self.sse) if name == event]

    def test_request_reaches_neovim_and_the_preview(self):
        self._ask("req-1", password=True)
        expected = {"request": "req-1", "prompt": "name? ", "password": True}
        self.assertEqual([{"type": "input_request", **expected}], self.events)
        self.assertEqual([expected], self._sse("stdin"))

    def test_first_answer_wins_and_closes_both_prompts(self):
        self._ask("req-1")
        _drain(self.sse)
        self.assertTrue(self.session.cmd_input({"value": "Ada", "request": "req-1"})["ok"])
        late = self.session.handle_browser_action(
            {"action": "stdin", "value": "Bob", "request": "req-1"}
        )
        self.assertFalse(late["ok"])
        self.session._kc.input.assert_called_once_with("Ada")
        self.assertIn({"type": "input_done", "request": "req-1"}, self.events)
        self.assertEqual([{"request": "req-1", "done": True}], self._sse("stdin"))

    def test_answer_meant_for_an_earlier_request_is_dropped(self):
        self._ask("req-1")
        self.assertTrue(
            self.session.handle_browser_action({"action": "stdin", "value": "Ada", "request": "req-1"})["ok"]
        )
        self._ask("req-2")
        self.assertFalse(self.session.cmd_input({"value": "late", "request": "req-1"})["ok"])
        # a late preview answer could otherwise become a getpass password
        late = self.session.handle_browser_action({"action": "stdin", "value": "late"})
        self.assertFalse(late["ok"])
        self.assertTrue(self.session.cmd_input({"value": "Bob", "request": "req-2"})["ok"])
        self.assertEqual([mock.call("Ada"), mock.call("Bob")], self.session._kc.input.call_args_list)

    def test_canceled_prompt_answers_empty(self):
        self._ask("req-1")
        self.assertTrue(self.session.cmd_input({"value": None, "request": "req-1"})["ok"])
        self.session._kc.input.assert_called_once_with("")

    def test_interrupted_cell_closes_its_open_prompt(self):
        self.session._running_msgs["run-1"] = {"index": 0, "code_hash": "h", "start_time": 0.0}
        self._ask("req-1")
        _drain(self.sse)
        for state in ("busy", "idle"):
            self.session._handle_iopub_msg(
                {
                    "parent_header": {"msg_id": "run-1"},
                    "msg_type": "status",
                    "content": {"execution_state": state},
                }
            )
        self.assertIn({"type": "input_done", "request": "req-1"}, self.events)
        self.assertEqual([{"request": "req-1", "done": True}], self._sse("stdin"))
        self.assertFalse(self.session.cmd_input({"value": "x", "request": "req-1"})["ok"])
        self.session._kc.input.assert_not_called()

    def test_preview_opened_after_the_request_still_gets_it(self):
        httpd = server.start_http_server(self.session)
        self.addCleanup(httpd.server_close)
        self.addCleanup(httpd.shutdown)
        self._ask("req-1")
        conn = http.client.HTTPConnection("127.0.0.1", self.session.port, timeout=5)
        self.addCleanup(conn.close)
        conn.request("GET", f"/events?token={self.session.token}")
        resp = conn.getresponse()
        previous = ""
        while previous != "event: stdin\n":
            previous = resp.readline().decode("utf-8")
            self.assertTrue(previous, "stream ended without a stdin event")
        data = json.loads(resp.readline().decode("utf-8").removeprefix("data: "))
        self.assertEqual({"request": "req-1", "prompt": "name? ", "password": False}, data)


class TestStdioProtocol(unittest.TestCase):
    def _spawn(self, *args: str):
        server_py = os.path.join(
            os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "server.py"
        )
        return subprocess.Popen(
            [sys.executable, "-u", server_py, *args],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )

    @staticmethod
    def _free_port() -> int:
        with socket.socket() as sock:
            sock.bind(("127.0.0.1", 0))
            return sock.getsockname()[1]

    def test_fixed_port_binds_and_keeps_host_check(self):
        port = self._free_port()
        proc = self._spawn("--port", str(port))
        try:
            assert proc.stdout
            ready = json.loads(proc.stdout.readline())
            self.assertEqual(ready["type"], "ready")
            self.assertEqual(ready["port"], port)
            self.assertTrue(ready["url"].startswith(f"http://127.0.0.1:{port}/?token="))
            conn = http.client.HTTPConnection("127.0.0.1", port, timeout=5)
            conn.request("GET", f"/?token={ready['token']}", headers={"Host": f"evil:{port}"})
            self.assertEqual(conn.getresponse().status, 403)
            conn.close()
        finally:
            proc.terminate()
            proc.communicate(timeout=10)

    def test_fixed_port_in_use_reports_fatal_and_exits(self):
        with socket.socket() as holder:
            holder.bind(("127.0.0.1", 0))
            holder.listen()
            port = holder.getsockname()[1]
            proc = self._spawn("--port", str(port))
            out, _ = proc.communicate(timeout=10)
        self.assertEqual(proc.returncode, 2)
        msg = json.loads(out.splitlines()[0])
        self.assertEqual(msg["type"], "fatal")
        self.assertIn(f"port {port} is already in use", msg["error"])

    def test_fixed_port_waits_for_the_previous_server_to_release_it(self):
        holder = socket.socket()
        holder.bind(("127.0.0.1", 0))
        holder.listen()
        port = holder.getsockname()[1]
        release = threading.Timer(0.4, holder.close)
        release.start()
        proc = self._spawn("--port", str(port))
        try:
            assert proc.stdout
            ready = json.loads(proc.stdout.readline())
            self.assertEqual(ready["type"], "ready")
            self.assertEqual(ready["port"], port)
        finally:
            release.cancel()
            holder.close()
            proc.terminate()
            proc.communicate(timeout=10)

    def test_stdio_ready_sync_dag_query_and_clean_eof_exit(self):
        proc = self._spawn()
        assert proc.stdin and proc.stdout
        ready = json.loads(proc.stdout.readline())
        self.assertEqual(ready["type"], "ready")
        self.assertIsInstance(ready["port"], int)
        self.assertTrue(ready["token"])

        nb = {
            "nbformat": 4,
            "nbformat_minor": 5,
            "metadata": {},
            "cells": [
                {"cell_type": "code", "source": "x = 1", "execution_count": 1, "outputs": []},
                {"cell_type": "code", "source": "y = x + 1", "execution_count": 2, "outputs": []},
            ],
        }
        proc.stdin.write(json.dumps({"id": 1, "type": "render", "notebook": json.dumps(nb)}) + "\n")
        proc.stdin.flush()

        def read_until_response(req_id: int):
            events = []
            while True:
                line = proc.stdout.readline()
                self.assertTrue(line, "unexpected EOF from server")
                msg = json.loads(line)
                if msg.get("type") == "response" and msg.get("id") == req_id:
                    return msg, events
                events.append(msg)

        resp1, ev1 = read_until_response(1)
        self.assertTrue(resp1["ok"])
        self.assertTrue(any(e["type"] == "dag_status" for e in ev1))

        proc.stdin.write(
            json.dumps(
                {
                    "id": 2,
                    "type": "sync",
                    "cells": [
                        {"cell_type": "code", "source": "x = 99"},
                        {"cell_type": "code", "source": "y = x + 1"},
                    ],
                }
            )
            + "\n"
        )
        proc.stdin.flush()
        resp2, ev2 = read_until_response(2)
        self.assertTrue(resp2["ok"])
        dag_ev = [e for e in ev2 if e["type"] == "dag_status"][-1]
        self.assertIn("0", dag_ev["stale"])
        self.assertIn("1", dag_ev["stale"])

        proc.stdin.write(
            json.dumps({"id": 3, "type": "dag_query", "kind": "affected", "index": 0}) + "\n"
        )
        proc.stdin.flush()
        resp3, _ = read_until_response(3)
        self.assertEqual(resp3["indices"], [0, 1])

        proc.stdin.close()
        self.assertEqual(proc.wait(timeout=5), 0)
        proc.stdout.close()
        proc.stderr.close()

    def test_sigterm_exits_cleanly_without_deadlock(self):
        proc = self._spawn()
        assert proc.stdin and proc.stdout
        ready = json.loads(proc.stdout.readline())
        self.assertEqual(ready["type"], "ready")

        proc.send_signal(signal.SIGTERM)
        rc = proc.wait(timeout=5)
        self.assertEqual(rc, 0)
        proc.stdin.close()
        proc.stdout.close()
        proc.stderr.close()


class TestMalformedInput(unittest.TestCase):
    def setUp(self):
        self.events: list[dict] = []
        self.session = server.NotebookSession(emit_fn=self.events.append)

    def tearDown(self):
        self.session.close()

    def test_non_string_command_type_is_an_unknown_command(self):
        for cmd in (["render"], {"a": 1}):
            resp = self.session.dispatch({"type": cmd})
            self.assertFalse(resp["ok"])
            self.assertIn("unknown command", resp["error"])

    def test_infinite_numbers_in_browser_actions_are_rejected(self):
        self.assertIsNone(server._safe_int(float("inf")))
        jump = {"action": "jump", "kind": "cell", "line": float("inf")}
        self.assertTrue(self.session.handle_browser_action(jump)["ok"])
        scroll = {"action": "scroll", "index": float("inf"), "line": 0, "ratio": 0.5}
        resp = self.session.handle_browser_action(scroll)
        self.assertEqual(resp, {"ok": False, "error": "invalid line position"})

    def test_execute_rejects_an_index_far_past_the_cells(self):
        self.session.cmd_render({"cells": [{"cell_type": "code", "source": "a"}]})
        self.session._ensure_kernel = lambda: None
        resp = self.session.dispatch({"type": "execute", "index": 200_000, "code": "1"})
        self.assertFalse(resp["ok"])
        self.assertEqual(len(self.session.cells), 1)

    def test_stalled_connections_are_closed(self):
        with mock.patch.object(server, "HTTP_TIMEOUT", 0.3, create=True):
            httpd = server.start_http_server(self.session)
        self.addCleanup(httpd.server_close)
        self.addCleanup(httpd.shutdown)
        port = self.session.port
        partial_post = (
            f"POST /action?token={self.session.token} HTTP/1.1\r\n"
            f"Host: 127.0.0.1:{port}\r\nOrigin: http://127.0.0.1:{port}\r\n"
            "Content-Length: 100\r\n\r\n{"
        )
        for request in (b"", partial_post.encode()):
            with socket.create_connection(("127.0.0.1", port), timeout=3) as sock:
                sock.sendall(request)
                while sock.recv(4096):
                    pass


class _SilentKernel:
    """Stands in for both manager and client of a live kernel that never replies."""

    def __init__(self):
        self.sent: list[str] = []

    def is_alive(self):
        return True

    def execute(self, code, **_kwargs):
        self.sent.append(code)
        return f"msg-{len(self.sent)}"


class TestVariables(unittest.TestCase):
    def setUp(self):
        self.session = server.NotebookSession(emit_fn=lambda _e: None)
        self.kernel = _SilentKernel()
        self.session._km = self.session._kc = self.kernel

    def tearDown(self):
        self.session.close()

    def test_busy_kernel_is_reported_at_once(self):
        self.session._running_msgs["run"] = {"index": 0, "code_hash": "h", "start_time": 0.0}
        started = time.monotonic()
        resp = self.session.dispatch({"type": "variables"})
        self.assertLess(time.monotonic() - started, 1.0)
        self.assertFalse(resp["ok"])
        self.assertIn("busy", resp["error"])
        self.assertEqual(self.kernel.sent, [])

    def test_unanswered_request_is_an_error_not_an_empty_list(self):
        with mock.patch.object(server, "INSPECT_TIMEOUT", 0.2, create=True):
            resp = self.session.dispatch({"type": "variables"})
        self.assertFalse(resp["ok"])
        self.assertIn("did not answer", resp["error"])


if __name__ == "__main__":
    unittest.main()
