import os
import sys
import unittest
from unittest import mock

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

import render  # noqa: E402

CELLS = [{"cell_type": "code", "source": "x = 1"}, {"cell_type": "markdown", "source": "# T"}]


class SyncLayerTests(unittest.TestCase):
    def test_layer_is_inlined_into_the_live_page_with_the_nonce(self):
        layer = render._sync_js()
        if not layer:
            self.skipTest("python/sync.js is not present")
        live = render.render_document(CELLS, title="t", token="tok", nonce="n0nce")
        self.assertIn(f'<script nonce="n0nce">{layer}</script>', live)
        self.assertIn("self.Y", layer)
        for action in ('"scroll"', '"click"', '"focus"', '"dblclick"'):
            self.assertIn(action, layer)
        exported = render.render_document(CELLS, title="t", export=True)
        self.assertNotIn("self.Y", exported)
        self.assertNotIn(".on{", exported)

    def test_page_without_the_layer_keeps_the_core_script_only(self):
        with mock.patch.object(render, "_sync_js", return_value=""), mock.patch.object(
            render, "_frames_js", return_value=""
        ):
            live = render.render_document(CELLS, title="t", token="tok", nonce="n0nce")
        self.assertEqual(live.count("<script"), 1)
        self.assertEqual(live.count('<script nonce="n0nce">'), 1)
        self.assertNotIn("{{SYNC_JS}}", live)


if __name__ == "__main__":
    unittest.main()
