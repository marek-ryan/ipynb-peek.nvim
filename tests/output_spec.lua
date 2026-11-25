local output = require("ipynb-peek.output")
local ipynb = require("ipynb-peek.ipynb")

local ns = vim.api.nvim_create_namespace("ipynb-peek-output")

ipynb.setup_autocmds()

-- 640x480 PNG: signature, IHDR and a truncated rest; only the header is read.
local PNG = vim.base64.encode("\137PNG\r\n\26\n\0\0\0\13IHDR\0\0\2\128\0\0\1\224\8\2\0\0\0") .. "AAAA"

local function texts(parts)
  local out = {}
  for _, part in ipairs(parts) do
    for _, line in ipairs(part.lines) do
      out[#out + 1] = line[1]
    end
  end
  return out
end

local function row_text(virt_line)
  local t = {}
  for _, chunk in ipairs(virt_line) do
    t[#t + 1] = chunk[1]
  end
  return table.concat(t)
end

local function code_cell(id, source, outputs)
  return {
    id = id,
    cell_type = "code",
    metadata = vim.empty_dict(),
    execution_count = vim.NIL,
    outputs = outputs or {},
    source = source,
  }
end

local function stream(text, name)
  return { output_type = "stream", name = name or "stdout", text = text }
end

local function write_notebook(nb_cells)
  local path = vim.fn.tempname() .. ".ipynb"
  local text = ipynb.encode_notebook({
    nbformat = 4,
    nbformat_minor = 5,
    metadata = vim.empty_dict(),
    cells = nb_cells,
  })
  vim.fn.writefile(vim.split(text, "\n", { plain = true }), path, "b")
  return path
end

local function open_notebook(nb_cells)
  local path = write_notebook(nb_cells)
  local bufnr = vim.api.nvim_create_buf(false, false)
  vim.api.nvim_buf_set_name(bufnr, path)
  vim.api.nvim_set_current_buf(bufnr)
  ipynb.read_buffer(bufnr, path)
  return bufnr, path
end

--- { [row] = { "first virt row", ... } } for the output marks of {bufnr}.
local function blocks(bufnr)
  local out = {}
  for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(bufnr, ns, 0, -1, { details = true })) do
    local rows = {}
    for _, line in ipairs(mark[4].virt_lines or {}) do
      rows[#rows + 1] = row_text(line)
    end
    out[mark[2]] = rows
  end
  return out
end

describe("output with enable = false", function()
  -- first in the file: the later specs create the output autocmds
  it("leaves notebooks without marks or autocmds", function()
    output.setup({ enable = false })
    local bufnr = open_notebook({ code_cell("c0", { "1" }, { stream("1\n") }) })
    assert.are.same({}, vim.api.nvim_buf_get_extmarks(bufnr, ns, 0, -1, {}))
    local ok, autocmds = pcall(vim.api.nvim_get_autocmds, { group = "IpynbPeekOutput" })
    assert.is_true(not ok or #autocmds == 0)

    local scratch = output.open(bufnr, 2)
    assert.are.same({ "1" }, vim.api.nvim_buf_get_lines(scratch, 0, -1, false))
    vim.cmd("close")
    vim.cmd("silent! %bwipeout!")
  end)
end)

describe("output.format_outputs", function()
  it("strips ANSI and replays carriage returns, backspaces and tabs", function()
    local parts = output.format_outputs({
      stream("\27[1;31mred\27[0m plain\n"),
      stream({ "\r  0%|  | 0/2\r 50%|# | 1/2", "\r100%|##| 2/2\n" }, "stderr"),
      stream("abcdef\rXY\nab\bc\na\tb\n"),
    })
    assert.are.same(
      { "red plain", "100%|##| 2/2", "XYcdef", "ac", "a       b" },
      texts(parts)
    )
    assert.are.equal("IpynbPeekOutputStderr", parts[2].lines[1][2])
    assert.are.equal("IpynbPeekOutput", parts[1].lines[1][2])
  end)

  it("picks markdown, then an image, then text/plain, then a placeholder", function()
    local function data(d)
      return { output_type = "display_data", metadata = {}, data = d }
    end
    local parts = output.format_outputs({
      data({
        ["text/markdown"] = { "# Title\n", "```py\n", "# not a heading\n", "```\n", "body" },
        ["text/plain"] = "md",
      }),
      data({ ["image/png"] = PNG, ["text/plain"] = "<Figure size 640x480 with 1 Axes>" }),
      data({ ["image/jpeg"] = "/9j/", ["text/plain"] = "jpeg" }),
      data({ ["text/html"] = "<b>x</b>", ["text/plain"] = "plain" }),
      data({ ["text/html"] = "<b>x</b>" }),
      data({ ["text/html"] = "<b>x</b>", ["text/plain"] = { "<IPython.core.display.HTML object>" } }),
      data({ ["application/javascript"] = "", ["text/plain"] = "<foo.Bar object at 0x7f00aa>" }),
      data({ ["text/plain"] = "<foo.Bar object at 0x7f00aa>" }),
      data({ ["application/vnd.custom+json"] = {} }),
      { output_type = "execute_result", execution_count = 1, metadata = {}, data = vim.empty_dict() },
    })
    assert.are.same({
      "# Title",
      "```py",
      "# not a heading",
      "```",
      "body",
      "[image/png 640x480: open the preview]",
      "[image/jpeg: open the preview]",
      "plain",
      "[html output: open the preview]",
      "[html output: open the preview]",
      "[application/javascript output: open the preview]",
      "<foo.Bar object at 0x7f00aa>",
      "[application/vnd.custom+json output: open the preview]",
    }, texts(parts))
    assert.are.equal("markdown", parts[1].kind)
    local hls = vim.tbl_map(function(line)
      return line[2]
    end, parts[1].lines)
    assert.are.same({
      "IpynbPeekOutputHeading",
      "IpynbPeekOutputCode",
      "IpynbPeekOutputCode",
      "IpynbPeekOutputCode",
      "IpynbPeekOutput",
    }, hls)
  end)

  it("falls back to the type alone when the PNG header does not decode", function()
    local lines = output.image_lines("image/png", "bm90IGEgcG5nIGF0IGFsbCwganVzdCB0ZXh0")
    assert.are.same({ { "[image/png: open the preview]", "IpynbPeekOutputPlaceholder" } }, lines)
  end)

  it("shows an error as ename: evalue and its traceback", function()
    local parts = output.format_outputs({
      {
        output_type = "error",
        ename = "ValueError",
        evalue = "bad",
        traceback = { "\27[0;31mTraceback\27[0m", "line 1\nline 2", "ValueError: bad" },
      },
    })
    assert.are.equal("error", parts[1].kind)
    assert.are.same({ "ValueError: bad", "Traceback", "line 1", "line 2", "ValueError: bad" }, texts(parts))
    assert.are.equal("IpynbPeekOutputError", parts[1].lines[2][2])
  end)
end)

describe("output.wrap", function()
  it("breaks at word boundaries and splits words longer than the width", function()
    assert.are.same({ "one two", "three" }, output.wrap("one two three", 9))
    assert.are.same({ "abcde", "fghij", "k" }, output.wrap("abcdefghijk", 5))
    assert.are.same({ "  a  b" }, output.wrap("  a  b", 10))
    assert.are.same({ "ab", "cdefg", "hi" }, output.wrap("ab cdefghi", 5))
  end)

  it("measures display width, not bytes", function()
    assert.are.same({ "éé éé", "éé" }, output.wrap("éé éé éé", 5))
    assert.are.same({ "日本", "語" }, output.wrap("日本語", 4))
  end)

  it("stops at a row limit and estimates the rows left", function()
    local rows, more = output.wrap(string.rep("x", 100), 20, 2)
    assert.are.same({ string.rep("x", 20), string.rep("x", 20) }, rows)
    assert.are.equal(3, more)
    assert.is_nil(select(2, output.wrap(string.rep("x", 40), 20, 2)))
    rows, more = output.wrap(string.rep("日本 ", 20), 10, 1)
    assert.are.same({ "日本 日本" }, rows)
    assert.are.equal(9, more)
  end)
end)

describe("output.virt_lines", function()
  local function numbered(n, kind)
    local lines = {}
    for i = 1, n do
      lines[i] = { tostring(i), "IpynbPeekOutput" }
    end
    return { lines = lines, kind = kind }
  end

  it("keeps the first rows and names the open key on the last row", function()
    local virt = output.virt_lines({ numbered(40) }, 20, 5, "<leader>jv")
    assert.are.same(
      { "│ 1", "│ 2", "│ 3", "│ 4", "│ ... 36 more lines: <leader>jv" },
      vim.tbl_map(row_text, virt)
    )
    assert.are.equal("IpynbPeekOutputMore", virt[5][2][2])
    assert.are.equal(3, #output.virt_lines({ numbered(3) }, 20, 3, "x"))
  end)

  it("keeps the last rows of an error, and the start of what came before", function()
    local virt = output.virt_lines({ numbered(2), numbered(30, "error") }, 20, 6, "x")
    assert.are.same(
      { "│ 1", "│ 2", "│ 28", "│ 29", "│ 30", "│ ... 27 more lines: x" },
      vim.tbl_map(row_text, virt)
    )
    virt = output.virt_lines({ numbered(30), numbered(30, "error") }, 20, 7, "x")
    assert.are.same(
      { "│ 1", "│ 2", "│ 3", "│ 28", "│ 29", "│ 30", "│ ... 54 more lines: x" },
      vim.tbl_map(row_text, virt)
    )
  end)

  it("counts wrapped rows against the cap", function()
    local part = { lines = { { string.rep("word ", 20), "IpynbPeekOutput" } } }
    local virt = output.virt_lines({ part }, 20, 3, "x")
    assert.are.same(
      { "│ word word word word", "│ word word word word", "│ ... 3 more lines: x" },
      vim.tbl_map(row_text, virt)
    )
  end)
end)

describe("output.virt_lines on output far over the cap", function()
  local real_wrap = output.wrap
  local wrapped_rows

  before_each(function()
    wrapped_rows = 0
    output.wrap = function(...)
      local rows, more = real_wrap(...)
      wrapped_rows = wrapped_rows + #rows
      return rows, more
    end
  end)

  after_each(function()
    output.wrap = real_wrap
  end)

  it("wraps only the rows it shows", function()
    local line = { string.rep("x", 80 * 1000), "IpynbPeekOutput" }
    local virt = output.virt_lines({ { lines = { line, line } } }, 80, 5, "x")
    assert.are.equal(5, #virt)
    assert.are.equal("│ " .. string.rep("x", 80), row_text(virt[4]))
    assert.are.equal("│ ... 1996 more lines: x", row_text(virt[5]))
    assert.is_true(wrapped_rows <= 5)
  end)

  it("wraps only the end of a long error line", function()
    local message = string.rep("word ", 20000) .. "the end"
    local part = {
      kind = "error",
      lines = { { "Traceback", "IpynbPeekOutputError" }, { message, "IpynbPeekOutputError" } },
    }
    local virt = output.virt_lines({ part }, 80, 5, "x")
    assert.are.equal(5, #virt)
    for i = 1, 4 do
      assert.is_true(vim.api.nvim_strwidth(virt[i][2][1]) <= 80)
    end
    assert.is_truthy(row_text(virt[4]):match("end$"))
    assert.is_truthy(row_text(virt[5]):match("^│ %.%.%. %d+ more lines: x$"))
    assert.is_true(wrapped_rows < #real_wrap(message, 80) / 10)
  end)
end)

describe("output blocks in notebook buffers", function()
  local nb_cells

  before_each(function()
    output.setup({ enable = true, max_lines = 12 }, "<leader>jv")
    nb_cells = {
      { id = "m0", cell_type = "markdown", metadata = vim.empty_dict(), source = { "# Title" } },
      code_cell("c1", { "print('a')\n", "\n", "x = 1" }, { stream("a\n") }),
      code_cell("c2", { "y = 2" }, {}),
      code_cell("c3", { "z" }, { stream("z\n") }),
    }
  end)

  after_each(function()
    output.setup({ enable = false })
    vim.cmd("silent! %bwipeout!")
  end)

  it("draws saved outputs under the last non-blank line of each code cell", function()
    local bufnr = open_notebook(nb_cells)
    local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
    assert.are.same({ "x = 1", "" }, { lines[7], lines[8] })
    assert.are.same({ [6] = { "│ a" }, [12] = { "│ z" } }, blocks(bufnr))
    local mark = vim.api.nvim_buf_get_extmarks(bufnr, ns, 0, -1, { details = true })[1]
    assert.are.equal(#"x = 1", mark[3])
    assert.is_false(mark[4].virt_lines_above)
  end)

  it("saves byte-identical files and never writes virtual lines", function()
    local bufnr, path = open_notebook(nb_cells)
    local before = vim.fn.readfile(path, "b")
    ipynb.write_buffer(bufnr, path)
    assert.are.same(before, vim.fn.readfile(path, "b"))
    assert.are.same({ [6] = { "│ a" }, [12] = { "│ z" } }, blocks(bufnr))
  end)

  it("redraws a cell when its outputs change and drops a block that empties", function()
    local bufnr = open_notebook(nb_cells)
    ipynb.update_cell_outputs(bufnr, 2, 3, { stream("two\nlines\n") })
    assert.are.same({ "│ two", "│ lines" }, blocks(bufnr)[9])
    ipynb.update_cell_outputs(bufnr, 1, 4, {})
    assert.is_nil(blocks(bufnr)[6])
    assert.are.same({ "│ z" }, blocks(bufnr)[12])
  end)

  it("moves a block to the new last line of its cell", function()
    local bufnr = open_notebook(nb_cells)
    vim.api.nvim_buf_set_lines(bufnr, 7, 7, false, { "w = 3" })
    vim.api.nvim_exec_autocmds("TextChanged", { buffer = bufnr })
    assert.is_true(vim.wait(1000, function()
      return blocks(bufnr)[7] ~= nil
    end))
    assert.are.same({ [7] = { "│ a" }, [13] = { "│ z" } }, blocks(bufnr))
  end)

  it("keeps blocks with their cells when a cell is inserted or deleted above", function()
    local bufnr = open_notebook(nb_cells)
    vim.api.nvim_buf_set_lines(bufnr, 3, 3, false, { "# %%", "new = 0", "" })
    vim.api.nvim_exec_autocmds("TextChanged", { buffer = bufnr })
    vim.wait(100)
    assert.are.same({ [9] = { "│ a" }, [15] = { "│ z" } }, blocks(bufnr))

    vim.api.nvim_buf_set_lines(bufnr, 3, 10, false, {})
    vim.api.nvim_exec_autocmds("TextChanged", { buffer = bufnr })
    assert.is_true(vim.wait(1000, function()
      return vim.tbl_count(blocks(bufnr)) == 1
    end))
    assert.are.same({ [8] = { "│ z" } }, blocks(bufnr))
  end)

  it("re-wraps a block to the new width when the window is resized", function()
    nb_cells[2].outputs = { stream(string.rep("word ", 30) .. "\n") }
    local bufnr = open_notebook(nb_cells)
    local function fits(width)
      local rows = blocks(bufnr)[6]
      for _, row in ipairs(rows) do
        if vim.api.nvim_strwidth(row) > width then
          return false
        end
      end
      return true, #rows
    end
    local _, wide_rows = fits(vim.api.nvim_win_get_width(0))

    vim.cmd("vsplit")
    vim.api.nvim_win_set_width(0, 40)
    vim.api.nvim_exec_autocmds("VimResized", {})
    local text_width = 40 - vim.fn.getwininfo(vim.api.nvim_get_current_win())[1].textoff
    assert.is_true(vim.wait(1000, function()
      local ok, rows = fits(text_width)
      return ok and rows > wide_rows
    end))

    vim.cmd("only")
    vim.api.nvim_exec_autocmds("VimResized", {})
    assert.is_true(vim.wait(1000, function()
      return #blocks(bufnr)[6] == wide_rows
    end))
  end)

  it("toggles per buffer and reads the outputs back when turned on", function()
    local bufnr = open_notebook(nb_cells)
    output.set(bufnr, "off")
    assert.are.same({}, blocks(bufnr))
    ipynb.update_cell_outputs(bufnr, 2, 3, { stream("later\n") })
    assert.are.same({}, blocks(bufnr))
    output.set(bufnr, "toggle")
    assert.are.same({ [6] = { "│ a" }, [9] = { "│ later" }, [12] = { "│ z" } }, blocks(bufnr))
    vim.cmd("edit!")
    assert.are.same({ [6] = { "│ a" }, [12] = { "│ z" } }, blocks(bufnr))
  end)

  it("opens the full output of the cursor cell in a scratch split", function()
    local long = {}
    for i = 1, 30 do
      long[i] = "\27[32mline " .. i .. "\27[0m\n"
    end
    nb_cells[2].outputs = { stream(long) }
    nb_cells[4].outputs = {
      { output_type = "display_data", metadata = {}, data = { ["text/markdown"] = "# Done" } },
    }
    local bufnr = open_notebook(nb_cells)
    local notebook_win = vim.api.nvim_get_current_win()
    assert.are.equal("│ ... 19 more lines: <leader>jv", blocks(bufnr)[6][12])

    vim.api.nvim_win_set_cursor(notebook_win, { 5, 0 })
    local scratch = output.open(bufnr, 5)
    assert.are.equal(scratch, vim.api.nvim_get_current_buf())
    assert.are.equal(30, vim.api.nvim_buf_line_count(scratch))
    assert.are.equal("line 30", vim.api.nvim_buf_get_lines(scratch, 29, 30, false)[1])
    assert.is_false(vim.bo[scratch].buflisted)
    assert.are.equal("wipe", vim.bo[scratch].bufhidden)
    assert.are.equal("", vim.bo[scratch].filetype)
    assert.are_not.equal("", vim.fn.maparg("q", "n"))
    vim.cmd("close")
    assert.is_false(vim.api.nvim_buf_is_valid(scratch))

    scratch = output.open(bufnr, 13)
    assert.are.equal("markdown", vim.bo[scratch].filetype)
    vim.cmd("close")
  end)
end)
