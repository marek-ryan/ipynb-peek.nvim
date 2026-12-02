"""Unit tests for python/render.py and python/page.html."""

from __future__ import annotations

import os
import re
import sys
import unittest

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

import render


class TestRenderHelpers(unittest.TestCase):
    def test_carriage_return_collapsing_preserves_crlf(self):
        self.assertEqual(render.apply_carriage_returns("a\r\nb\r\n"), "a\nb\n")
        self.assertEqual(render.apply_carriage_returns("10%\r50%\r100%"), "100%")
        self.assertEqual(render.apply_carriage_returns("10%\r50%\r\ndone"), "50%\ndone")
        self.assertEqual(render.apply_carriage_returns("loading...\r"), "loading...")

    def test_ansi_to_html_escapes_and_styles(self):
        out = render.ansi_to_html("\x1b[1;31m<err>\x1b[0m ok")
        self.assertIn("&lt;err&gt;", out)
        self.assertIn("font-weight:700", out)
        self.assertIn("color:#cf222e", out)
        self.assertTrue(out.endswith(" ok"))

    def test_sanitize_html_strips_dangerous_tags_and_attrs(self):
        raw = (
            '<div onclick="alert(1)" class="ok">'
            "<script>evil()</script>"
            "<style>body{display:none}</style>"
            '<iframe src="https://evil.test"></iframe>'
            '<a href="javascript:alert(1)">bad</a>'
            '<a href="https://example.com">good</a>'
            '<img src="data:text/html,<script>x</script>">'
            '<img src="data:image/png;base64,AAAA" alt="ok">'
            "<table><thead><tr><th>A</th></tr></thead><tbody><tr><td>1</td></tr></tbody></table>"
            "</div>"
        )
        clean = render.sanitize_html(raw)
        forbidden = (
            "<script", "evil()", "<style", "<iframe", "onclick", "javascript:", "data:text/html"
        )
        for bad in forbidden:
            self.assertNotIn(bad, clean)
        self.assertIn('href="https://example.com"', clean)
        self.assertIn('src="data:image/png;base64,AAAA"', clean)
        self.assertIn("<table>", clean)

    def test_sanitize_html_keeps_safe_inline_style_only(self):
        raw = (
            '<span style="color:#900; font-weight: bold; position: fixed; top: 0">a</span>'
            '<div style="background-color: url(https://evil.test/x)">b</div>'
            '<div style="width: expression(alert(1))">c</div>'
            '<td style="width: 150px; height: 150px; vertical-align: middle;">d</td>'
            '<p style="color: red; behavior: url(x.htc)">e</p>'
            '<p style="color: \\72 ed">f</p>'
        )
        clean = render.sanitize_html(raw)
        self.assertIn('<span style="color: #900; font-weight: bold">', clean)
        self.assertIn('style="width: 150px; height: 150px; vertical-align: middle"', clean)
        self.assertIn('<p style="color: red">e</p>', clean)
        for bad in ("position", "url(", "expression", "behavior", "\\72", "<div style"):
            self.assertNotIn(bad, clean)

    def test_markdown_html_block_is_sanitized_and_assets_routed(self):
        md = (
            "Intro paragraph\n"
            '<table style="margin: 0;"><tr>\n'
            '<td><img src="../assets/important.jpg" width="150" style="display: block;" /></td>\n'
            '<td><h2 style="color:#900;">Note</h2><span>Read <b>this</b></span>'
            "<script>evil()</script></td>\n"
            "</tr></table>\n"
            "\n"
            "After **bold**"
        )
        out = render.render_markdown(md, token="tok")
        self.assertIn("<p>Intro paragraph</p>", out)
        self.assertIn('<table style="margin: 0">', out)
        self.assertIn('src="/asset?path=../assets/important.jpg&amp;token=tok"', out)
        self.assertIn('<h2 style="color: #900">Note</h2>', out)
        self.assertIn("<b>this</b>", out)
        self.assertNotIn("&lt;table", out)
        self.assertNotIn("evil()", out)
        self.assertIn("<p>After <strong>bold</strong></p>", out)

        exported = render.render_markdown(md, token="tok", export=True)
        self.assertIn('src="../assets/important.jpg"', exported)

    def test_markdown_autolink_is_not_an_html_block(self):
        out = render.render_markdown("<https://example.com> and more")
        self.assertIn("<p>&lt;https://example.com&gt; and more</p>", out)

    def test_image_base64_xss_blocked(self):
        payload = 'AAAA" onload="alert(1)"><script>evil()</script>'
        out = render.render_output(
            {"output_type": "display_data", "data": {"image/png": payload}},
            own_index=0,
        )
        self.assertNotIn("onload", out)
        self.assertNotIn("<script", out)
        self.assertIn("Invalid base64 image data", out)

        out_jpg = render.render_output(
            {"output_type": "display_data", "data": {"image/jpeg": "AAAA\nBBBB"}},
            own_index=0,
        )
        self.assertIn('src="data:image/jpeg;base64,AAAABBBB"', out_jpg)

    def test_render_markdown_live_vs_export_images(self):
        md = (
            "# Title\n\n"
            "Hello **bold** and *italic* and `code` and $x^2$.\n\n"
            "$$\nE = mc^2\n$$\n\n"
            "> A quote\n\n"
            "- one\n- two\n\n"
            "1. first\n2. second\n\n"
            "| A | B |\n| --- | --- |\n| 1 | 2 |\n\n"
            "![fig](plots/a.png)\n\n"
            "```python\nx = 1\n```\n"
        )
        live = render.render_markdown(md, token="tok123", export=False)
        self.assertIn("<h1>Title</h1>", live)
        self.assertIn("<strong>bold</strong>", live)
        self.assertIn("<em>italic</em>", live)
        self.assertIn("<code>code</code>", live)
        self.assertIn("math-block", live)
        self.assertIn("<blockquote>", live)
        self.assertIn("<ul><li>one</li><li>two</li></ul>", live)
        self.assertIn("<ol><li>first</li><li>second</li></ol>", live)
        self.assertIn('<div class="table-scroll"><table>', live)
        self.assertIn('src="/asset?path=plots/a.png&amp;token=tok123"', live)
        self.assertIn("codehilite", live)

        exported = render.render_markdown(md, token="tok123", export=True)
        self.assertIn('src="plots/a.png"', exported)
        self.assertNotIn("/asset?path=", exported)

    def test_render_traceback_buttons(self):
        tb = (
            "\x1b[31mZeroDivisionError\x1b[0m: division by zero\n"
            "Cell In[3], line 4, in <module>\n"
            'File "/tmp/model.py", line 42, in run\n'
        )
        out = render.render_traceback(tb, own_index=2)
        self.assertIn('class="tb-jump"', out)
        self.assertIn('data-kind="cell"', out)
        self.assertIn('data-exec-count="3"', out)
        self.assertIn('data-line="4"', out)
        self.assertIn('data-own-index="2"', out)
        self.assertIn('data-kind="file"', out)
        self.assertIn('data-path="/tmp/model.py"', out)
        self.assertIn('data-line="42"', out)

    def test_render_cell_and_document_export_modes(self):
        cells = [
            {"index": 0, "cell_type": "markdown", "source": "# Report\n\n![p](img/p.png)"},
            {
                "index": 1,
                "cell_type": "code",
                "source": "x = 1",
                "execution_count": 1,
                "status": "idle",
                "duration_ms": 250,
                "outputs": [
                    {"output_type": "stream", "name": "stdout", "text": "hello\n"},
                    {"output_type": "display_data", "data": {"image/png": "AAAA"}},
                    {
                        "output_type": "display_data",
                        "data": {"text/html": "<table><tr><td>v</td></tr></table>"},
                    },
                ],
            },
        ]
        reason = {"from": 0, "symbols": ["x"], "kind": "upstream_edited"}
        stale = {1: {"edited": False, "reasons": [reason]}}
        live_html = render.render_document(cells, stale, "demo.ipynb", token="secret")
        self.assertIn("EventSource", live_html)
        self.assertIn("badge-stale", live_html)
        self.assertIn('<a class="output img-link"', live_html)
        self.assertIn('<div class="table-scroll"><table>', live_html)
        self.assertIn("/asset?path=img/p.png", live_html)

        export_html = render.render_document(cells, stale, "demo.ipynb", export=True)
        self.assertNotIn("EventSource", export_html)
        self.assertNotIn("<script>", export_html)
        self.assertIn('class="cell-input"', export_html)
        self.assertIn('src="img/p.png"', export_html)
        self.assertNotIn("/asset?path=", export_html)

        report_html = render.render_document(
            cells, stale, "demo.ipynb", report=True, export=True
        )
        self.assertNotIn("EventSource", report_html)
        self.assertNotIn('class="cell-input"', report_html)
        self.assertIn("hello", report_html)
        self.assertIn("<h1>Report</h1>", report_html)

    def test_sanitize_html_namespaces_ids_and_classes(self):
        raw = (
            '<div id="stdin-form" class="interrupt-btn dataframe" '
            'style="display: block; width: 100vw; height: 100vh; background-color: #fff">x</div>'
            '<a href="#intro" target="_self">i</a><span id="cell-0" class="">c</span>'
        )
        clean = render.sanitize_html(raw)
        self.assertIn(
            '<div id="user-content-stdin-form" class="user-content-interrupt-btn dataframe" '
            'style="display: block; background-color: #fff">',
            clean,
        )
        self.assertIn('<a href="#user-content-intro">i</a>', clean)
        self.assertIn('<span id="user-content-cell-0">c</span>', clean)
        self.assertNotIn("target", clean)

    def test_sanitize_style_caps_sizes(self):
        cases = {
            "width: 150px; height: 150px": "width: 150px; height: 150px",
            "max-width: 100%; margin: 0 auto": "max-width: 100%; margin: 0 auto",
            "border: 1px solid rgb(0, 0, 0)": "border: 1px solid rgb(0, 0, 0)",
            "width: 100vw; height: 50dvh; min-width: 10vmax": "",
            "margin-top: -2000px; padding: 0 -1em": "",
            "width: 9000px; font-size: 400em": "",
            "width: calc(1px + 1px); color: var(--bg)": "",
            "margin: 0 0-300px": "",
            "white-space: pre-wrap; display: inline-block": (
                "white-space: pre-wrap; display: inline-block"
            ),
            "color: #1a7f37; font-weight: 700": "color: #1a7f37; font-weight: 700",
        }
        for style, expected in cases.items():
            self.assertEqual(render._sanitize_style(style), expected, style)

    def test_sanitize_html_balances_tags(self):
        self.assertEqual(
            render.sanitize_html('<math><mi><div style="display: none">'),
            '<math><mi><div style="display: none"></div></mi></math>',
        )
        self.assertEqual(render.sanitize_html("<b><i>x</b></i></p>y"), "<b><i>x</i></b>y")
        self.assertEqual(render.sanitize_html("<table><tr><td>v"), "<table><tr><td>v</td></tr></table>")
        self.assertEqual(render.sanitize_html("<br/><hr><span/>"), "<br><hr><span></span>")
        self.assertEqual(render.sanitize_html('a <b and c'), "a &lt;b and c")
        self.assertEqual(render.sanitize_html("<script>x"), "")

    def test_unclosed_markdown_html_stays_inside_its_cell(self):
        cells = [
            {"cell_type": "markdown", "source": '<div><math><mi><div style="display: none">'},
            {"cell_type": "markdown", "source": "<table><tr><td>open"},
            {"cell_type": "markdown", "source": "<div style=\"display: none\">\nhidden"},
            {"cell_type": "markdown", "source": "visible"},
        ]
        doc = render.render_document(cells, title="t")
        for idx in range(3):
            section = re.search(rf'<section id="cell-{idx}".*?</section>', doc, re.DOTALL).group(0)
            for tag in ("div", "math", "mi", "table", "tr", "td"):
                self.assertEqual(
                    section.count(f"<{tag}>") + section.count(f"<{tag} "),
                    section.count(f"</{tag}>"),
                    f"cell {idx} leaves <{tag}> open",
                )
        self.assertIn('<section id="cell-3" class="cell cell-markdown" data-index="3"><p data-l="1">visible</p>', doc)

    def test_markdown_container_html_wraps_markdown_blocks(self):
        out = render.render_markdown(
            "<details><summary>More</summary>\n\nBody **x**\n\n</details>\n\nafter"
        )
        self.assertEqual(
            out,
            "<details><summary>More</summary>\n<p>Body <strong>x</strong></p>\n</details>\n<p>after</p>",
        )
        self.assertTrue(render.render_markdown("<div>\n\ntext").endswith("<p>text</p>\n</div>"))
        boxed = render.render_markdown(
            '<table><tr><td>\n<span style="color: #181">Intro\n\nMore **text**\n</span>\n</td></tr></table>'
        )
        self.assertEqual(
            boxed,
            '<table><tr><td>\n<span style="color: #181">Intro\n'
            "<p>More <strong>text</strong>\n</p>\n</span></td></tr></table>",
        )

    def test_markdown_html_block_rules_follow_commonmark(self):
        cases = {
            '<span style="color: red">x</span> *em*': '<p><span style="color: red">x</span> <em>em</em></p>',
            "<Tab> to complete": "<p>&lt;Tab&gt; to complete</p>",
            "<Tab>": "<p>&lt;Tab&gt;</p>",
            "<b and c\nmore": "<p>&lt;b and c\nmore</p>",
            "<div and c\nmore": "&lt;div and c\nmore",
            '<img src="https://x.io/a.png" width="20">': '<img src="https://x.io/a.png" width="20">',
            "<!-- note\n\n<b>hidden</b> -->\nshown": "\n<p>shown</p>",
            "<script>\n\nalert(1)\n</script>": "",
            "<pre>\na\n\nb</pre>": "<pre>\na\n\nb</pre>",
            "Intro\n<div>block</div>": "<p>Intro</p>\n<div>block</div>",
            "Intro\n<b>x</b>": "<p>Intro\n<b>x</b></p>",
            "<table><tr><td>\n<span>a\n\nb</span>\n    </td>\n</tr></table>": (
                "<table><tr><td>\n<span>a\n<p>b</p>\n    </span></td>\n</tr></table>"
            ),
        }
        for md, expected in cases.items():
            self.assertEqual(render.render_markdown(md), expected, md)

    def test_markdown_inline_html_is_sanitized_and_balanced(self):
        cases = {
            "text <b>bold</b> text": "<p>text <b>bold</b> text</p>",
            "<kbd>Ctrl</kbd>+<kbd>C</kbd> and H<sub>2</sub>O<br>": (
                "<p><kbd>Ctrl</kbd>+<kbd>C</kbd> and H<sub>2</sub>O<br></p>"
            ),
            "a <b>open *em*": "<p>a <b>open <em>em</em></b></p>",
            "x </b> y": "<p>x  y</p>",
            "`<b>` stays code": "<p><code>&lt;b&gt;</code> stays code</p>",
            '<span onclick="x()" id="a" class="tb-jump" style="position: fixed">s</span>': (
                '<p><span id="user-content-a" class="user-content-tb-jump">s</span></p>'
            ),
            'go <a href="javascript:alert(1)">bad</a> <a href=https://x.io>ok</a>': (
                '<p>go <a>bad</a> <a href="https://x.io" target="_blank" '
                'rel="noopener noreferrer">ok</a></p>'
            ),
            "a <iframe src=x></iframe> b": "<p>a &lt;iframe src=x&gt;&lt;/iframe&gt; b</p>",
            "[`c`](https://x.io)": (
                '<p><a href="https://x.io" target="_blank" rel="noopener noreferrer">'
                "<code>c</code></a></p>"
            ),
        }
        for md, expected in cases.items():
            self.assertEqual(render.render_markdown(md), expected, md)
        live = render.render_markdown('see <img src="b.png"> here', token="tok")
        self.assertIn('<img src="/asset?path=b.png&amp;token=tok">', live)
        exported = render.render_markdown('see <img src="b.png"> here', token="tok", export=True)
        self.assertIn('<img src="b.png">', exported)

    def test_markdown_link_and_image_attributes_keep_source_text(self):
        link = '<a href="{}" target="_blank" rel="noopener noreferrer">x</a>'
        cases = {
            '[x](http://a/<span title="a b=c">)': link.format(
                "http://a/&lt;span title=&quot;a b=c&quot;&gt;"
            ),
            "[x](http://a/$y$) z": link.format("http://a/$y$") + " z",
            "[x](http://a/`y`) z": link.format("http://a/`y`") + " z",
            '![<span title="a b=c">](https://e.io/u.png)': (
                '<img src="https://e.io/u.png" alt="&lt;span title=&quot;a b=c&quot;&gt;">'
            ),
            "![`y` $z$](https://e.io/u.png)": '<img src="https://e.io/u.png" alt="`y` $z$">',
            '![a](https://e.io/<b title="a b=c">.png)': (
                '<img src="https://e.io/&lt;b title=&quot;a b=c&quot;&gt;.png" alt="a">'
            ),
            '<span title="$y$ `c`">t</span>': '<span title="$y$ `c`">t</span>',
            "<b>a [x](http://a/</b>) b": "<b>a " + link.format("http://a/&lt;/b&gt;") + " b</b>",
            "a \x00PH0\x00 `c`": "a \ufffdPH0\ufffd <code>c</code>",
            '<a id="s1"></a> [Go](#s1)': (
                '<a id="user-content-s1"></a> <a href="#user-content-s1">Go</a>'
            ),
        }
        for md, expected in cases.items():
            for export in (False, True):
                rendered = render.render_markdown(md, export=export)
                self.assertEqual(rendered, f"<p>{expected}</p>", md)

    def test_live_script_carries_csp_nonce(self):
        cells = [{"cell_type": "code", "source": "x", "status": "busy"}]
        live = render.render_document(cells, title="t", token="tok", nonce="n0nce")
        scripts = 1 + bool(render._sync_js()) + bool(render._frames_js())
        self.assertEqual(live.count('<script nonce="n0nce">'), scripts)
        self.assertEqual(live.count("<script"), scripts)
        self.assertIn('data-kind="interrupt"', live)
        exported = render.render_document(cells, title="t", export=True, nonce="n0nce")
        self.assertNotIn("n0nce", exported)

    def test_live_page_inlines_frames_layer(self):
        live = render.render_document([], title="t", token="tok", nonce="n0nce")
        self.assertIn("moveBefore", live)
        self.assertNotIn("{{FRAMES_JS}}", live)
        self.assertNotIn("moveBefore", render.render_document([], title="t", export=True))

    def test_page_html_script_under_2kb(self):
        page_path = os.path.join(
            os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "page.html"
        )
        with open(page_path, "r", encoding="utf-8") as fh:
            content = fh.read()
        match = re.search(r"<script>(.*?)</script>", content, re.DOTALL)
        self.assertIsNotNone(match)
        js_bytes = len(match.group(1).encode("utf-8"))
        self.assertLess(js_bytes, 2048, f"Inline JS is {js_bytes} bytes (>= 2048)")
        # an answer names the input request it was typed for
        self.assertIn("R=d.request;", match.group(1))
        self.assertIn('post({action:"stdin",value:si.value,request:R})', match.group(1))


