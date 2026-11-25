import json
import os
import re
import sys
import unittest

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

import render  # noqa: E402
import server  # noqa: E402


def anchors(fragment):
    """(first line, last line, tag) for every scroll-sync anchor, in document order."""
    found = []
    for m in re.finditer(r'<(\w+)[^>]*? data-l="(\d+)"(?: data-e="(\d+)")?', fragment):
        first = int(m.group(2))
        found.append((first, int(m.group(3) or first), m.group(1)))
    return found


def text(fragment):
    return re.sub(r"<[^>]+>", "", fragment)


class CodeAnchorTests(unittest.TestCase):
    def test_every_code_line_is_anchored_to_its_source_line(self):
        src = 'a = 1\n\ns = """x\ny"""\nprint(a)'
        frag = render.render_cell_html({"index": 0, "cell_type": "code", "source": src})
        self.assertEqual([a[0] for a in anchors(frag)], [1, 2, 3, 4, 5])
        code = re.search(r"<code>(.*)</code>", frag, re.S).group(1)
        for k, line in enumerate(code.split("\n")):
            # one line per span, and no highlight span left open across the break
            self.assertTrue(line.startswith(f'<span class="ln" data-l="{k + 1}">'), line)
            self.assertEqual(line.count("<span"), line.count("</span>"))

    def test_anchored_code_keeps_the_text_and_line_breaks(self):
        for src in ("a = 1\n\nb = 2\n", "\n\nx = 1\n\n\ny = 2", "single", "a\n\n"):
            self.assertEqual(
                text(render.highlight_code(src, "python", 1)), text(render.highlight_code(src))
            )
        self.assertEqual(text(render.highlight_code("a\nb", "text", 1)), "a\nb")

    def test_empty_code_gets_no_anchor(self):
        self.assertEqual(render.highlight_code("", "python", 1), render.highlight_code(""))
        raw = render.render_cell_html({"index": 0, "cell_type": "raw", "source": ""})
        self.assertNotIn("data-l=", raw)

    def test_leading_blank_lines_keep_the_numbering(self):
        cell = {"index": 0, "cell_type": "code", "source": "\n\nx = 1\ny = 2"}
        expected = [3, 4] if render.HAS_PYGMENTS else [1, 2, 3, 4]
        self.assertEqual([a[0] for a in anchors(render.render_cell_html(cell))], expected)

    def test_raw_cell_lines_are_anchored(self):
        frag = render.render_cell_html({"index": 0, "cell_type": "raw", "source": "a\nb"})
        self.assertEqual([a[0] for a in anchors(frag)], [1, 2])

    def test_anchors_do_not_reuse_the_traceback_line_attribute(self):
        cell = {
            "index": 0,
            "cell_type": "code",
            "source": "x = 1\nraise ValueError",
            "outputs": [{
                "output_type": "error",
                "ename": "ValueError",
                "evalue": "",
                "traceback": ["Cell In[1], line 2", "ValueError"],
            }],
        }
        frag = render.render_cell_html(cell)
        self.assertIn('data-line="2"', frag)
        self.assertEqual([a[2] for a in anchors(frag)], ["span", "span"])

    def test_exports_and_plain_highlighting_carry_no_anchors(self):
        cell = {"index": 0, "cell_type": "code", "source": "x = 1"}
        self.assertNotIn("data-l=", render.render_cell_html(cell, export=True))
        self.assertNotIn("data-l=", render.highlight_code("x = 1"))
        md = {"index": 1, "cell_type": "markdown", "source": "# T\n\ntext\n\n<b>x</b>"}
        self.assertNotIn("data-l=", render.render_cell_html(md, export=True))
        raw = {"index": 2, "cell_type": "raw", "source": "a"}
        self.assertNotIn("data-l=", render.render_cell_html(raw, export=True))

    def test_exports_carry_no_scroll_sync_styles(self):
        cells = [{"cell_type": "code", "source": "x = 1"}, {"cell_type": "markdown", "source": "# T"}]
        exported = render.render_document(cells, title="t", export=True)
        for needle in ("data-l=", "scroll-behavior", ".ln", "<script"):
            self.assertNotIn(needle, exported)


class MarkdownAnchorTests(unittest.TestCase):
    SOURCE = "\n".join([
        "# Title",          # 1
        "",                 # 2
        "one",              # 3
        "two",              # 4
        "",                 # 5
        "- a",              # 6
        "- b",              # 7
        "",                 # 8
        "> quoted",         # 9
        "> more",           # 10
        "",                 # 11
        "| h | i |",        # 12
        "|---|---|",        # 13
        "| 1 | 2 |",        # 14
        "",                 # 15
        "```python",        # 16
        "x = 1",            # 17
        "y = 2",            # 18
        "```",              # 19
        "---",              # 20
        "$$",               # 21
        "a+b",              # 22
        "$$",               # 23
    ])

    def test_blocks_carry_their_source_line_range(self):
        frag = render.render_cell_html({"index": 0, "cell_type": "markdown", "source": self.SOURCE})
        self.assertEqual(
            anchors(frag),
            [
                (1, 1, "h1"),
                (3, 4, "p"),
                (6, 6, "li"),
                (7, 7, "li"),
                (9, 10, "p"),
                (12, 12, "tr"),
                (14, 14, "tr"),
                (17, 17, "span"),
                (18, 18, "span"),
                (20, 20, "hr"),
                (21, 23, "div"),
            ],
        )

    def test_html_blocks_are_anchored_when_self_contained(self):
        source = "\n".join([
            "<table>",                      # 1
            "<tr><td>a</td></tr>",          # 2
            "</table>",                     # 3
            "",                             # 4
            '<div align="center">',         # 5
            "",                             # 6
            "inside",                       # 7
            "",                             # 8
            "</div>",                       # 9
            "",                             # 10
            '<img src="x.png" alt="x">',    # 11
        ])
        frag = render.render_cell_html({"index": 0, "cell_type": "markdown", "source": source})
        # the open <div> wraps markdown, so it gets no anchor of its own
        self.assertEqual(anchors(frag), [(1, 3, "table"), (7, 7, "p"), (11, 11, "img")])

    def test_user_html_cannot_add_anchors(self):
        frag = render.render_markdown('<p data-l="9" data-e="12">x</p>', export=False)
        self.assertNotIn("data-l", frag)

    def test_markdown_outputs_are_not_anchored(self):
        out = {"output_type": "display_data", "data": {"text/markdown": "# T\n\ntext"}}
        self.assertNotIn("data-l=", render.render_output(out, own_index=0))


