local cells = require("ipynb-peek.cells")

local function make_buffer(lines)
  local bufnr = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, lines)
  return bufnr
end

describe("cells.parse", function()
  it("returns an empty table for a buffer with no `# %%` markers", function()
    local bufnr = make_buffer({ "import numpy as np", "np.array([1, 2, 3])" })
    assert.are.same({}, cells.parse(bufnr))
  end)

  it("parses a single code cell running to the end of the buffer", function()
    local bufnr = make_buffer({ "# %%", "1 + 1" })
    local parsed = cells.parse(bufnr)
    assert.are.equal(1, #parsed)
    assert.are.same({
      start_line = 1,
      end_line = 2,
      cell_type = "code",
      tags = {},
      editable = true,
      deletable = true,
    }, parsed[1])
  end)

  it("supports `#%%` without a space", function()
    local bufnr = make_buffer({ "#%%", "x = 1", "#%% [markdown]", "# hi" })
    local parsed = cells.parse(bufnr)
    assert.are.equal(2, #parsed)
    assert.are.equal("code", parsed[1].cell_type)
    assert.are.equal("markdown", parsed[2].cell_type)
  end)

  it("does NOT split cells on `# %%timeit` or `# %%bash`", function()
    local bufnr = make_buffer({ "# %%", "# %%timeit", "x = 1", "# %%bash", "y = 2" })
    local parsed = cells.parse(bufnr)
    assert.are.equal(1, #parsed)
    assert.are.equal(1, parsed[1].start_line)
    assert.are.equal(5, parsed[1].end_line)
  end)

  it("splits multiple cells at each `# %%` marker", function()
    local bufnr = make_buffer({ "# %%", "1 + 1", "# %%", "2 + 2" })
    local parsed = cells.parse(bufnr)
    assert.are.equal(2, #parsed)
    assert.are.equal(1, parsed[1].start_line)
    assert.are.equal(2, parsed[1].end_line)
    assert.are.equal(3, parsed[2].start_line)
    assert.are.equal(4, parsed[2].end_line)
  end)

  it("detects `# %% [markdown]` and `# %% [raw]` markers", function()
    local bufnr = make_buffer({ "# %% [markdown]", "# hello", "# %% [raw]", "# raw" })
    local parsed = cells.parse(bufnr)
    assert.are.equal("markdown", parsed[1].cell_type)
    assert.are.equal("raw", parsed[2].cell_type)
  end)

  it("ignores buffer content before the first marker", function()
    local bufnr = make_buffer({ "# a leading comment", "# %%", "code" })
    local parsed = cells.parse(bufnr)
    assert.are.equal(1, #parsed)
    assert.are.equal(2, parsed[1].start_line)
  end)

  it("parses mixed-quote tags in order without bogus apostrophe splits", function()
    local bufnr = make_buffer({ [=[# %% tags=["a'b", 'second', "third"]]=], "1 + 1" })
    local parsed = cells.parse(bufnr)
    assert.are.same({ "a'b", "second", "third" }, parsed[1].tags)
  end)

  it("reads back the tags a saved notebook's marker carries", function()
    local tag_sets = {
      { "a]b", "c" },
      { "line\nbreak", "tab\there", 'say "hi"', "back\\slash", "a/b", "caf\u{e9}", "x'y" },
      { "editable=false", "deletable=false" },
    }
    for _, tags in ipairs(tag_sets) do
      local lines = require("ipynb-peek.ipynb").to_lines({
        cells = { { cell_type = "code", metadata = { tags = tags }, source = "1" } },
      })
      local parsed = cells.parse_lines(lines)
      assert.are.same(tags, parsed[1].tags, lines[1])
      assert.is_true(parsed[1].editable)
      assert.is_true(parsed[1].deletable)
    end
  end)

  it("enforces word boundaries for editable=false and deletable=false", function()
    local bufnr = make_buffer({
      "# %% uneditable=false undeletable=false",
      "1",
      "# %% deletable=false editable=false",
      "2",
    })
    local parsed = cells.parse(bufnr)
    assert.is_true(parsed[1].editable)
    assert.is_true(parsed[1].deletable)
    assert.is_false(parsed[2].editable)
    assert.is_false(parsed[2].deletable)
  end)

  it("reuses a parsed snapshot until changedtick advances and can invalidate", function()
    local bufnr = make_buffer({ "# %%", "1 + 1" })
    local first = cells.parse(bufnr)
    assert.is_true(rawequal(first, cells.parse(bufnr)))

    vim.api.nvim_buf_set_lines(bufnr, 2, 2, false, { "# %%", "2 + 2" })
    local updated = cells.parse(bufnr)
    assert.is_false(rawequal(first, updated))
    assert.are.equal(2, #updated)

    cells.invalidate(bufnr)
    assert.is_false(rawequal(updated, cells.parse(bufnr)))
  end)

  it("keeps one snapshot per buffer, so two buffers do not evict each other", function()
    local a = make_buffer({ "# %%", "1" })
    local b = make_buffer({ "# %%", "2", "# %%", "3" })
    local parsed_a = cells.parse(a)
    local parsed_b = cells.parse(b)
    assert.is_true(rawequal(parsed_a, cells.parse(a)))
    assert.is_true(rawequal(parsed_b, cells.parse(b)))
    assert.are.equal(2, #cells.parse(b))

    cells.invalidate(a)
    assert.is_false(rawequal(parsed_a, cells.parse(a)))
    assert.is_true(rawequal(parsed_b, cells.parse(b)))

    local kept_b = cells.parse(b)
    cells.invalidate()
    assert.is_false(rawequal(kept_b, cells.parse(b)))
  end)
end)

describe("cells navigation helpers", function()
  it("resolves cell_index_at, cell_after, and cell_before", function()
    local bufnr = make_buffer({ "# leading", "# %%", "1", "# %%", "2", "# %%", "3" })
    local parsed = cells.parse(bufnr)

    assert.is_nil(cells.cell_index_at(parsed, 1))
    local idx, cell = cells.cell_index_at(parsed, 5)
    assert.are.equal(1, idx)
    assert.are.equal("code", cell.cell_type)
    assert.are.same(parsed[3], cells.cell_after(parsed, 1))
    assert.is_nil(cells.cell_after(parsed, 2))
    assert.are.same(parsed[1], cells.cell_before(parsed, 1))
    assert.is_nil(cells.cell_before(parsed, 0))
  end)
end)

describe("cells.source and display_source", function()
  it("preserves comments like `# !TODO` and `# ?why` verbatim (no magic mangling)", function()
    local bufnr = make_buffer({
      "# %%",
      "# !TODO: fix this",
      "# ?why does this work",
      "x = 1",
    })
    local parsed = cells.parse(bufnr)
    local expected = "# !TODO: fix this\n# ?why does this work\nx = 1"
    assert.are.equal(expected, cells.source(bufnr, parsed[1]))
  end)

  it("trims a single trailing blank inter-cell separator before another cell", function()
    local bufnr = make_buffer({ "# %%", "a = 1", "", "# %%", "b = 2", "" })
    local parsed = cells.parse(bufnr)
    assert.are.equal("a = 1", cells.source(bufnr, parsed[1]))
    -- Last cell preserves its own trailing blank line
    assert.are.equal("b = 2\n", cells.source(bufnr, parsed[2]))
  end)

  it("strips `# ` comment prefixes in markdown and raw cells", function()
    local bufnr = make_buffer({
      "# %% [markdown]",
      "# # Title",
      "#",
      "# paragraph",
      "",
      "# %% [raw]",
      "# raw text",
    })
    local parsed = cells.parse(bufnr)
    assert.are.equal("# Title\n\nparagraph", cells.display_source(bufnr, parsed[1]))
    assert.are.equal("raw text", cells.display_source(bufnr, parsed[2]))
  end)
end)

describe("cells.line_in_cell", function()
  it("returns the cell index, the offset from the marker and the body length", function()
    local parsed =
      cells.parse_lines({ "# leading", "# %%", "a = 1", "b = 2", "", "# %% [markdown]", "# text" })

    assert.is_nil(cells.line_in_cell(parsed, 1))
    assert.are.same({ 0, 0, 3 }, { cells.line_in_cell(parsed, 2) })
    assert.are.same({ 0, 2, 3 }, { cells.line_in_cell(parsed, 4) })
    assert.are.same({ 1, 1, 1 }, { cells.line_in_cell(parsed, 7) })
  end)
end)

describe("cells.code_end", function()
  local lines = { "# %%", "x = 1", "  ", "", "# %%", "", "", "# %%" }
  local parsed = cells.parse_lines(lines)

  it("ends on the last body row with text, or the last row of a blank body", function()
    assert.are.equal(2, cells.code_end(lines, parsed[1]))
    assert.are.equal(7, cells.code_end(lines, parsed[2]))
    assert.are.equal(8, cells.code_end(lines, parsed[3]))
  end)

  it("ends on a hold row below the code inside the cell", function()
    assert.are.equal(3, cells.code_end(lines, parsed[1], 3))
    assert.are.equal(4, cells.code_end(lines, parsed[1], 4))
    for _, hold in ipairs({ 1, 2, 5 }) do
      assert.are.equal(2, cells.code_end(lines, parsed[1], hold))
    end
    assert.are.equal(7, cells.code_end(lines, parsed[2], 6))
  end)
end)

describe("cells.held_row", function()
  local real_get_mode = vim.api.nvim_get_mode

  after_each(function()
    vim.api.nvim_get_mode = real_get_mode
  end)

  it("is the blank cursor row of the current buffer while Insert mode is on", function()
    local bufnr = make_buffer({ "# %%", "x = 1", "", "  " })
    local other = make_buffer({ "# %%" })
    vim.api.nvim_set_current_buf(bufnr)
    vim.api.nvim_win_set_cursor(0, { 3, 0 })
    assert.is_nil(cells.held_row(bufnr))
    assert.are.equal(3, cells.held_row(bufnr, true))
    assert.is_nil(cells.held_row(bufnr, false))
    assert.is_nil(cells.held_row(other, true))
    vim.api.nvim_win_set_cursor(0, { 4, 1 })
    assert.are.equal(4, cells.held_row(bufnr, true))
    for _, row in ipairs({ 1, 2 }) do
      vim.api.nvim_win_set_cursor(0, { row, 0 })
      assert.is_nil(cells.held_row(bufnr, true), row)
    end

    vim.api.nvim_win_set_cursor(0, { 3, 0 })
    local mode
    vim.api.nvim_get_mode = function()
      return { mode = mode, blocking = false }
    end
    for _, insert in ipairs({ "i", "ic", "ix", "R", "Rc", "Rv", "Rx", "niI", "niR", "niV" }) do
      mode = insert
      assert.are.equal(3, cells.held_row(bufnr), insert)
    end
    for _, other_mode in ipairs({ "n", "no", "nov", "v", "V", "s", "c", "t", "nt", "r" }) do
      mode = other_mode
      assert.is_nil(cells.held_row(bufnr), other_mode)
    end
    vim.api.nvim_buf_delete(other, { force = true })
    vim.api.nvim_buf_delete(bufnr, { force = true })
  end)
end)

describe("cells.is_marker", function()
  it("accepts the lines that start a cell", function()
    for _, line in ipairs({ "# %%", "#%%", "# %% [markdown]", "# %%\t" }) do
      assert.is_true(cells.is_marker(line), line)
    end
    for _, line in ipairs({ "# %", "# %%timeit", " # %%", "x = 1", "" }) do
      assert.is_false(cells.is_marker(line), line)
    end
    assert.is_false(cells.is_marker(nil))
  end)
end)

describe("cells.place_line", function()
  it("puts the line at the window height of the ratio, tail lines after the last anchor", function()
    local lines = { "# %%" }
    for k = 1, 80 do
      lines[#lines + 1] = "x" .. k .. " = " .. k
    end
    vim.list_extend(lines, { "", "# %%", "y = 1" })
    local bufnr = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, lines)
    vim.api.nvim_set_current_buf(bufnr)
    vim.wo.scrolloff = 0
    local win = vim.api.nvim_get_current_win()
    local height = vim.api.nvim_win_get_height(win)

    assert.are.equal(41, cells.place_line(win, bufnr, 0, 40, nil, 0.5))
    assert.are.equal(41, vim.api.nvim_win_get_cursor(win)[1])
    assert.are.equal(math.floor(0.5 * height) + 1, vim.fn.winline())

    -- tail 0.9 over lines 80..81 lands on the blank separator
    assert.are.equal(82, cells.place_line(win, bufnr, 0, 80, 0.9, 0.5))
    -- out-of-range offsets clamp to the cell, unknown cells are refused
    assert.are.equal(82, cells.place_line(win, bufnr, 0, 500, nil, 0.5))
    assert.is_nil(cells.place_line(win, bufnr, 7, 1, nil, 0.5))

    -- near the top the view cannot scroll further: topline stays at 1
    assert.are.equal(3, cells.place_line(win, bufnr, 0, 2, nil, 0.9))
    assert.are.equal(1, vim.fn.line("w0"))
    vim.api.nvim_buf_delete(bufnr, { force = true })
  end)
end)

local repo = vim.fn.fnamemodify(debug.getinfo(1, "S").source:gsub("^@", ""), ":p:h:h")
local driver = repo .. "/tests/typing.lua"

--- Starts a child nvim that opens a notebook of {lines} and types {keys} one
--- per idle cycle from {cursor}, as tests/typing.lua describes. wait() gives
--- the buffer before the first key and after each one.
local function typing(lines, cursor, keys)
  -- a driver that does not compile never reaches its own guards in the child
  assert(loadfile(driver))
  -- the driver quits on its own by then; this covers a child that hangs anyway
  local deadline = vim.uv.hrtime() / 1e6 + (#keys + 1) * 150 + 8000
  local job, result = vim.fn.tempname(), vim.fn.tempname()
  vim.fn.writefile({
    vim.json.encode({
      lines = lines,
      cursor = cursor,
      keys = keys,
      formatoptions = "jcroqlnt",
      result = result,
    }),
  }, job)
  local child = vim.system({
    vim.v.progpath,
    "--headless",
    "--noplugin",
    "-n",
    "-i",
    "NONE",
    "-u",
    repo .. "/tests/minimal_init.lua",
    "-c",
    "luafile " .. vim.fn.fnameescape(driver),
  }, { env = { IPYNB_PEEK_TYPING_JOB = job } })
  return {
    wait = function()
      -- past the deadline wait() kills the child and reports code 124
      local done = child:wait(math.max(deadline - vim.uv.hrtime() / 1e6, 1))
      local ok, run = pcall(function()
        return vim.json.decode(table.concat(vim.fn.readfile(result), "\n"))
      end)
      vim.fn.delete(job)
      vim.fn.delete(result)
      local status = done.code == 124 and "timed out"
        or done.code ~= 0 and ("exited with code " .. done.code)
        or ("left no result: " .. tostring(run))
      assert(done.code == 0 and ok, ("typing run %s\n%s"):format(status, done.stderr or ""))
      return run
    end,
  }
end

local function fired(state, event)
  return vim.tbl_contains(state.events, event)
end

describe("cells.attach", function()
  local notebook = {
    "# %%",
    "x = 1",
    "",
    "# %% [markdown]",
    "# Notes",
    "",
    "# %%",
    "# ",
    "y = 2",
    "",
    "# %%",
  }
  local leader_rows = { "# %%", "# ", "", "# %%", "# ", "y = 2" }
  local add_row_above = "vim.api.nvim_buf_set_lines(0, 0, 0, false, { 'import os' })"
  local add_row_below = "vim.api.nvim_buf_set_lines(0, -1, -1, false, { 'z = 3' })"
  -- each run takes a second of idle cycles, so all of them type at once
  local runs = {
    o_code = typing(notebook, { 11, 0 }, { "o", "z", "<Esc>", "u" }),
    o_markdown = typing(notebook, { 4, 0 }, { "o", "z" }),
    o_raw = typing({ "# %% [raw]", "# text" }, { 1, 0 }, { "o", "z" }),
    O_markdown = typing(notebook, { 7, 0 }, { "O", "z" }),
    O_code = typing(notebook, { 4, 0 }, { "O", "z", "<Esc>", "u" }),
    O_first = typing(notebook, { 1, 0 }, { "O", "z" }),
    enter = typing(notebook, { 2, 0 }, { "o", "#", " ", "%", "%", "<CR>", "z", "<Esc>", "u" }),
    enter_markdown = typing(
      notebook,
      { 2, 0 },
      vim.list_extend(vim.list_extend({ "o" }, vim.split("# %% [markdown]", "")), { "<CR>", "z" })
    ),
    o_comment = typing(notebook, { 5, 0 }, { "o", "z" }),
    O_comment = typing(notebook, { 5, 0 }, { "O", "z" }),
    A_leader = typing(notebook, { 8, 0 }, { "A", "z" }),
    hash = typing(notebook, { 11, 0 }, { "o", "#", " ", "z" }),
    added_above = typing(leader_rows, { 5, 0 }, { "A", { lua = add_row_above }, "z" }),
    added_below = typing(leader_rows, { 3, 0 }, { "A", "#", " ", { lua = add_row_below }, "z" }),
    chunked = typing(notebook, { 7, 0 }, { "A", "<CR>z" }),
    put = typing(leader_rows, { 2, 0 }, { "yy", "j", "p", "i", "z" }),
  }

  it("opens an empty row under a code marker, takes code as code and undoes in one step", function()
    local run = runs.o_code.wait()
    assert.are.same(notebook, run.before.lines)
    assert.is_true(fired(run.before, "CursorMoved"))
    local opened = run.after[1]
    assert.is_true(fired(opened, "InsertEnter"))
    assert.are.equal("i", opened.mode)
    assert.are.equal("", opened.lines[12])
    assert.are.same({ 12, 0 }, opened.cursor)
    assert.are.equal("z", run.after[2].lines[12])
    assert.are.same({ cur = 1, last = 1 }, run.after[3].undo)
    assert.are.same(notebook, run.after[4].lines)
  end)

  it("keeps the leader under a markdown or raw marker", function()
    local run, raw = runs.o_markdown.wait(), runs.o_raw.wait()
    local opened = run.after[1]
    assert.is_true(fired(opened, "InsertEnter"))
    assert.are.same({ "# %% [markdown]", "# ", "# Notes" }, vim.list_slice(opened.lines, 4, 6))
    assert.are.same({ 5, 2 }, opened.cursor)
    assert.are.equal("# z", run.after[2].lines[5])

    assert.is_true(fired(raw.after[1], "InsertEnter"))
    assert.are.same({ "# %% [raw]", "# ", "# text" }, raw.after[1].lines)
    assert.are.equal("# z", raw.after[2].lines[2])
  end)

  it("keeps the leader with O above a marker when the cell above is markdown", function()
    local run = runs.O_markdown.wait()
    local opened = run.after[1]
    assert.is_true(fired(opened, "InsertEnter"))
    assert.are.same({ "", "# ", "# %%", "# " }, vim.list_slice(opened.lines, 6, 9))
    assert.are.same({ 7, 2 }, opened.cursor)
    assert.are.equal("# z", run.after[2].lines[7])
  end)

  it("opens an empty row with O above a marker when the cell above is code or there is none", function()
    local run, first = runs.O_code.wait(), runs.O_first.wait()
    local opened = run.after[1]
    assert.is_true(fired(opened, "InsertEnter"))
    assert.are.same({ "", "", "# %% [markdown]", "# Notes" }, vim.list_slice(opened.lines, 3, 6))
    assert.are.same({ 4, 0 }, opened.cursor)
    assert.are.equal("z", run.after[2].lines[4])
    assert.are.same({ cur = 1, last = 1 }, run.after[3].undo)
    assert.are.same(notebook, run.after[4].lines)

    assert.is_true(fired(first.after[1], "InsertEnter"))
    assert.are.same({ "", "# %%", "x = 1" }, vim.list_slice(first.after[1].lines, 1, 3))
    assert.are.same({ 1, 0 }, first.after[1].cursor)
    assert.are.equal("z", first.after[2].lines[1])
  end)

  it("opens an empty row on Enter after a marker typed in Insert mode", function()
    local run = runs.enter.wait()
    assert.are.equal("# %%", run.after[5].lines[3])
    local split = run.after[6]
    assert.is_true(fired(split, "CursorMovedI"))
    assert.is_true(fired(split, "TextChangedI"))
    assert.is_false(fired(split, "InsertEnter"))
    assert.are.same({ "# %%", "", "" }, vim.list_slice(split.lines, 3, 5))
    assert.are.same({ 4, 0 }, split.cursor)
    assert.are.equal("z", run.after[7].lines[4])
    assert.are.same({ cur = 1, last = 1 }, run.after[8].undo)
    assert.are.same(notebook, run.after[9].lines)
  end)

  it("keeps the leader on Enter after a markdown marker typed in Insert mode", function()
    local run = runs.enter_markdown.wait()
    assert.are.equal("# %% [markdown]", run.after[16].lines[3])
    local split = run.after[17]
    assert.is_true(fired(split, "CursorMovedI"))
    assert.is_false(fired(split, "InsertEnter"))
    assert.are.same({ "# %% [markdown]", "# ", "" }, vim.list_slice(split.lines, 3, 5))
    assert.are.same({ 4, 2 }, split.cursor)
    assert.are.equal("# z", run.after[18].lines[4])
  end)

  it("keeps continuing an ordinary comment with o and O", function()
    local below, above = runs.o_comment.wait(), runs.O_comment.wait()
    assert.is_true(fired(below.after[1], "InsertEnter"))
    assert.are.equal("# ", below.after[1].lines[6])
    assert.are.same({ 6, 2 }, below.after[1].cursor)
    assert.are.equal("# z", below.after[2].lines[6])

    -- O on the row under a marker opens from the comment, not the marker
    assert.is_true(fired(above.after[1], "InsertEnter"))
    assert.are.same({ "# %% [markdown]", "# ", "# Notes" }, vim.list_slice(above.after[1].lines, 4, 6))
    assert.are.equal("# z", above.after[2].lines[5])
  end)

  it("keeps a leader row that was already there", function()
    local run = runs.A_leader.wait()
    assert.is_true(fired(run.after[1], "InsertEnter"))
    assert.are.equal("# ", run.after[1].lines[8])
    assert.are.equal("# z", run.after[2].lines[8])
  end)

  it("keeps a # typed by hand on the first row of a cell", function()
    local run = runs.hash.wait()
    assert.are.equal("", run.after[1].lines[12])
    assert.is_true(fired(run.after[2], "CursorMovedI"))
    assert.are.equal("#", run.after[2].lines[12])
    assert.are.equal("# ", run.after[3].lines[12])
    assert.are.equal("# z", run.after[4].lines[12])
  end)

  it("keeps a leader row when a row is added elsewhere while typing in it", function()
    local above, below = runs.added_above.wait(), runs.added_below.wait()
    assert.are.same(leader_rows, above.before.lines)
    -- the cursor moves down one row, as it does after o from the marker now above
    local moved = above.after[2]
    assert.is_true(fired(moved, "CursorMovedI"))
    assert.are.same(vim.list_extend({ "import os" }, leader_rows), moved.lines)
    assert.are.same({ 6, 2 }, moved.cursor)
    assert.are.equal("# z", above.after[3].lines[6])

    -- the cursor stays, as it does after O from the marker below
    assert.are.equal("# ", below.after[3].lines[3])
    local stayed = below.after[4]
    assert.is_true(fired(stayed, "TextChangedI"))
    assert.are.same({ "# %%", "# ", "# ", "# %%", "# ", "y = 2", "z = 3" }, stayed.lines)
    assert.are.same({ 3, 2 }, stayed.cursor)
    assert.are.equal("# z", below.after[5].lines[3])
  end)

  it("keeps a leader row put above a marker when Insert mode starts on it", function()
    local run = runs.put.wait()
    assert.are.same({ "", "# ", "# %%" }, vim.list_slice(run.after[3].lines, 3, 5))
    assert.are.same({ 4, 0 }, run.after[3].cursor)
    assert.is_true(fired(run.after[4], "InsertEnter"))
    assert.are.equal("# ", run.after[4].lines[4])
    assert.are.equal("z# ", run.after[5].lines[4])
  end)

  it("at worst keeps the leader when Enter and the next key arrive in one chunk", function()
    -- no Insert-mode event fires between keys of one chunk
    local lines = runs.chunked.wait().after[2].lines
    assert.is_true(lines[8] == "z" or lines[8] == "# z", lines[8])
    table.remove(lines, 8)
    assert.are.same(notebook, lines)
  end)

  it("keeps one change listener per buffer across :e! and lets go of it on wipe", function()
    local ipynb = require("ipynb-peek.ipynb")
    ipynb.setup_autocmds()
    local path = vim.fn.tempname() .. ".ipynb"
    vim.fn.writefile({ ipynb.encode_notebook(ipynb.from_lines(notebook, {})) }, path)

    local attach = vim.api.nvim_buf_attach
    local listeners = {}
    vim.api.nvim_buf_attach = function(buf, send, opts)
      if not debug.getinfo(2, "S").source:find("ipynb-peek/cells.lua", 1, true) then
        return attach(buf, send, opts)
      end
      local listener = { live = 0, detached = false }
      table.insert(listeners, listener)
      return attach(buf, send, {
        on_lines = function(...)
          local detach = opts.on_lines(...)
          listener.detached = listener.detached or detach == true
          listener.live = listener.live + (detach and 0 or 1)
          return detach
        end,
        on_detach = function(...)
          listener.detached = true
          return opts.on_detach(...)
        end,
      })
    end

    local ok, err = pcall(function()
      vim.cmd.edit(vim.fn.fnameescape(path))
      local bufnr = vim.api.nvim_get_current_buf()
      vim.cmd("edit!")
      vim.api.nvim_buf_set_lines(bufnr, 0, 0, false, { "import os" })
      assert.are.same({ { live = 0, detached = true }, { live = 1, detached = false } }, listeners)
      assert.are.equal(5, #vim.api.nvim_get_autocmds({ group = "IpynbPeekMarkerLeader", buffer = bufnr }))
      vim.cmd("bwipeout! " .. bufnr)
      assert.is_true(listeners[2].detached)
    end)
    vim.api.nvim_buf_attach = attach
    vim.fn.delete(path)
    assert(ok, err)
  end)
end)
