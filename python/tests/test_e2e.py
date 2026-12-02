"""Real ipykernel end-to-end test for python/server.py."""

from __future__ import annotations

import json
import os
import signal
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from unittest import mock

SERVER_PY = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "server.py")
sys.path.insert(0, os.path.dirname(SERVER_PY))

import server


def _alive(pid: int) -> bool:
    try:
        with open(f"/proc/{pid}/stat") as fh:
            state = fh.read().rsplit(")", 1)[1].split()[0]
    except FileNotFoundError:
        return False
    return state not in ("Z", "X")


def _write_hung_kernelspec(root: str, pidfile: str) -> None:
    """A kernel that records its pid and never answers kernel_info."""
    spec_dir = os.path.join(root, "kernels", "hung")
    os.makedirs(spec_dir)
    code = "import os, sys, time; open(sys.argv[1], 'w').write(str(os.getpid())); time.sleep(600)"
    spec = {"argv": [sys.executable, "-c", code, pidfile], "display_name": "hung", "language": "python"}
    with open(os.path.join(spec_dir, "kernel.json"), "w") as fh:
        json.dump(spec, fh)


def _code(source: str = "", outputs: tuple = (), count: int | None = None) -> dict:
    return {"cell_type": "code", "source": source, "execution_count": count, "outputs": list(outputs)}


def _has_ipykernel() -> bool:
    try:
        import ipykernel  # noqa: F401
        import jupyter_client  # noqa: F401
        return True
    except ImportError:
        return False