class CursorCommandTests(unittest.TestCase):
    def setUp(self):
        self.session = server.NotebookSession(emit_fn=lambda _obj: None)
        self.queue = self.session.add_sse_client()

    def tearDown(self):
        self.session.close()

    def last_cursor(self):
        event, data = self.queue.get_nowait()
        self.assertEqual(event, "cursor")
        return json.loads(data)

    def test_line_position_is_forwarded_and_kept_for_replay(self):
        self.session.cmd_cursor({"index": 2, "line": 7, "lines": 40, "ratio": 0.4321})
        expected = {"index": 2, "line": 7, "lines": 40, "ratio": 0.4321}
        self.assertEqual(self.last_cursor(), expected)
        self.assertEqual(self.session.cursor, expected)

    def test_ratio_is_clamped_and_lines_cover_the_cursor_line(self):
        self.session.cmd_cursor({"index": 0, "line": 9, "lines": 3, "ratio": 7})
        self.assertEqual(self.last_cursor(), {"index": 0, "line": 9, "lines": 9, "ratio": 1.0})

    def test_cell_only_cursor_keeps_the_old_payload(self):
        self.session.cmd_cursor({"index": 1})
        self.assertEqual(self.last_cursor(), {"index": 1})
        self.session.cmd_cursor({"index": 1, "line": 3})
        self.assertEqual(self.last_cursor(), {"index": 1})
        self.session.cmd_cursor({"index": 1, "line": 3, "ratio": float("nan")})
        self.assertEqual(self.last_cursor(), {"index": 1})

    def test_follow_flag_and_preview_echo_are_forwarded_but_not_replayed(self):
        msg = {"index": 1, "line": 2, "lines": 4, "ratio": 0.5, "follow": True, "from": "preview"}
        self.session.cmd_cursor(msg)
        self.assertEqual(self.last_cursor(), {**msg})
        self.assertNotIn("from", self.session.cursor)
        self.assertTrue(self.session.cursor["follow"])
        self.session.cmd_cursor({**msg, "from": "click"})
        self.assertEqual(self.last_cursor(), {**msg, "from": "click"})
        self.assertNotIn("from", self.session.cursor)
        self.session.cmd_cursor({"index": 1, "line": 2, "ratio": 0.5, "follow": 1, "from": "x"})
        self.assertEqual(self.last_cursor(), {"index": 1, "line": 2, "lines": 2, "ratio": 0.5})


class PreviewLineActionTests(unittest.TestCase):
    def setUp(self):
        self.events = []
        self.session = server.NotebookSession(emit_fn=self.events.append)

    def tearDown(self):
        self.session.close()

    def test_scroll_and_click_reach_the_editor(self):
        ok = self.session.handle_browser_action(
            {"action": "scroll", "index": 3, "line": 5, "ratio": 0.25}
        )
        self.assertEqual(ok, {"ok": True})
        self.session.handle_browser_action(
            {"action": "click", "index": 0, "line": 2, "tail": 1.7, "ratio": -1}
        )
        self.assertEqual(
            self.events,
            [
                {"type": "preview_line", "source": "scroll", "index": 3, "line": 5, "ratio": 0.25},
                {"type": "preview_line", "source": "click", "index": 0, "line": 2, "ratio": 0.0,
                 "tail": 1.0},
            ],
        )

    def test_a_double_click_asks_for_focus(self):
        ok = self.session.handle_browser_action(
            {"action": "focus", "index": 2, "line": 1, "ratio": 0.4, "tail": 0.5}
        )
        self.assertEqual(ok, {"ok": True})
        self.assertEqual(
            self.events,
            [{"type": "preview_line", "source": "focus", "index": 2, "line": 1, "ratio": 0.4,
              "tail": 0.5}],
        )
        bad = self.session.handle_browser_action({"action": "focus", "index": 2, "ratio": 0.4})
        self.assertFalse(bad["ok"])
        self.assertEqual(len(self.events), 1)

    def test_invalid_positions_are_rejected(self):
        for bad in (
            {"index": -1, "line": 0, "ratio": 0.5},
            {"index": 0, "line": None, "ratio": 0.5},
            {"index": 0, "line": 1, "ratio": float("inf")},
            {"index": 0, "line": 1, "ratio": True},
            {"index": "x", "line": 1, "ratio": 0.5},
        ):
            res = self.session.handle_browser_action({"action": "scroll", **bad})
            self.assertFalse(res["ok"], bad)
        self.assertEqual(self.events, [])


if __name__ == "__main__":
    unittest.main()
