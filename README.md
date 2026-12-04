# ipynb-peek.nvim

> Fork of [AmaneKai/ipynb-peek.nvim](https://github.com/AmaneKai/ipynb-peek.nvim). It adds outputs in the buffer, markdown cells, two-way scroll sync with the preview and a kernel per notebook.

Zero-bloat, single-plugin Neovim `.ipynb` runner, live SSR preview, and static Python AST dataflow/stale-cell engine — engineered to run smoothly on 15-year-old hardware (2 GB RAM, dual-core CPU, no WebGL, any terminal).

- **Zero Node.js / npm / bundlers** — pure Lua + Python 3 stdlib backend.
- **Zero Neovim runtime dependencies** — native pure-Lua `.ipynb` ↔ `# %%` `BufReadCmd`/`BufWriteCmd` (no `jupytext.vim` or `jupytext` CLI).
- **Zero extra Python packages** — uses Python 3 stdlib + the `jupyter_client`/`ipykernel` you already have (optional `pygments` & `latex2mathml` with clean built-in fallbacks).
- **Featherweight frontend (about 16 KB vanilla JS)** — Server-Sent Events (`EventSource`) + server-side rendered HTML + CSS `prefers-color-scheme` and `@media print`.
- **Static AST stale-cell & DAG engine** — highlights stale cells live as you type, clears staleness automatically on undo, runs minimal upstream/downstream slices, and audits notebooks for out-of-order execution.

## Screenshots

Markdown and code cells in the buffer, with the output under its cell:

![A notebook in Neovim with a rendered markdown cell and two code cells, one with its output](https://raw.githubusercontent.com/marek-ryan/ipynb-peek.nvim/assets/screenshots/notebook-cells.png)

Table output and a plot drawn inline (through snacks.nvim):

![Table output and an inline plot under their cells](https://raw.githubusercontent.com/marek-ryan/ipynb-peek.nvim/assets/screenshots/notebook-plot.png)

How the browser preview looks next to Neovim, scrolled in sync:

![Neovim on the left and the browser preview on the right, both at the same cell](https://raw.githubusercontent.com/marek-ryan/ipynb-peek.nvim/assets/screenshots/preview-side-by-side.png)

The screenshots are from my own setup. The cell frames and colors come from my Neovim config on top of the plugin's options.

## Installation

### lazy.nvim

```lua
{ "marek-ryan/ipynb-peek.nvim", opts = {} }
```

No build step, no external plugin dependencies, no `node_modules`.

## Architecture

```text
  ┌──────────────────────────┐        stdio NDJSON        ┌──────────────────────────────┐
  │         Neovim           │ ◄────────────────────────► │      python/server.py        │
  │                          │                            │  ThreadingHTTPServer + SSE   │
  │  ipynb.lua (BufReadCmd / │  render / sync / execute   │  dag.py   (AST dataflow)     │
  │             BufWriteCmd) │  dag_query / export        │  render.py (SSR HTML/MD)     │
  │  cells.lua / status.lua  │  cell_outputs / dag_status │  jupyter_client (lazy)       │
  └──────────────────────────┘                            └──────────────┬───────────────┘
                                                                         │ SSE + SSR HTML
                                                                         ▼
                                                                Any browser (~16 KB JS)
```

## Configuration

All fields are optional; defaults shown below:

```lua
require("ipynb-peek").setup({
  python = nil,              -- explicit Python binary path (defaults to python3 / python)
  debounce_ms = 60,
  cursor_debounce_ms = 50,   -- cursor and scroll position go out at most this often
  line_sync = "both",        -- "forward": nvim moves the preview only; "off" (or false): cell, not line
  sync_debounce_ms = 150,
  startup_timeout_ms = 10000,
  start_on_run = false,      -- a run with no session starts one without the preview (see below)
  new_cell_on_advance = false, -- run and advance on the last cell appends an empty code cell (see below)
  inline_status = true,      -- sign-column icons (● ✓ ✗ ! ~) + virtual text ("[2] 0.4s  ⚠ stale (← #1: lr)", "not completed")
  theme = "auto",            -- "nvim": page and code colors from the colorscheme (see below)
  theme_colors = {},         -- theme = "nvim" colors, e.g. { bg = "#1e2127" } for a transparent Normal
  browser = "default",       -- "default" (vim.ui.open), "app" (own window), { "surf" } or { "chromium", "--app={url}" } (custom command), or false (headless/SSH)
  app_browser = nil,         -- executable for browser = "app"; nil picks brave, chromium or google-chrome
  copy_url = false,          -- with browser = false, also copy the URL over OSC 52 (works through SSH)
  port = nil,                -- fixed preview port; nil picks a random free one
  text_objects = {},         -- false to disable; defaults: ic/ac, ]c/[c, ]e/[e, ]s/[s
  markdown = {
    enable = false,          -- markdown cells read as markdown in the buffer (see below)
    conceal_prefix = true,   -- hide the leading "# " (shown on the cursor line)
  },
  output = {
    enable = false,          -- cell outputs as virtual lines under code cells (see below)
    max_lines = 12,          -- rows per output block; one "... N more lines" row stands for the rest
    images = "placeholder",  -- "inline" draws PNGs in kitty/ghostty, tmux included (needs snacks.nvim)
    image_lines = 20,        -- rows an inline image takes at most
    gutter = "│ ",           -- drawn before every row of a block
    header = false,          -- function(width, info) for a row above each block (see below)
    fill = false,            -- pad rows to the window width under IpynbPeekOutputBlock (see below)
    gap = 0,                 -- blank rows between a cell's last line and its block, in IpynbPeekOutputGap
    edge = false,            -- { text, hl_group } or function(info) closing every row on the right (see below)
    margin = 0,              -- columns left free at the right of every block (see below)
  },
  keymaps = {                -- false to disable all; set one to false to drop it
    open = "<leader>jo",
    start = "<leader>jS",
    close = "<leader>jc",
    run_cell = "<leader>jr",
    run_cell_advance = "<leader>jn",
    run_all = "<leader>jR",
    run_affected = "<leader>ja",
    run_slice = "<leader>js",
    deps = "<leader>jd",
    audit = "<leader>jA",
    restart_kernel = "<leader>jK",
    interrupt_kernel = "<leader>ji",
    next_cell = "<leader>jj",
    prev_cell = "<leader>jk",
    goto_cell = "<leader>jg",
    toggle_output = "<leader>jt",
    open_output = "<leader>jv",
  },
})
```

### Without the preview

`:IpynbPeekStart` starts the session for the notebook (the server; the kernel follows on the first run) without opening the preview. Cells run as usual: the sign column and virtual text show their status, and outputs are saved with the notebook. `:IpynbPeekOpen` on the running session opens the preview at any time (with `browser = false` it notifies the URL) and keeps the kernel state; `:IpynbPeekClose` stops both. `input()` and `getpass` prompts show in Neovim, and in the preview too when it is open; the first answer wins.

With `start_on_run = true`, the first run command (run cell, run and advance, run all, run affected, run slice) on a notebook without a session starts one the same way and runs once the server is up. Runs issued while a session starts wait for it and go out in order, each with its cell's text as it was when you ran it; a run whose cell was deleted is skipped. A failed or timed-out start drops them with the error.

`:IpynbPeekRunCellAndAdvance` on a markdown, raw or empty code cell only moves to the next cell, with or without a session, so one key steps through the notebook. With `new_cell_on_advance = true`, the same command on the last cell appends an empty code cell and moves into it. An empty last cell does not get another one.

### Preview window

`browser = "app"` opens the preview as its own window (no tabs or URL bar) in the first installed Chromium-family browser, on a dedicated profile under `stdpath("state")/ipynb-peek/browser`, so it never joins your everyday browser session. `:IpynbPeekOpen` on a running session brings the window back if you closed it and leaves an open one alone; `:IpynbPeekClose` and quitting Neovim close it. If the browser exits with an error, the notification carries the preview URL.

On Wayland the window class is `<browser>-127.0.0.1__-ipynb-peek` (e.g. `brave-127.0.0.1__-ipynb-peek`), stable across ports, so a compositor rule can place it. Hyprland:

```
windowrule {
  name = ipynb-peek preview
  float = on
  no_initial_focus = on
  size = (monitor_w*0.4) (monitor_h*0.9)
  move = (monitor_w*0.59) (monitor_h*0.05)
  match:class = ^.+-127\.0\.0\.1__-ipynb-peek$
}
```

The browser belongs to whichever Neovim started that profile first. A second Neovim's preview opens as a window of that browser and closes with it; while that browser runs, `:IpynbPeekOpen` in the second Neovim does not open another window, so after closing it there, run `:IpynbPeekClose` before reopening.

The launch URL, token included, stays in the browser's command line (`/proc/PID/cmdline`) while the window is open, readable by other local users unless `/proc` is mounted with `hidepid`. The token grants the preview, images under the git root, kernel interrupt and input, and moving the cursor or opening a readable file in Neovim, so avoid `"app"` on shared hosts.

### Remote (SSH)

Set a fixed `port` and `browser = false` (e.g. `browser = not vim.env.SSH_TTY and "app"`, which gives `false` over SSH), then forward that port from your local machine:

```sh
ssh -L 8899:127.0.0.1:8899 host
```

`:IpynbPeekOpen` notifies `http://127.0.0.1:8899/?token=...`; open it in the local browser. With `copy_url = true` the URL also lands in the local clipboard over OSC 52, if the terminal allows it. Use the same port on both ends: the server only accepts `127.0.0.1:PORT` and `localhost:PORT` as the `Host`, and every request still needs the token. A taken port fails the open with a clear error instead of falling back to a random one.

### Several notebooks

Every notebook gets its own session: its own server process and kernel, so several notebooks run at the same time and each keeps its own variables. Each one costs a Python server and a kernel in memory, and with `browser = "app"` a browser process.

Commands act on the notebook in the current buffer. `:IpynbPeekClose` stops that notebook's session only. From a buffer that is not a notebook it stops the only session; while several run, it warns and points to `:IpynbPeekCloseAll`. `:IpynbPeekCloseAll` stops them all, as quitting Neovim does; deleting a notebook's buffer stops its session. With `start_on_run = true`, a run in a notebook without a session starts that notebook's own.

With a fixed `port`, the first session gets `port` and each further one the next free slot (`port + 1`, `port + 2`, ...). A closed notebook frees its slot, and the next session to start reuses it. Over SSH, forward one port per notebook: `ssh -L 8899:127.0.0.1:8899 -L 8900:127.0.0.1:8900 host`.

With `browser = "app"` every notebook gets its own preview window. The first uses the profile under `stdpath("state")/ipynb-peek/browser`, the next ones `browser-2`, `browser-3` and so on beside it, all with the same window class. `:IpynbPeekClose` closes only that notebook's window.

While more than one notebook runs, messages from a session (execute errors, server output, a server that exits) start with the notebook's file name. `:checkhealth ipynb-peek` lists the running sessions.

### Files that are not notebooks

A `.ipynb` that cannot be read as a notebook opens as its raw text (filetype `json`) with saving off, and the plugin commands refuse to run on it; fix the file and reload it. `:w >>` and range writes to a `.ipynb` are refused, and a notebook you cannot write opens readonly.

### Markdown cells in the buffer

With `markdown.enable`, the `# ` lines of `# %% [markdown]` cells are parsed as
markdown: headings, emphasis, links, lists and inline code get markdown
highlighting, plain text loses the comment color, and the `# ` prefix is
concealed (`conceallevel=2` for `.ipynb` windows). The prefix shows again on the
cursor line as far as `concealcursor` allows (the default `""` shows it in every
mode). Code-cell comments are untouched, and the buffer text and the saved
notebook do not change. Needs the `python`, `markdown` and `markdown_inline`
treesitter parsers (`html` for HTML blocks) and treesitter highlighting on the
buffer. The injection goes only into the parser of each notebook buffer, set up
when the notebook is read, so call `setup()` at startup; turning it off again
takes a restart.

- The cells use the markdown grammar under the name `ipynb_markdown` and their
  HTML blocks the html grammar as `ipynb_html`. Both inherit the highlights and
  injections of their grammar but have no folds query, so treesitter folds
  (`vim.treesitter.foldexpr()`) stay those of the Python code; only fenced code
  blocks fold like their language, inside the cell. Highlight groups such as
  `@markup.heading.1.ipynb_markdown` link to the colorscheme's `.markdown` and
  `.html` variants.
- All markdown cells form one combined document. A construct left open in one
  cell (a ``` fence without its closing fence, `<!--` without `-->`, `<pre>`,
  `<script>` or `<style>` blocks, indented code) carries on into the later
  markdown cells until it closes, and briefly does so while typing a fence.
  Code cells keep their own highlighting with most colorschemes; one that colors
  `@markup.raw.block` itself also tints the code cells such a construct spans.
- The combined trees span the code cells between markdown cells, so they are
  registered as comment parsers with nvim-treesitter's `indentexpr`, which
  would otherwise indent code-cell lines by the markdown tree.
- Each edit in a notebook rescans its tree for injections: about 6 ms per
  keystroke on a 400-line notebook, against 2 ms without the feature.

[render-markdown.nvim](https://github.com/MeanderingProgrammer/render-markdown.nvim)
renders the cells with handlers for `ipynb_markdown` and `ipynb_html` and
`python` in its `file_types`; the `ignore` hook keeps it off plain `.py` files
(`nested` must stay at its default `true`):

```lua
require("render-markdown").setup({
  file_types = { "markdown", "python" },
  ignore = function(buf)
    return vim.bo[buf].filetype == "python"
      and not vim.api.nvim_buf_get_name(buf):match("%.ipynb$")
  end,
  custom_handlers = {
    ipynb_markdown = {
      parse = function(ctx)
        return require("render-markdown.handler.markdown").parse(ctx)
      end,
    },
    ipynb_html = {
      parse = function(ctx)
        return require("render-markdown.handler.html").parse(ctx)
      end,
    },
  },
})
```

### Outputs in the buffer

With `output.enable`, each code cell's outputs show under its last non-blank
line as virtual lines behind a `gutter`, `│ ` by default: saved outputs as soon
as the notebook opens, new ones while a cell runs (see
[Outputs of a running cell](#outputs-of-a-running-cell)). No session is needed
to see saved ones, and the buffer text and the saved file never change. While you
type on a blank line below a cell's code in Insert mode, the block stays under
that line.

- stdout is plain text, stderr is in `IpynbPeekOutputStderr`, and an error is
  its traceback in `IpynbPeekOutputError`, led by `ename: evalue` when the
  traceback does not already end in that line. ANSI colors are stripped, and
  carriage returns and backspaces replay the way a terminal does, so a progress
  bar shows its final state.
- A rich output shows one representation: `text/markdown` (headings and code
  fences highlighted), then an image, then `text/plain`. An image is one line,
  `[image/png 640x480: open the preview]`, and HTML or another rich type is
  `[html output: open the preview]` when it has no `text/plain`, or only
  Python's default repr such as `<IPython.core.display.HTML object>`.
- With `images = "inline"`, a PNG output is drawn as the image itself, scaled
  down to the window's text width and `image_lines` rows, aspect ratio kept and
  never scaled up. It uses the kitty graphics protocol with Unicode
  placeholders, so the image is text in the block: it scrolls, moves with
  edits and goes away with the block, inside tmux too (with
  `set -g allow-passthrough on`). It needs kitty or ghostty, `termguicolors`
  and [snacks.nvim](https://github.com/folke/snacks.nvim), which detects the
  terminal and writes the escape sequences; anywhere else, and for JPEG, GIF
  and SVG, the placeholder line stays. Image rows are not counted toward
  `max_lines`: text rows are capped as before and every image shows whole, at
  its place among them. A tmux client attaching from a new terminal window
  gets the images again when Neovim sees the focus (`set -g focus-events on`).
  Images are cached as files under
  `stdpath("cache")/ipynb-peek/images`, removed when the buffer is wiped or
  Neovim exits.
- Lines wrap at word boundaries to the window's text width, less `margin`, and
  re-wrap when the
  window resizes. With the notebook in several windows, the current one sets
  the width, or the first one when the notebook is not current.
- A block takes at most `max_lines` rows. Longer output keeps its first rows
  and ends in `... N more lines: <leader>jv`; an error keeps its last rows,
  under `... N earlier lines: <leader>jv`. N counts output lines, not wrapped
  rows: those with no row shown. When only the rest of a wrapped line is cut,
  the row reads `... more: <leader>jv`. While a cell runs, its block keeps
  the last rows of all its output, so output that keeps coming stays in view,
  and goes back to the first rows when the cell finishes.
- `:IpynbPeekOutputOpen` opens the whole output of the cell under the cursor in
  a scratch split named `cell N output`, as plain text (markdown filetype when
  all of it is markdown) to read, search and yank. The split wraps at word
  boundaries and has no sign, fold or color column and no relative numbers;
  `q` closes it.
- Blocks move with edits at once and stay under their cell's code.
  A cell shows the outputs a save would write for it: matched by source
  and position, the way the save matches them.
- `:IpynbPeekOutput on|off|toggle` switches the blocks for the current notebook.
- `header` draws a row above each block, such as a labeled rule. It is a
  function of the window's text width and `{ cell, execution_count, running }`
  that returns a string or a list of `{ text, hl_group }` chunks, or nil for no
  row; text without a group is in `IpynbPeekOutputHeader`. The row is not
  counted in `max_lines`.

  ```lua
  header = function(width, info)
    local label = info.execution_count and (" out [" .. info.execution_count .. "] ") or " out "
    return "──" .. label .. string.rep("─", width - 2 - #label)
  end,
  ```
- `fill = true` pads every row of a block to the window's text width, the
  header and image rows included, and draws `IpynbPeekOutputBlock` over it, so
  a background on that group shows as a solid band. The image cells themselves
  keep their own colors.

  ```lua
  vim.api.nvim_set_hl(0, "IpynbPeekOutputBlock", { bg = "#161b22" })
  ```
- `edge` ends every row of a block in a `{ text, hl_group }` chunk, in the
  window's last text column: gap, header, text, `... N more lines` and image
  rows alike. The rows are padded up to it, also without `fill`, and wrap,
  header and images get its width less. It keeps its own group, not the block
  band; without one it is in `IpynbPeekOutputGutter`. As a function it gets
  `{ bufnr, cell, row }`, `row` the 1-based line the block hangs under, and
  returns a chunk or nil for no edge on that cell.
  `require("ipynb-peek.output").restyle(bufnr)` asks it again for every block
  without parsing the buffer: a new highlight is applied in place, with no
  re-wrap and no image sent, and a new or removed edge redraws the block.

  ```lua
  edge = { "│", "IpynbPeekOutputGutter" },
  ```
- `margin` leaves that many columns free at the right of every block, such as
  the last column when a scrollbar is drawn there. Blocks wrap, fill and place
  their `edge` that much short of the window's text width: gap, header, text,
  `... N more lines` and image rows alike.
- Highlight groups are default links a colorscheme can override:
  `IpynbPeekOutput`, `IpynbPeekOutputGutter`, `IpynbPeekOutputStderr`,
  `IpynbPeekOutputError`, `IpynbPeekOutputHeading`, `IpynbPeekOutputCode`,
  `IpynbPeekOutputPlaceholder`, `IpynbPeekOutputMore` and
  `IpynbPeekOutputHeader`; `IpynbPeekOutputBlock` and `IpynbPeekOutputGap`
  are empty.
- Opening a 1.2 MB notebook of 200 cells, 150 of them with outputs, takes about
  27 ms instead of 14 ms. Only the rows a block can show are wrapped, so a
  1.3 MB output line re-wraps on a resize in under 20 ms.

### Scroll sync

The preview follows the cursor line, not only its cell. The line (code) or block (markdown) under the cursor sits at the same height in the page as the cursor in the Neovim window, and it follows `<C-e>`/`<C-y>` and `zz`/`zt`/`zb` too. Markdown lines inside a paragraph map to the paragraph's first line. If you scroll the page yourself, edits leave it there until the cursor moves again.

`python/sync.js` adds eased scrolling, interpolation inside paragraphs and between anchors, a highlight on the cursor line, and a one-second hands-off after you scroll the page yourself. Delete it and the page falls back to the plain jump.

With `line_sync = "both"` (the default) the sync also runs the other way. Scroll the page and the line at the cursor's height in the Neovim window becomes the cursor line, at the same height. Click a code line or markdown block and the cursor jumps there, at the height you clicked as far as `scrolloff` allows. Clicks on links, buttons and outputs and text selections are left alone, and a double click moves the cursor once, on its first click (see below). Any scroll the page did not make itself counts as yours, so a find-in-page jump moves the cursor too. The cursor only follows in normal mode. `:IpynbPeekSync off|forward|both` switches the mode for every open preview.

### Double click to edit

A double click on a code line or markdown block, or on an output for its cell's first code line, brings the notebook up in Neovim under every `line_sync` setting. The cursor goes to that line as a click puts it, and the window that shows the notebook becomes current, in another tabpage too; a notebook on no window opens in the current one, or in a normal window when the current one floats. An insert begun in another buffer ends there. On the command line, at a prompt or with an operator pending nothing moves. Double clicks on links, buttons and form fields do nothing, and a double-click drag still selects words. The request waits 300 ms for a third press, so a triple click only selects its paragraph.

Neovim cannot raise its own terminal, so the plugin then fires `User IpynbPeekFocus` with `data = { bufnr, cell, line }` (1-based cell, buffer line) for your config to do it. Kitty on Hyprland 0.57, outside tmux:

```lua
vim.api.nvim_create_autocmd("User", {
  pattern = "IpynbPeekFocus",
  callback = function()
    local kitty = vim.env.KITTY_PID
    if kitty and vim.env.HYPRLAND_INSTANCE_SIGNATURE and not vim.env.SSH_TTY then
      vim.system({ "hyprctl", "dispatch", ('hl.dsp.focus({ window = "pid:%s" })'):format(kitty) })
    end
  end,
})
```

Inside tmux, switch the most recent client to `$TMUX_PANE` first and raise the window that hosts that client.

### Theme

With `theme = "nvim"` the preview takes its colors from the colorscheme: background and text from `Normal`, code tokens from the treesitter and syntax groups (`@keyword`, `@string`, `@function.builtin`, `Comment`...), markdown headings from `@markup.heading.N.markdown`, plus the matching light or dark scrollbars from `background`. A `:colorscheme` change repaints the open page, and exports keep the colors.

Pygments token classes map onto the groups. Where pygments is coarser than treesitter the page tags the tokens itself: brackets, calls and constructors, parameters and keyword arguments, `.`, `None`, `as` in imports and the keyword kinds (`@keyword.function`, `@keyword.return`, `@keyword.conditional`...). Names follow the treesitter naming conventions too: `ALL_CAPS` as `@constant`, `CamelCase` as `@type`. Captures that need the syntax tree, such as names inside f-string braces or IPython `!` lines, can still differ.

A transparent colorscheme leaves `Normal` without a background. The page then uses a stock dark (or light) one; `theme_colors = { bg = "#rrggbb" }` sets it to match your terminal, and only fills in while `Normal` has no background of its own. Every other palette key is forced: `fg`, `surface`, `code_bg`, `border`, `muted`, `accent`, `link`, `h1`-`h6` and the pygments classes (`k`, `s`, `c`, `nf`...). Put keys under `dark = {...}` or `light = {...}` to apply them on that `background` only. Values must be `"#rrggbb"`; others are dropped with a warning.

### Outputs of a running cell

Neovim gets a cell's outputs while it runs, not only when it finishes: prints, displays, errors, `clear_output` and display handle updates, also those that land in other cells. A fast stream is batched to at most one update per cell every 100 ms, and the last one goes out as soon as the cell finishes. Each update resends all of the cell's outputs, so once a cell holds more than about 200 KB of output its updates come further apart. The buffer counts as modified from the first update, so a `:w` during a long run saves the outputs so far.

## Commands & Motions

| Command | Default Keymap | Description |
| --- | --- | --- |
| `:IpynbPeekOpen` | `<leader>jo` | Open the preview, starting the session if needed |
| `:IpynbPeekStart` | `<leader>jS` | Start the session (server and kernel) without the preview |
| `:IpynbPeekClose` | `<leader>jc` | Stop the notebook's server and kernel cleanly and close its preview |
| `:IpynbPeekCloseAll` | — | Stop every notebook's session and close their previews |
| `:IpynbPeekRunCell` | `<leader>jr` | Execute the code cell under the cursor (an empty cell runs nothing) |
| `:IpynbPeekRunCellAndAdvance` | `<leader>jn` | Execute current cell and advance to next cell; on a markdown or raw cell only advance |
| `:IpynbPeekRunAll` | `<leader>jR` | Run all code cells top-to-bottom (skips `tags=["skip-run-all"]`) |
| `:IpynbPeekRunAffected` | `<leader>ja` | Run current cell plus all transitive downstream dependents |
| `:IpynbPeekRunSlice` | `<leader>js` | Run the minimal upstream dependency slice for the current cell |
| `:IpynbPeekDeps` | `<leader>jd` | Inspect upstream producers & downstream consumers (`<CR>` jumps) |
| `:IpynbPeekAudit` | `<leader>jA` | Audit reproducibility (stale, out-of-order, unrun deps, late defs) |
| `:IpynbPeekRestartKernel` | `<leader>jK` | Restart the Jupyter kernel and wait for the new one; cells it cut off are marked not completed |
| `:IpynbPeekInterruptKernel` | `<leader>ji` | Interrupt the running execution |
| `:IpynbPeekNextCodeCell` | `<leader>jj` | Jump to next code cell (accepts count) |
| `:IpynbPeekPreviousCodeCell` | `<leader>jk` | Jump to previous code cell (accepts count) |
| `:IpynbPeekGotoCell [n]` | `<leader>jg` | Jump to 1-based cell number |
| `:IpynbPeekOutput [on\|off\|toggle]` | `<leader>jt` | Show or hide cell outputs in the buffer; no argument toggles |
| `:IpynbPeekOutputOpen` | `<leader>jv` | Open the full output of the cell under the cursor in a split |
| `:IpynbPeekSync [off\|forward\|both]` | — | Set the scroll sync direction; no argument shows it |
| `:IpynbPeekOutline` | — | Floating outline of headings & code cells with status/stale icons |
| `:IpynbPeekVariables` | — | Floating table of kernel variables (not while a cell runs) |
| `:IpynbPeekSelectKernel` | — | Switch Jupyter kernel via `vim.ui.select` |
| `:IpynbPeekExport {html\|report\|pdf} [path]` | — | Export standalone HTML/report directly from Python or open print dialog |

### Cell Text-Objects & Motions

- `ic` / `ac` — inside / around current cell
- `]c` / `[c` — next / previous cell marker
- `]e` / `[e` — next / previous errored cell
- `]s` / `[s` — next / previous stale cell

### Statusline

```lua
require("lualine").setup({
  sections = {
    lualine_x = {
      { require("ipynb-peek.statusline").kernel_status, cond = require("ipynb-peek.statusline").is_active },
    },
  },
})
```

Displays `● python3 (busy: 2.1s)`, `○ python3 (idle)`, `○ python3 (idle, 2 stale)`, `◌ python3 (starting)`, or `◌ python3 (not started)`. A notebook's window shows that notebook's kernel; other windows show the notebook used last.

## Honest Limitations of Static AST Analysis

`python/dag.py` uses Python's stdlib `ast` module with full lexical scoping (functions, classes, closures, `global`, comprehensions, imports, and common in-place mutations including `inplace=True`). Because analysis is static and zero-overhead:

- Dynamic bindings (`exec`, `eval`, `globals()[k] = v`, `from mod import *`) cannot be resolved statically.
- External side effects (files written to disk, database mutations, RNG state, environment variables) are not tracked as symbol edges.
- Aliased object references (`b = a; b.append(1)`) attribute the mutation to `b`, not `a`.

When you need a guaranteed clean-slate check, run `:IpynbPeekRestartKernel` + `:IpynbPeekRunAll`.

## Development & Tests

```sh
make testlua   # Neovim headless plenary.nvim tests
make testpy    # Python stdlib unit & HTTP/SSE/stdio tests
make teste2e   # Real ipykernel end-to-end execution + DAG tests
make testsync  # Scroll sync in headless Chromium (uv, chromium; PYTHON needs jupyter_client)
```

## License

MIT - see [LICENSE](LICENSE).