@unittest.skipUnless(
    os.environ.get("IPYNB_PEEK_RUN_E2E") == "1",
    "Set IPYNB_PEEK_RUN_E2E=1 (or run `make teste2e`) to run real ipykernel E2E tests",
)
@unittest.skipUnless(_has_ipykernel(), "jupyter_client and ipykernel are required")
class TestRealKernelE2E(unittest.TestCase):
    def setUp(self):
        self.tmpdir = tempfile.TemporaryDirectory()
        self._start_server()

    def _start_server(self):
        server_py = os.path.join(
            os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "server.py"
        )
        # Kernels a test writes into its tmpdir come first.
        jupyter_path = os.pathsep.join(filter(None, [self.tmpdir.name, os.environ.get("JUPYTER_PATH")]))
        self.proc = subprocess.Popen(
            [sys.executable, "-u", server_py],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            env=dict(os.environ, JUPYTER_PATH=jupyter_path),
        )
        self.req_id = 0
        self.events: list[dict] = []
        ready = json.loads(self.proc.stdout.readline())
        self.assertEqual(ready["type"], "ready")

    def tearDown(self):
        try:
            self._stop_server()
        finally:
            self.tmpdir.cleanup()

    def _stop_server(self):
        try:
            if self.proc.stdin and not self.proc.stdin.closed:
                self.proc.stdin.close()
            self.proc.wait(timeout=10)
        finally:
            if self.proc.poll() is None:
                self.proc.kill()
            if self.proc.stdout:
                self.proc.stdout.close()
            if self.proc.stderr:
                self.proc.stderr.close()

    def _render_cells(self, *cells: dict, kernel: str | None = None) -> None:
        kernel_name = kernel or os.environ.get("IPYNB_PEEK_E2E_KERNEL", "python3")
        nb = {
            "nbformat": 4,
            "nbformat_minor": 5,
            "metadata": {"kernelspec": {"name": kernel_name}},
            "cells": list(cells),
        }
        self.assertTrue(self._send("render", notebook=json.dumps(nb), dir=self.tmpdir.name)["ok"])

    def _send(self, cmd: str, **fields) -> dict:
        self.req_id += 1
        rid = self.req_id
        self.proc.stdin.write(json.dumps({"id": rid, "type": cmd, **fields}) + "\n")
        self.proc.stdin.flush()
        while True:
            line = self.proc.stdout.readline()
            self.assertTrue(line, "unexpected EOF waiting for response")
            msg = json.loads(line)
            if msg.get("type") == "response" and msg.get("id") == rid:
                return msg
            self.events.append(msg)

    def _wait_cell_idle(self, cell_index: int, timeout: float = 20.0) -> tuple[dict, dict | None]:
        deadline = time.monotonic() + timeout
        outputs_ev = None
        while time.monotonic() < deadline:
            line = self.proc.stdout.readline()
            self.assertTrue(line, "unexpected EOF waiting for cell completion")
            msg = json.loads(line)
            self.events.append(msg)
            if msg.get("type") == "cell_outputs" and msg.get("index") == cell_index:
                outputs_ev = msg
            if (
                msg.get("type") == "cell_status"
                and msg.get("index") == cell_index
                and msg.get("status") == "idle"
            ):
                return msg, outputs_ev
        self.fail(f"timed out waiting for cell {cell_index} to finish")

    def test_execute_stale_slices_and_silent_variables(self):
        kernel_name = os.environ.get("IPYNB_PEEK_E2E_KERNEL", "python3")
        nb_path = os.path.join(self.tmpdir.name, "e2e.ipynb")
        nb = {
            "nbformat": 4,
            "nbformat_minor": 5,
            "metadata": {"kernelspec": {"name": kernel_name}},
            "cells": [
                {"cell_type": "code", "source": "x = 10", "execution_count": None, "outputs": []},
                {
                    "cell_type": "code",
                    "source": "unrelated = 5",
                    "execution_count": None,
                    "outputs": [],
                },
                {
                    "cell_type": "code",
                    "source": "y = x * 2\nprint(y)",
                    "execution_count": None,
                    "outputs": [],
                },
            ],
        }
        resp = self._send("render", notebook=json.dumps(nb), dir=self.tmpdir.name, path=nb_path)
        self.assertTrue(resp["ok"])

        self.assertTrue(self._send("execute", index=0, code="x = 10")["ok"])
        st0, out0 = self._wait_cell_idle(0)
        self.assertFalse(st0["has_error"])
        self.assertEqual(st0["execution_count"], 1)
        self.assertIsNotNone(out0)

        self.assertTrue(self._send("execute", index=2, code="y = x * 2\nprint(y)")["ok"])
        st2, out2 = self._wait_cell_idle(2)
        self.assertFalse(st2["has_error"])
        self.assertEqual(st2["execution_count"], 2)
        assert out2 is not None
        self.assertTrue(any("20" in str(o.get("text", "")) for o in out2["outputs"]))

        # Edit cell 0 -> cells 0 and 2 stale, cell 1 fresh
        self.events.clear()
        self.assertTrue(
            self._send(
                "sync",
                cells=[
                    {"cell_type": "code", "source": "x = 99"},
                    {"cell_type": "code", "source": "unrelated = 5"},
                    {"cell_type": "code", "source": "y = x * 2\nprint(y)"},
                ],
            )["ok"]
        )
        dag_ev = [e for e in self.events if e.get("type") == "dag_status"][-1]
        self.assertIn("0", dag_ev["stale"])
        self.assertNotIn("1", dag_ev["stale"])
        self.assertIn("2", dag_ev["stale"])

        self.assertEqual(self._send("dag_query", kind="affected", index=0)["indices"], [0, 2])
        self.assertEqual(self._send("dag_query", kind="upstream", index=2)["indices"], [0, 2])

        # Undo edit -> staleness clears automatically
        self.events.clear()
        self.assertTrue(
            self._send(
                "sync",
                cells=[
                    {"cell_type": "code", "source": "x = 10"},
                    {"cell_type": "code", "source": "unrelated = 5"},
                    {"cell_type": "code", "source": "y = x * 2\nprint(y)"},
                ],
            )["ok"]
        )
        dag_ev2 = [e for e in self.events if e.get("type") == "dag_status"][-1]
        self.assertEqual(dag_ev2["stale"], {})

        # Quiet variable inspection must NOT bump execution_count
        vresp = self._send("variables")
        self.assertTrue(vresp["ok"])
        names = {v["name"] for v in vresp["variables"]}
        self.assertIn("x", names)
        self.assertIn("y", names)

        self.assertTrue(self._send("execute", index=1, code="unrelated = 5")["ok"])
        st1, _ = self._wait_cell_idle(1)
        self.assertEqual(st1["execution_count"], 3)

    def test_update_display_rewrites_output_within_and_across_cells(self):
        kernel_name = os.environ.get("IPYNB_PEEK_E2E_KERNEL", "python3")
        first = (
            "from IPython.display import Markdown, display, update_display\n"
            "h = display(Markdown(''), display_id=True)\n"
            "for text in ['Hello', 'Hello **world**']:\n"
            "    update_display(Markdown(text), display_id=h.display_id)"
        )
        second = "h.update(Markdown('from another cell'))"
        nb = {
            "nbformat": 4,
            "nbformat_minor": 5,
            "metadata": {"kernelspec": {"name": kernel_name}},
            "cells": [
                {"cell_type": "code", "source": first, "execution_count": None, "outputs": []},
                {"cell_type": "code", "source": second, "execution_count": None, "outputs": []},
            ],
        }
        self.assertTrue(self._send("render", notebook=json.dumps(nb), dir=self.tmpdir.name)["ok"])

        self.assertTrue(self._send("execute", index=0, code=first)["ok"])
        st0, out0 = self._wait_cell_idle(0)
        self.assertFalse(st0["has_error"])
        assert out0 is not None
        self.assertEqual(len(out0["outputs"]), 1)
        self.assertEqual(out0["outputs"][0]["data"]["text/markdown"], "Hello **world**")

        self.events.clear()
        self.assertTrue(self._send("execute", index=1, code=second)["ok"])
        st1, _ = self._wait_cell_idle(1)
        self.assertFalse(st1["has_error"])
        updates = [
            e for e in self.events if e.get("type") == "cell_outputs" and e.get("index") == 0
        ]
        self.assertEqual(len(updates), 1)
        self.assertEqual(updates[0]["outputs"][0]["data"]["text/markdown"], "from another cell")

    def test_running_cell_reports_outputs_while_it_runs(self):
        kernel_name = os.environ.get("IPYNB_PEEK_E2E_KERNEL", "python3")
        code = "import time\nfor i in range(20):\n    print(i, flush=True)\n    time.sleep(0.05)"
        nb = {
            "nbformat": 4,
            "nbformat_minor": 5,
            "metadata": {"kernelspec": {"name": kernel_name}},
            "cells": [{"cell_type": "code", "source": code, "execution_count": None, "outputs": []}],
        }
        self.assertTrue(self._send("render", notebook=json.dumps(nb), dir=self.tmpdir.name)["ok"])
        self.assertTrue(self._send("execute", index=0, code="pass")["ok"])
        self._wait_cell_idle(0)

        self.events.clear()
        started = time.monotonic()
        self.assertTrue(self._send("execute", index=0, code=code)["ok"])
        st, final = self._wait_cell_idle(0)
        elapsed = time.monotonic() - started
        self.assertFalse(st["has_error"])
        reports = [e for e in self.events if e.get("type") == "cell_outputs"]
        self.assertGreaterEqual(len(reports), 3)
        self.assertLessEqual(len(reports), elapsed / 0.1 + 2)
        assert final is not None
        self.assertEqual(final["outputs"][0]["text"], "".join(f"{i}\n" for i in range(20)))

    def _wait_input_request(self, timeout: float = 20.0) -> dict:
        def interrupt():
            self.proc.stdin.write(json.dumps({"id": 0, "type": "interrupt"}) + "\n")
            self.proc.stdin.flush()

        # A prompt nobody is shown never ends the cell; interrupt it rather than hang.
        watchdog = threading.Timer(timeout, interrupt)
        watchdog.start()
        try:
            msg: dict = {}
            while msg.get("type") != "input_request":
                line = self.proc.stdout.readline()
                self.assertTrue(line, "unexpected EOF waiting for an input request")
                msg = json.loads(line)
                self.events.append(msg)
                ended = msg.get("type") == "cell_status" and msg.get("status") == "idle"
                self.assertFalse(ended, "the cell ended without asking Neovim for input")
            return msg
        finally:
            watchdog.cancel()

    def test_input_and_getpass_are_answered_from_neovim(self):
        kernel_name = os.environ.get("IPYNB_PEEK_E2E_KERNEL", "python3")
        nb = {
            "nbformat": 4,
            "nbformat_minor": 5,
            "metadata": {"kernelspec": {"name": kernel_name}},
            "cells": [{"cell_type": "code", "source": "", "execution_count": None, "outputs": []}],
        }
        self.assertTrue(self._send("render", notebook=json.dumps(nb), dir=self.tmpdir.name)["ok"])
        code = 'name = input("name? ")\nprint("hi", name)'
        self.assertTrue(self._send("execute", index=0, code=code)["ok"])
        request = self._wait_input_request()
        self.assertEqual(("name? ", False), (request["prompt"], request["password"]))
        self.assertTrue(self._send("input", value="Ada", request=request["request"])["ok"])
        done, outputs = self._wait_cell_idle(0)
        self.assertFalse(done["has_error"])
        assert outputs is not None
        self.assertEqual("hi Ada\n", outputs["outputs"][0]["text"])
        self.assertIn({"type": "input_done", "request": request["request"]}, self.events)

        # A canceled prompt answers "", so the cell goes on.
        code = 'import getpass\nprint(repr(getpass.getpass("pw? ")))'
        self.assertTrue(self._send("execute", index=0, code=code)["ok"])
        request = self._wait_input_request()
        self.assertEqual(("pw? ", True), (request["prompt"], request["password"]))
        self.assertTrue(self._send("input", value="", request=request["request"])["ok"])
        done, outputs = self._wait_cell_idle(0)
        self.assertFalse(done["has_error"])
        assert outputs is not None
        self.assertEqual("''\n", outputs["outputs"][0]["text"])

    def test_progress_output_is_stored_as_shown(self):
        kernel_name = os.environ.get("IPYNB_PEEK_E2E_KERNEL", "python3")
        code = "for i in range(2000):\n    print(f'\\r{i:5d}/2000', end='', flush=True)\nprint(' done')"
        nb = {
            "nbformat": 4,
            "nbformat_minor": 5,
            "metadata": {"kernelspec": {"name": kernel_name}},
            "cells": [{"cell_type": "code", "source": code, "execution_count": None, "outputs": []}],
        }
        self.assertTrue(self._send("render", notebook=json.dumps(nb), dir=self.tmpdir.name)["ok"])
        self.assertTrue(self._send("execute", index=0, code=code)["ok"])
        _, final = self._wait_cell_idle(0)
        assert final is not None
        self.assertEqual(final["outputs"][0]["text"], " 1999/2000 done\n")

    def test_many_outputs_finish_with_the_kernel(self):
        kernel_name = os.environ.get("IPYNB_PEEK_E2E_KERNEL", "python3")
        code = "from IPython.display import HTML\nfor i in range(3000):\n    display(HTML(f'<p>{i}</p>'))"
        nb = {
            "nbformat": 4,
            "nbformat_minor": 5,
            "metadata": {"kernelspec": {"name": kernel_name}},
            "cells": [{"cell_type": "code", "source": code, "execution_count": None, "outputs": []}],
        }
        self.assertTrue(self._send("render", notebook=json.dumps(nb), dir=self.tmpdir.name)["ok"])
        self.assertTrue(self._send("execute", index=0, code=code)["ok"])
        # rendering each output's whole cell again took about a minute
        _, final = self._wait_cell_idle(0, timeout=20.0)
        assert final is not None
        self.assertEqual(len(final["outputs"]), 3000)

    def test_request_aborted_behind_an_error_leaves_its_cell_alone(self):
        kernel_name = os.environ.get("IPYNB_PEEK_E2E_KERNEL", "python3")
        nb = {
            "nbformat": 4,
            "nbformat_minor": 5,
            "metadata": {"kernelspec": {"name": kernel_name}},
            "cells": [
                {"cell_type": "code", "source": "", "execution_count": None, "outputs": []},
                {"cell_type": "code", "source": "", "execution_count": None, "outputs": []},
            ],
        }
        self.assertTrue(self._send("render", notebook=json.dumps(nb), dir=self.tmpdir.name)["ok"])
        self.assertTrue(self._send("execute", index=1, code="y = 1\nprint(y)")["ok"])
        ran, ran_outputs = self._wait_cell_idle(1)
        assert ran_outputs is not None

        self.assertTrue(self._send("execute", index=0, code="import time\ntime.sleep(0.5)\n1/0")["ok"])
        self.assertTrue(self._send("execute", index=1, code="y = 2\nprint(y)")["ok"])
        failed, _ = self._wait_cell_idle(0)
        self.assertTrue(failed["has_error"])
        aborted, outputs = self._wait_cell_idle(1)
        self.assertTrue(aborted.get("aborted"))
        self.assertEqual(aborted["execution_count"], ran["execution_count"])
        self.assertFalse(aborted["has_error"])
        assert outputs is not None
        self.assertEqual(outputs["outputs"], ran_outputs["outputs"])
        stale = self._send("dag_query", kind="deps", index=1)["stale"]
        self.assertTrue(stale)

    def test_interrupt_aborts_the_cells_queued_behind_the_running_one(self):
        old = [{"output_type": "stream", "name": "stdout", "text": "old\n"}]
        self._render_cells(_code(), _code("print(1)", old, 5), _code("print(2)", old, 6))
        self.assertTrue(self._send("execute", index=0, code="import time\ntime.sleep(3)")["ok"])
        for idx in (1, 2):
            self.assertTrue(self._send("execute", index=idx, code=f"print({idx})")["ok"])
        time.sleep(0.8)
        self.assertTrue(self._send("interrupt")["ok"])
        failed, _ = self._wait_cell_idle(0)
        self.assertTrue(failed["has_error"])
        for idx, count in ((1, 5), (2, 6)):
            aborted, outputs = self._wait_cell_idle(idx)
            self.assertTrue(aborted.get("aborted"))
            self.assertEqual(aborted["execution_count"], count)
            assert outputs is not None
            self.assertEqual(outputs["outputs"], old)

    def test_interrupt_during_the_first_start_never_reads_as_run(self):
        code = "import time\ntime.sleep(1)\nprint('ran0')"
        for attempt in range(10):
            if attempt:
                self._stop_server()
                self._start_server()
            self._render_cells(_code(code))
            self.assertTrue(self._send("execute", index=0, code=code)["ok"])
            self._send("interrupt")
            done, outputs = self._wait_cell_idle(0)
            text = "".join(o.get("text", "") for o in (outputs or {}).get("outputs", []))
            if done.get("aborted"):
                self.assertIsNone(done["execution_count"], attempt)
            elif not done["has_error"]:
                self.assertIn("ran0", text, attempt)

    def test_silent_cell_reads_as_run_on_a_kernel_without_execute_input(self):
        spec_dir = os.path.join(self.tmpdir.name, "kernels", "noinput")
        os.makedirs(spec_dir)
        code = (
            "from ipykernel.ipkernel import IPythonKernel\n"
            "from ipykernel.kernelapp import IPKernelApp\n"
            "class NoInput(IPythonKernel):\n"
            "    def _publish_execute_input(self, *args):\n"
            "        pass\n"
            "IPKernelApp.launch_instance(kernel_class=NoInput)"
        )
        spec = {"argv": [sys.executable, "-c", code, "-f", "{connection_file}"], "display_name": "noinput"}
        with open(os.path.join(spec_dir, "kernel.json"), "w") as fh:
            json.dump(spec, fh)
        old = [{"output_type": "stream", "name": "stdout", "text": "old\n"}]
        self._render_cells(_code("x = 1", old, 7), kernel="noinput")
        self.assertTrue(self._send("execute", index=0, code="x = 1")["ok"])
        done, outputs = self._wait_cell_idle(0)
        self.assertNotIn("aborted", done)
        self.assertEqual(done["execution_count"], 1)
        assert outputs is not None
        self.assertEqual(outputs["outputs"], [])

    def test_cell_that_catches_the_interrupt_reads_as_run(self):
        self._render_cells(_code())
        self.assertTrue(self._send("execute", index=0, code="1")["ok"])
        self._wait_cell_idle(0)
        code = "import time\ntry:\n    time.sleep(5)\nexcept KeyboardInterrupt:\n    print('caught')"
        self.assertTrue(self._send("execute", index=0, code=code)["ok"])
        time.sleep(0.8)
        self.assertTrue(self._send("interrupt")["ok"])
        done, outputs = self._wait_cell_idle(0)
        self.assertNotIn("aborted", done)
        self.assertEqual((done["execution_count"], done["has_error"]), (2, False))
        assert outputs is not None
        self.assertEqual(outputs["outputs"][0]["text"], "caught\n")

    def test_restart_mid_run_leaves_a_new_idle_kernel(self):
        kernel_name = os.environ.get("IPYNB_PEEK_E2E_KERNEL", "python3")
        empty = {"cell_type": "code", "source": "", "execution_count": None, "outputs": []}
        nb = {
            "nbformat": 4,
            "nbformat_minor": 5,
            "metadata": {"kernelspec": {"name": kernel_name}},
            "cells": [dict(empty), dict(empty)],
        }
        self.assertTrue(self._send("render", notebook=json.dumps(nb))["ok"])
        self.assertTrue(self._send("execute", index=0, code="import os\nprint(os.getpid())")["ok"])
        _st, outputs = self._wait_cell_idle(0)
        assert outputs is not None
        old_pid = int(outputs["outputs"][0]["text"])

        slow = "import time\nfor i in range(100):\n    print(i, flush=True)\n    time.sleep(0.1)"
        self.assertTrue(self._send("execute", index=1, code=slow)["ok"])
        time.sleep(1.0)
        self.events.clear()
        reply = self._send("restart")
        self.assertEqual((reply["ok"], reply["started"], reply["stopped"]), (True, True, [1]))
        kernel = [e for e in self.events if e.get("type") == "kernel"]
        self.assertTrue(kernel[-1]["running"])
        self.assertTrue(any(e.get("starting") for e in kernel))
        cut = [e for e in self.events if e.get("type") == "cell_outputs" and e["index"] == 1]
        self.assertIsNone(cut[-1]["execution_count"])
        statuses = [e for e in self.events if e.get("type") == "cells_status"][-1]["cells"]
        self.assertTrue(statuses[1].get("aborted"))
        self.assertFalse(_alive(old_pid))

        self.assertTrue(self._send("execute", index=0, code="import os\nprint(os.getpid())")["ok"])
        status, outputs = self._wait_cell_idle(0)
        assert outputs is not None
        self.assertNotEqual(int(outputs["outputs"][0]["text"]), old_pid)
        self.assertEqual(status["execution_count"], 1)

    def test_kernel_death_stops_its_children_and_removes_its_connection_file(self):
        kernel_name = os.environ.get("IPYNB_PEEK_E2E_KERNEL", "python3")
        empty = {"cell_type": "code", "source": "", "execution_count": None, "outputs": []}
        nb = {
            "nbformat": 4,
            "nbformat_minor": 5,
            "metadata": {"kernelspec": {"name": kernel_name}},
            "cells": [dict(empty), dict(empty)],
        }
        self.assertTrue(self._send("render", notebook=json.dumps(nb))["ok"])
        spawn = (
            "import subprocess\n"
            "from ipykernel.connect import get_connection_file\n"
            "child = subprocess.Popen(['sleep', '291'])\n"
            "print(child.pid, get_connection_file())"
        )
        self.assertTrue(self._send("execute", index=0, code=spawn)["ok"])
        _st, outputs = self._wait_cell_idle(0)
        assert outputs is not None
        pid_text, conn_file = outputs["outputs"][0]["text"].split()
        child_pid = int(pid_text)

        def kill_child():
            if _alive(child_pid):
                os.kill(child_pid, signal.SIGKILL)

        self.addCleanup(kill_child)
        self.assertTrue(os.path.exists(conn_file))

        self.assertTrue(self._send("execute", index=1, code="import os\nos._exit(1)")["ok"])
        st, _ = self._wait_cell_idle(1)
        self.assertTrue(st["has_error"])
        deadline = time.monotonic() + 5
        while (_alive(child_pid) or os.path.exists(conn_file)) and time.monotonic() < deadline:
            time.sleep(0.05)
        self.assertFalse(_alive(child_pid), "the dead kernel's child is still running")
        self.assertFalse(os.path.exists(conn_file), "the dead kernel's connection file is left")


