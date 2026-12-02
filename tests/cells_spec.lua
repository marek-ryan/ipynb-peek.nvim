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