GRADIO_HTML = (
    '<div><iframe src="http://127.0.0.1:7860/" width="100%" height="500" '
    'allow="autoplay; camera; microphone; clipboard-read; clipboard-write;" '
    'frameborder="0" allowfullscreen></iframe></div>'
)
SANDBOX = 'sandbox="allow-scripts allow-forms allow-same-origin allow-popups allow-downloads"'


class TestOutputFrames(unittest.TestCase):
    PORT = 5123

    def embed(self, raw: str) -> str:
        return render.sanitize_html(raw, frames="embed", own_port=self.PORT)

    def html_output(self, raw: str) -> dict:
        return {"output_type": "display_data", "data": {"text/html": raw}, "metadata": {}}

    def test_gradio_frame_gets_fixed_attributes(self):
        self.assertEqual(
            self.embed(GRADIO_HTML),
            '<div><iframe src="http://127.0.0.1:7860/" width="100%" height="500" '
            f'{SANDBOX} referrerpolicy="no-referrer" loading="lazy" '
            'allow="clipboard-read; clipboard-write" data-frame="-0"></iframe></div>',
        )

    def test_ipython_iframe_and_loopback_hosts(self):
        for src in (
            "http://localhost:8050/?a=1&b=2",
            "https://localhost:8443/app",
            "HTTP://LOCALHOST:7860",
            "http://127.0.0.1/",
        ):
            out = self.embed(f'<iframe\n width="640px" height="300"\n src="{src}"\n></iframe>')
            self.assertEqual(out.count("<iframe"), 1, src)
            self.assertIn(SANDBOX, out)
            self.assertIn('width="640" height="300"', out)

    def test_own_port_and_foreign_sources_are_stripped(self):
        for src in (
            f"http://127.0.0.1:{self.PORT}/?token=x",
            f"http://localhost:{self.PORT}/",
            "http://[::1]:7860/",
            f"http://127.0.0.1:0{self.PORT}/",
            "https://evil.test/",
            "http://127.0.0.2:7860/",
            "http://localhost.evil.test:7860/",
            "http://localhost:7860@evil.test/",
            "http://evil.test\\@127.0.0.1:7860/",
            "http://127.0.0.1:99999/",
            "//127.0.0.1:7860/",
            "/relative",
            "javascript:alert(1)",
            " javascript:alert(1)",
            "data:text/html,<script>alert(1)</script>",
            "file:///etc/passwd",
            "http://127.0.0.1:7860/\tx",
            "",
        ):
            out = self.embed(f'<p>a</p><iframe src="{src}">inside</iframe><p>b</p>')
            self.assertEqual(out, "<p>a</p><p>b</p>", src)

    def test_srcdoc_and_extra_attributes_never_survive(self):
        out = self.embed(
            '<iframe srcdoc="<script>parent.x()</script>"></iframe>'
            '<iframe src="http://127.0.0.1:7860/" srcdoc="<b>x</b>" sandbox="allow-top-navigation" '
            'name="n" onload="x()" style="position:fixed" allow="camera; microphone"></iframe>'
        )
        self.assertEqual(out.count("<iframe"), 1)
        for bad in ("srcdoc", "allow-top-navigation", "onload", "position", "camera", 'name="n"'):
            self.assertNotIn(bad, out)
        self.assertIn(SANDBOX, out)

    def test_frame_content_and_nested_frames_are_dropped(self):
        out = self.embed(
            '<iframe src="http://127.0.0.1:7860/"><iframe src="http://127.0.0.1:7861/"></iframe>'
            "<b>fallback</b></iframe><script><iframe src='http://127.0.0.1:7862/'></script>"
        )
        # 3.14's parser reads iframe content as raw text like browsers, older ones as markup
        self.assertEqual(out.count("<iframe"), 1)
        self.assertNotIn("7861", out)
        self.assertNotIn("7862", out)
        self.assertEqual(self.embed('<iframe src="http://127.0.0.1:7860/"/>').count("<iframe"), 1)

    def test_sizes_are_bounded(self):
        out = self.embed(
            '<iframe src="http://127.0.0.1:7860/" width="100%;position:fixed" height="99999">'
            "</iframe>"
        )
        self.assertIn('width="100%" height="500"', out)
        out = self.embed('<iframe src="http://127.0.0.1:7860/" width="150%" height="0"></iframe>')
        self.assertIn('width="100%" height="500"', out)

    def test_every_frame_is_sandboxed(self):
        out = self.embed(GRADIO_HTML * 3 + '<iframe src="http://localhost:1/"/>')
        self.assertEqual(out.count("<iframe"), 4)
        self.assertEqual(out.count(SANDBOX), 4)
        self.assertEqual(re.findall(r'data-frame="([^"]*)"', out), ["-0", "-1", "-2", "-3"])

    def test_frames_only_in_output_html(self):
        md = f"Text\n\n<div>\n{GRADIO_HTML}\n</div>\n"
        cell = {"index": 0, "cell_type": "markdown", "source": md}
        self.assertNotIn("<iframe", render.render_cell_html(cell, own_port=self.PORT))
        self.assertNotIn("<iframe", render.sanitize_html(GRADIO_HTML))
        out = {"output_type": "display_data", "data": {"text/markdown": md}}
        code = {"index": 0, "cell_type": "code", "source": "x", "outputs": [out]}
        live = render.render_cell_html(code, own_port=self.PORT, live_outputs={id(out): 7})
        self.assertNotIn("<iframe", live)
        self.assertNotIn("7860", live)

    def test_live_outputs_embed_saved_and_exported_ones_link(self):
        out = self.html_output(GRADIO_HTML)
        cell = {"index": 0, "cell_type": "code", "source": "demo.launch()", "outputs": [out]}
        live = render.render_cell_html(cell, own_port=self.PORT, live_outputs={id(out): 7})
        self.assertIn(f'<iframe src="http://127.0.0.1:7860/" width="100%" height="500" {SANDBOX}', live)
        self.assertIn('data-frame="7-0"', live)
        link = '<a href="http://127.0.0.1:7860/" target="_blank" rel="noopener noreferrer">'
        saved = render.render_cell_html(cell, own_port=self.PORT)
        exported = render.render_cell_html(
            cell, export=True, own_port=self.PORT, live_outputs={id(out): 7}
        )
        unknown_port = render.render_cell_html(cell, live_outputs={id(out): 7})
        for html_out in (saved, exported, unknown_port):
            self.assertNotIn("<iframe", html_out)
            self.assertIn(link, html_out)
        doc = render.render_document([cell], export=True, own_port=self.PORT, live_outputs={id(out): 7})
        self.assertNotIn("<iframe", doc)
        self.assertIn(link, doc)