@unittest.skipUnless(
    os.environ.get("IPYNB_PEEK_RUN_E2E") == "1",
    "Set IPYNB_PEEK_RUN_E2E=1 (or run `make teste2e`) to run real ipykernel E2E tests",
)
@unittest.skipUnless(_has_ipykernel(), "jupyter_client and ipykernel are required")
class TestKernelStartFailure(unittest.TestCase):
    def setUp(self):
        self.tmpdir = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmpdir.cleanup)
        self.pidfile = os.path.join(self.tmpdir.name, "kernel.pid")
        _write_hung_kernelspec(self.tmpdir.name, self.pidfile)
        self.addCleanup(self._kill_hung_kernel)

    def _recorded_pid(self) -> int | None:
        try:
            with open(self.pidfile) as fh:
                return int(fh.read())
        except (OSError, ValueError):
            return None

    def _kill_hung_kernel(self):
        pid = self._recorded_pid()
        if pid is not None and _alive(pid):
            os.kill(pid, signal.SIGKILL)

    def _kernel_pid(self) -> int:
        deadline = time.monotonic() + 15
        while time.monotonic() < deadline:
            pid = self._recorded_pid()
            if pid is not None:
                return pid
            time.sleep(0.05)
        self.fail("the kernel process never started")

    def _assert_stopped(self, pid: int):
        deadline = time.monotonic() + 5
        while _alive(pid) and time.monotonic() < deadline:
            time.sleep(0.05)
        self.assertFalse(_alive(pid), "the half-started kernel is still running")

    def test_kernel_that_never_gets_ready_is_shut_down(self):
        session = server.NotebookSession(emit_fn=lambda _e: None)
        self.addCleanup(session.close)
        session.kernel_name = "hung"
        session.notebook_dir = self.tmpdir.name
        with mock.patch.dict(os.environ, {"JUPYTER_PATH": self.tmpdir.name}):
            with mock.patch.object(server, "KERNEL_READY_TIMEOUT", 2, create=True):
                resp = session.dispatch({"type": "execute", "index": 0, "code": "1"})
        self.assertFalse(resp["ok"])
        self._assert_stopped(self._kernel_pid())

    def test_sigterm_while_the_kernel_starts_stops_it(self):
        proc = subprocess.Popen(
            [sys.executable, "-u", SERVER_PY],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            text=True,
            env={**os.environ, "JUPYTER_PATH": self.tmpdir.name},
        )
        self.addCleanup(proc.stdout.close)
        self.addCleanup(proc.stdin.close)
        self.assertEqual(json.loads(proc.stdout.readline())["type"], "ready")
        nb = {
            "nbformat": 4,
            "nbformat_minor": 5,
            "metadata": {"kernelspec": {"name": "hung"}},
            "cells": [{"cell_type": "code", "source": "1", "execution_count": None, "outputs": []}],
        }
        proc.stdin.write(json.dumps({"id": 1, "type": "render", "notebook": json.dumps(nb)}) + "\n")
        proc.stdin.write(json.dumps({"id": 2, "type": "execute", "index": 0, "code": "1"}) + "\n")
        proc.stdin.flush()
        pid = self._kernel_pid()
        proc.send_signal(signal.SIGTERM)
        self.assertEqual(proc.wait(timeout=10), 0)
        self._assert_stopped(pid)


if __name__ == "__main__":
    unittest.main()