class TestTheme(unittest.TestCase):
    def test_theme_css_maps_palette_and_rejects_injection(self):
        css = render.theme_css(
            {
                "mode": "dark",
                "colors": {"bg": "#1E2127", "k": "#c678dd", "s": "red;}body{x:1", "h1": "#e06c75"},
                "italic": ["k", "bogus"],
                "bold": [1, "nf"],
            }
        )
        self.assertTrue(css.startswith(":root{color-scheme:dark;--bg:#1e2127;"))
        self.assertIn("--hl-k:#c678dd", css)
        self.assertIn("--hl-k-fs:italic", css)
        self.assertIn("--hl-c-fs:normal", css)
        self.assertIn("--hl-nf-fw:700", css)
        self.assertIn("--h1:#e06c75", css)
        # an auto token color the palette lacks must not leak through
        self.assertIn("--hl-s:initial", css)
        self.assertNotIn("red", css)
        self.assertNotIn("bogus", css)
        self.assertEqual(css.count("{"), 2)
        self.assertTrue(css.endswith("}a{color:var(--link)}"))
        self.assertEqual(render.theme_css({"mode": "sepia"}), "")
        self.assertEqual(render.theme_css(None), "")

    def test_theme_css_falls_back_to_stock_scheme(self):
        css = render.theme_css({"mode": "light", "colors": []})
        self.assertIn("color-scheme:light;--bg:#ffffff;--fg:#1f2328", css)
        self.assertIn("--code-bg:var(--surface)", css)

    @unittest.skipUnless(render.HAS_PYGMENTS, "pygments not installed")
    def test_tokens_use_theme_variables(self):
        css = render.pygments_css()
        self.assertIn("--hl-k:#cf222e", css)
        self.assertIn(".codehilite .kn{color:var(--hl-kn,var(--hl-k))", css)
        self.assertIn("font-style:var(--hl-c-fs,italic)", css)
        out = render.highlight_code("print(f(x), d[0])")
        self.assertIn('<span class="n fc">f</span><span class="p pb">(</span>', out)
        self.assertIn('<span class="p pb">)</span><span class="p">,</span>', out)
        self.assertIn('<span class="n">d</span><span class="p pb">[</span>', out)

    @unittest.skipUnless(render.HAS_PYGMENTS, "pygments not installed")
    def test_tokens_tagged_like_treesitter_captures(self):
        out = render.highlight_code(
            "import pandas as pd\n"
            "class A:\n"
            "    def __init__(self, a: dict[str, int] = None, *rest, b=x.y, **kw):\n"
            "        super().__init__(a, key=b == 1)\n"
            "        return pd.DataFrame(index=None).head(n=-3) if a else lambda q, r=2: q\n"
            "with open(p) as fh: pass\n"
        )
        tagged = re.findall(r'<span class="([^"]+ [^"]+)">([^<]*)</span>', out)
        self.assertEqual(
            [pair for pair in tagged if pair[0] != "p pb"],
            [
                ("k kn", "as"), ("k kty", "class"), ("k kfn", "def"), ("fm ct", "__init__"),
                ("n pa", "a"), ("kc cb", "None"), ("n pa", "rest"), ("n pa", "b"), ("n pa", "kw"),
                ("n pa", "key"), ("k kre", "return"), ("n ct", "DataFrame"), ("n pa", "index"),
                ("kc cb", "None"), ("n fc", "head"), ("n pa", "n"), ("k kif", "if"), ("k kif", "else"),
                ("k kfn", "lambda"), ("n pa", "q"), ("n pa", "r"),
            ],
        )
        self.assertIn('<span class="n">x</span><span class="p">.</span><span class="n">y</span>', out)
        self.assertIn('<span class="k">as</span> <span class="n">fh</span>', out)
        self.assertNotIn('class="o">.<', out)
        deco = render.highlight_code("@lru_cache(maxsize=None)\ndef f(): pass")
        self.assertIn('<span class="n pa">maxsize</span>', deco)
        names = render.highlight_code("from openai import OpenAI\nURL = 1\nc = OpenAI(base_url=URL)")
        self.assertEqual(
            re.findall(r'<span class="n (\w+)">(\w+)</span>', names),
            [("ty", "OpenAI"), ("no", "URL"), ("ct", "OpenAI"), ("pa", "base_url"), ("no", "URL")],
        )
        self.assertIn(".codehilite .fm.ct{color:var(--hl-ct,var(--hl-nf))", render.pygments_css())
        lines = render.highlight_code("x = '''a\nb'''\nf(x)", first_line=0)
        self.assertEqual(lines.count('class="ln"'), 3)
        self.assertIn('<span class="n fc">f</span>', lines)

    def test_theme_css_drops_parent_flags_the_child_lacks(self):
        css = render.theme_css(
            {
                "mode": "dark",
                "colors": {"k": "#c678dd", "kn": "#e06c75", "n": "#abb2bf", "pa": "#ac3a3a"},
                "italic": ["k", "n", "pa"],
                "bold": ["k"],
            }
        )
        self.assertIn("--hl-kn-fs:normal", css)
        self.assertIn("--hl-kn-fw:400", css)
        self.assertNotIn("--hl-pa-fs:normal", css)
        # a child the palette lacks takes the parent's color and flags as they are
        self.assertNotIn("--hl-kfn-fs", css)

    def test_render_document_embeds_theme(self):
        cells = [{"cell_type": "markdown", "source": "# Hi"}]
        css = render.theme_css({"mode": "dark", "colors": {"bg": "#101010"}})
        for export in (False, True):
            doc = render.render_document(cells, title="t", export=export, theme=css)
            self.assertIn(f'<style id="theme">{css}</style>', doc)
        auto = render.render_document(cells, title="t")
        self.assertIn('<style id="theme"></style>', auto)
        # the auto theme keeps the browser's link colors
        self.assertNotRegex(auto, r"[}\s]a\{color")


if __name__ == "__main__":
    unittest.main()
