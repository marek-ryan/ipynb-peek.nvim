local output = require("ipynb-peek.output")
local ipynb = require("ipynb-peek.ipynb")
local session = require("ipynb-peek.session")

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

  it("drops charset selects, like the ESC ( B of tput sgr0", function()
    local parts = output.format_outputs({ stream("a\27(Bb\27[m\n\27)0c\27(B\27[0;1md\27#8\n") })
    assert.are.same({ "ab", "cd" }, texts(parts))
  end)

  it("replays carriage returns and backspaces over wide characters by cell", function()
    local parts = output.format_outputs({ stream("日本語\rab\n日本語\ra\n日本\bx\nab\b\b日\na日b\rxy\n") })
    assert.are.same({ "ab本語", "a 本語", "日 x", "日", "xy b" }, texts(parts))
  end)

  it("replays a long run of carriage returns as a terminal shows it", function()
    local bar = {}
    for i = 1, 2000 do
      local filled = math.floor(i % 100 / 10) + 1
      bar[i] = ("\r%3d%%|%s%s| %4d/2000"):format(i % 100, ("█"):rep(filled), (" "):rep(10 - filled), i)
    end
    local parts = output.format_outputs({
      stream(table.concat(bar) .. "\n" .. table.concat(bar) .. "\rdone\n"),
      -- a composing character shares the cell of the one before it
      stream("loading 12345\rok\nreading\r\rab\ne\204\129x\rcd\n", "stderr"),
    })
    assert.are.same(
      { "  0%|█         | 2000/2000", "done|█         | 2000/2000", "okading 12345", "abading", "cd" },
      texts(parts)
    )
  end)

  it("takes over the lines a stream had ended when a report only adds to it", function()
    local chunks = { "a\27[31mb", "\27[0m\n12", "3\r4", "5\nx\27", "(By\n\27]8;;u\27\\l", "ink\27]8;;\27\\\n", "end" }
    local text, previous = "", nil
    for _, chunk in ipairs(chunks) do
      text = text .. chunk
      local outputs = { stream("first\n"), stream(text, "stderr") }
      local parts = output.format_outputs(outputs, previous)
      assert.are.same(output.format_outputs(outputs), parts)
      previous = parts
    end
    assert.are.same({ "first", "ab", "453", "xy", "link", "end" }, texts(previous))

    local grown = output.format_outputs({ stream("first\nsecond\n"), stream(text .. "!\nmore", "stderr") }, previous)
    assert.are.equal(previous[1].lines[1], grown[1].lines[1])
    -- past an OSC escape, which can span lines, the whole text is formatted
    assert.are_not.equal(previous[2].lines[3], grown[2].lines[3])
    assert.are.same({ "first", "second", "ab", "453", "xy", "link", "end!", "more" }, texts(grown))
    -- another stream, or text the earlier one does not start, is formatted anew
    local other = output.format_outputs({ stream("first\nx", "stderr"), stream("other\n") }, grown)
    assert.are.same({ "first", "x", "other" }, texts(other))
    assert.are.equal("IpynbPeekOutputStderr", other[1].lines[1][2])
  end)

  it("takes over a stream's lines when a report ends in escapes after a newline", function()
    local runs = {
      { "Collecting numpy\n  Downloading numpy.whl\n\27[?25l", "   50%\r  100%\n", "\27[?25hInstalled numpy\n" },
      { "a\n", "\27[0m" },
      { "done\n", "\27[?25h", "\27[0m\n" },
    }
    for _, chunks in ipairs(runs) do
      local text, previous = "", nil
      for _, chunk in ipairs(chunks) do
        text = text .. chunk
        local outputs = { stream(text) }
        local parts = output.format_outputs(outputs, previous)
        assert.are.same(output.format_outputs(outputs), parts)
        previous = parts
      end
    end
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

  it("shows an error as its traceback, led by ename: evalue unless it ends in that", function()
    local function error_output(ename, evalue, traceback)
      return { output_type = "error", ename = ename, evalue = evalue, traceback = traceback }
    end
    local parts = output.format_outputs({
      error_output(
        "ValueError",
        "bad",
        { "\27[0;31mTraceback\27[0m", "line 1\nline 2", "\27[0;31mValueError\27[0m: bad" }
      ),
    })
    assert.are.equal("error", parts[1].kind)
    assert.are.same({ "Traceback", "line 1", "line 2", "ValueError: bad" }, texts(parts))
    assert.are.equal("IpynbPeekOutputError", parts[1].lines[1][2])

    assert.are.same({ "KeyError: 'x'" }, texts(output.format_outputs({ error_output("KeyError", "'x'", {}) })))
    assert.are.same(
      { "SyntaxError: invalid syntax (cell, line 1)", "  x =", "SyntaxError: invalid syntax" },
      texts(output.format_outputs({
        error_output("SyntaxError", "invalid syntax (cell, line 1)", { "  x =", "SyntaxError: invalid syntax" }),
      }))
    )
    assert.are.same(
      { "Traceback", "KeyboardInterrupt:" },
      texts(output.format_outputs({ error_output("KeyboardInterrupt", "", { "Traceback", "KeyboardInterrupt: " }) }))
    )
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
      { "│ 1", "│ 2", "│ 3", "│ 4", "│ ... 36 more lines:" },
      vim.tbl_map(row_text, virt)
    )
    assert.are.equal("IpynbPeekOutputMore", virt[5][2][2])
    assert.are.equal(3, #output.virt_lines({ numbered(3) }, 20, 3, "x"))
  end)

  it("keeps the last rows of an error under a row counting the earlier ones", function()
    local virt = output.virt_lines({ numbered(30, "error") }, 20, 5, "x")
    assert.are.same(
      { "│ ... 26 earlier", "│ 27", "│ 28", "│ 29", "│ 30" },
      vim.tbl_map(row_text, virt)
    )
    assert.are.equal("IpynbPeekOutputMore", virt[1][2][2])
  end)

  it("keeps the start of what came before an error, the count between them", function()
    local virt = output.virt_lines({ numbered(2), numbered(30, "error") }, 20, 6, "x")
    assert.are.same(
      { "│ 1", "│ 2", "│ ... 27 more lines: x", "│ 28", "│ 29", "│ 30" },
      vim.tbl_map(row_text, virt)
    )
    virt = output.virt_lines({ numbered(30), numbered(30, "error") }, 20, 7, "x")
    assert.are.same(
      { "│ 1", "│ 2", "│ 3", "│ ... 54 more lines: x", "│ 28", "│ 29", "│ 30" },
      vim.tbl_map(row_text, virt)
    )
    virt = output.virt_lines({ numbered(30, "error"), numbered(30) }, 20, 7, "x")
    assert.are.same(
      { "│ 28", "│ 29", "│ 30", "│ 1", "│ 2", "│ 3", "│ ... 54 more lines: x" },
      vim.tbl_map(row_text, virt)
    )
  end)

  it("keeps the last rows of the whole block when following", function()
    local virt = output.virt_lines({ numbered(3), numbered(30) }, 20, 5, "x", true)
    assert.are.same(
      { "│ ... 29 earlier", "│ 27", "│ 28", "│ 29", "│ 30" },
      vim.tbl_map(row_text, virt)
    )
    virt = output.virt_lines({ numbered(30), numbered(2) }, 20, 5, "x", true)
    assert.are.same(
      { "│ ... 28 earlier", "│ 29", "│ 30", "│ 1", "│ 2" },
      vim.tbl_map(row_text, virt)
    )
    assert.are.same(
      { "│ 1", "│ 2", "│ 3" },
      vim.tbl_map(row_text, output.virt_lines({ numbered(3) }, 20, 3, "x", true))
    )
    assert.are.same(
      { "│ ... 2 more lines: x" },
      vim.tbl_map(row_text, output.virt_lines({ numbered(2) }, 20, 1, "x", true))
    )
  end)

  it("counts wrapped rows against the cap", function()
    local part = { lines = { { string.rep("word ", 20), "IpynbPeekOutput" } } }
    local virt = output.virt_lines({ part }, 20, 3, "x")
    assert.are.same(
      { "│ word word word word", "│ word word word word", "│ ... more: x" },
      vim.tbl_map(row_text, virt)
    )
  end)

  it("counts the lines left out, not their wrapped rows", function()
    local lines = {}
    for i = 0, 39 do
      lines[#lines + 1] = { string.format("row %02d ", i) .. string.rep("x", i * 3), "IpynbPeekOutput" }
    end
    for _, width in ipairs({ 120, 35 }) do
      local virt = output.virt_lines({ { lines = lines } }, width, 12, "x")
      assert.are.equal(12, #virt)
      assert.are.equal("│ ... 29 more lines: x", row_text(virt[12]), "width " .. width)
    end
    local reversed = {}
    for i = #lines, 1, -1 do
      reversed[#reversed + 1] = lines[i]
    end
    for _, width in ipairs({ 120, 35 }) do
      local virt = output.virt_lines({ { lines = reversed, kind = "error" } }, width, 12, "x")
      assert.are.equal("│ ... 29 earlier lines: x", row_text(virt[1]), "width " .. width)
    end
  end)
end)

describe("output block style", function()
  after_each(function()
    output.setup({ enable = false, gutter = "│ ", header = false, fill = false, gap = 0 })
    vim.cmd("silent! %bwipeout!")
  end)

  it("leaves blank rows above the block, full width in their own group", function()
    output.setup({
      enable = true,
      gap = 1,
      fill = true,
      header = function()
        return "out"
      end,
    }, "x")
    local bufnr = open_notebook({ code_cell("c0", { "x" }, { stream("a\n") }) })
    local text_width = vim.api.nvim_win_get_width(0) - vim.fn.getwininfo(vim.api.nvim_get_current_win())[1].textoff
    local rows = blocks(bufnr)[1]
    assert.are.equal(3, #rows)
    assert.are.equal(string.rep(" ", text_width), rows[1])
    assert.is_truthy(rows[2]:match("^out +$"))
    assert.is_truthy(rows[3]:match("^│ a +$"))
    local marks = vim.api.nvim_buf_get_extmarks(bufnr, ns, 0, -1, { details = true })
    assert.are.same({ { string.rep(" ", text_width), "IpynbPeekOutputGap" } }, marks[1][4].virt_lines[1])

    output.setup({ gap = 0 })
    assert.are.equal(2, #blocks(bufnr)[1])
  end)

  it("draws the gutter given and wraps to the width it leaves", function()
    output.setup({ enable = true, gutter = "┃  " }, "x")
    local bufnr = open_notebook({ code_cell("c0", { "x" }, { stream(string.rep("word ", 40) .. "\n") }) })
    local text_width = vim.api.nvim_win_get_width(0) - vim.fn.getwininfo(vim.api.nvim_get_current_win())[1].textoff
    local rows = blocks(bufnr)[1]
    assert.is_true(#rows > 1)
    for _, row in ipairs(rows) do
      assert.are.equal("┃  word", vim.fn.strcharpart(row, 0, 7))
      assert.is_true(vim.api.nvim_strwidth(row) <= text_width)
    end
    assert.is_true(vim.api.nvim_strwidth(rows[1]) > text_width - 8)

    output.setup({ gutter = "" })
    assert.are.equal("word", blocks(bufnr)[1][1]:sub(1, 4))
  end)

  it("fills the header and every row to the window's text width, again on resize", function()
    output.setup({
      enable = true,
      fill = true,
      header = function()
        return "out"
      end,
    }, "x")
    local bufnr = open_notebook({ code_cell("c0", { "x" }, { stream(string.rep("word ", 30) .. "\n\nend\n") }) })
    local function filled()
      local text_width = vim.api.nvim_win_get_width(0) - vim.fn.getwininfo(vim.api.nvim_get_current_win())[1].textoff
      local rows = blocks(bufnr)[1]
      for _, row in ipairs(rows) do
        if vim.api.nvim_strwidth(row) ~= text_width then
          return false
        end
      end
      return rows[1]:match("^out +$") ~= nil and rows[#rows]:match("^│ end +$") ~= nil
    end
    assert.is_true(filled())

    vim.cmd("vsplit")
    vim.api.nvim_win_set_width(0, 40)
    vim.api.nvim_exec_autocmds("VimResized", {})
    assert.is_true(vim.wait(1000, filled))
    vim.cmd("only")
  end)

  it("draws the header row above each block, outside the cap", function()
    local seen = {}
    output.setup({
      enable = true,
      max_lines = 3,
      header = function(width, info)
        seen[#seen + 1] = { width, info.cell, info.execution_count, info.running }
        if info.execution_count then
          return { { "out", "Title" }, { " [" .. info.execution_count .. "]" } }
        end
        return info.cell ~= 4 and "cell " .. info.cell or nil
      end,
    }, "x")
    local nb_cells = {
      code_cell("c1", { "a" }, {}),
      code_cell("c2", { "b" }, { stream("1\n2\n3\n4\n5\n") }),
      code_cell("c3", { "c" }, { stream("c\n") }),
      code_cell("c4", { "d" }, { stream("d\n") }),
    }
    nb_cells[3].execution_count = 7
    local bufnr = open_notebook(nb_cells)
    local text_width = vim.api.nvim_win_get_width(0) - vim.fn.getwininfo(vim.api.nvim_get_current_win())[1].textoff
    assert.are.same({
      [4] = { "cell 2", "│ 1", "│ 2", "│ ... 3 more lines: x" },
      [7] = { "out [7]", "│ c" },
      [10] = { "│ d" },
    }, blocks(bufnr))
    -- a cell without outputs is not asked for a header
    assert.are.same({ { text_width, 2, nil, false }, { text_width, 3, 7, false }, { text_width, 4, nil, false } }, seen)
    local marks = vim.api.nvim_buf_get_extmarks(bufnr, ns, 0, -1, { details = true })
    assert.are.same({ { "out", "Title" }, { " [7]", "IpynbPeekOutputHeader" } }, marks[2][4].virt_lines[1])

    -- the index a header shows follows cells moving
    vim.api.nvim_buf_set_lines(bufnr, 0, 0, false, { "# %%", "z", "" })
    vim.api.nvim_exec_autocmds("TextChanged", { buffer = bufnr })
    assert.is_true(vim.wait(1000, function()
      local now = blocks(bufnr)
      return now[13] ~= nil and now[13][1] == "cell 5" and now[7][1] == "cell 3"
    end))
  end)
end)

describe("output.virt_lines with fill", function()
  after_each(function()
    output.setup({ fill = false })
  end)

  it("pads each row to the width and lays the block group over every chunk", function()
    output.setup({ fill = true })
    local block = "IpynbPeekOutputBlock"
    local part = { lines = { { "ab", "IpynbPeekOutputError" }, { "" }, { "c" }, { "d" } } }
    local virt = output.virt_lines({ part }, 30, 3, "x")
    assert.are.same({
      { "│ ", { "IpynbPeekOutputGutter", block } },
      { "ab", { "IpynbPeekOutputError", block } },
      { string.rep(" ", 28), { "IpynbPeekOutput", block } },
    }, virt[1])
    assert.are.same(
      { "│ " .. string.rep(" ", 30), "│ ... 2 more lines: x" .. string.rep(" ", 11) },
      { row_text(virt[2]), row_text(virt[3]) }
    )
    assert.are.same({ "IpynbPeekOutputMore", block }, virt[3][2][2])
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
    assert.are.equal("│ ... 1 more line: x", row_text(virt[5]))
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
    assert.are.equal("│ ... 1 earlier line: x", row_text(virt[1]))
    for i = 2, 5 do
      assert.is_true(vim.api.nvim_strwidth(virt[i][2][1]) <= 80)
    end
    assert.is_truthy(row_text(virt[5]):match("end$"))
    assert.is_true(wrapped_rows < #real_wrap(message, 80) / 10)
  end)

  it("wraps only the end of long output when following", function()
    local line = { string.rep("x", 80 * 1000), "IpynbPeekOutput" }
    local tail = { string.rep("word ", 20000) .. "the end", "IpynbPeekOutput" }
    local virt = output.virt_lines({ { lines = { line, tail } } }, 80, 5, "x", true)
    assert.are.equal(5, #virt)
    assert.are.equal("│ ... 1 earlier line: x", row_text(virt[1]))
    assert.is_truthy(row_text(virt[5]):match("end$"))
    assert.is_true(wrapped_rows < 1000)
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
    session._reset()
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

  it("hangs the block of a cell with a blank body under the cell's last row", function()
    local bufnr = open_notebook({
      code_cell("c0", {}, { stream("a\n") }),
      code_cell("c1", { "z" }, { stream("z\n") }),
    })
    assert.are.same({ "# %%", "", "# %%", "z" }, vim.api.nvim_buf_get_lines(bufnr, 0, -1, false))
    assert.are.same({ [1] = { "│ a" }, [3] = { "│ z" } }, blocks(bufnr))
  end)

  it("keeps a block at the line end when its row's text is replaced", function()
    local bufnr = open_notebook(nb_cells)
    vim.api.nvim_buf_set_text(bufnr, 12, 0, 12, 1, { "zip" })
    local mark = vim.api.nvim_buf_get_extmarks(bufnr, ns, 0, -1, {})[2]
    assert.are.same({ 12, 3 }, { mark[2], mark[3] })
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

  it("shows under each cell what a save writes for it after cells move between reports", function()
    local bufnr, path = open_notebook(nb_cells)
    local function under(text)
      for row, line in ipairs(vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)) do
        if line == text then
          return blocks(bufnr)[row - 1]
        end
      end
    end

    vim.api.nvim_buf_set_lines(bufnr, 3, 3, false, { "# %%", "new = 0", "" })
    ipynb.update_cell_outputs(bufnr, 1, 5, { stream("fresh\n") })
    assert.are.same({ "│ fresh" }, under("new = 0"))
    assert.are.same({ "│ a" }, under("x = 1"))
    assert.are.same({ "│ z" }, under("z"))

    -- cut the first code cell; a report drops it from the stored list, the
    -- paste above the last cell brings it back with its outputs
    local cut = vim.api.nvim_buf_get_lines(bufnr, 6, 11, false)
    vim.api.nvim_buf_set_lines(bufnr, 6, 11, false, {})
    ipynb.update_cell_outputs(bufnr, 2, 6, { stream("y\n") })
    assert.are.same({ "│ y" }, under("y = 2"))
    assert.are.same({ "│ z" }, under("z"))
    vim.api.nvim_buf_set_lines(bufnr, 9, 9, false, cut)
    vim.api.nvim_exec_autocmds("TextChanged", { buffer = bufnr })
    assert.is_true(vim.wait(1000, function()
      return under("x = 1") ~= nil
    end))
    assert.are.same({ "│ a" }, under("x = 1"))

    ipynb.write_buffer(bufnr, path)
    local saved = vim.json.decode(table.concat(vim.fn.readfile(path), "\n"))
    local got = {}
    for _, cell in ipairs(saved.cells) do
      local text = {}
      for _, out in ipairs(cell.outputs or {}) do
        text[#text + 1] = type(out.text) == "table" and table.concat(out.text) or out.text
      end
      got[#got + 1] = { cell.source[1], table.concat(text) }
    end
    assert.are.same({
      { "# Title", "" },
      { "new = 0", "fresh\n" },
      { "y = 2", "y\n" },
      { "print('a')\n", "a\n" },
      { "z", "z\n" },
    }, got)
    assert.are.equal("c1", saved.cells[4].id)
    assert.are.same({ "│ fresh" }, under("new = 0"))
    assert.are.same({ "│ a" }, under("x = 1"))
    assert.are.same({ "│ y" }, under("y = 2"))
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

  it("follows the end of a running cell's output, then shows its start", function()
    local function counted(n)
      local text = {}
      for i = 1, n do
        text[i] = i .. "\n"
      end
      return { stream(text) }
    end
    local bufnr = open_notebook(nb_cells)
    local other = open_notebook(nb_cells)
    vim.api.nvim_set_current_buf(bufnr)
    session.begin(bufnr):activate()

    session.get(bufnr).runtime:set_cell({ index = 1, status = "busy" })
    output.running_changed(bufnr)
    ipynb.update_cell_outputs(bufnr, 1, nil, counted(5))
    assert.are.same({ "│ 1", "│ 2", "│ 3", "│ 4", "│ 5" }, blocks(bufnr)[6])
    for _, n in ipairs({ 14, 30 }) do
      ipynb.update_cell_outputs(bufnr, 1, nil, counted(n))
      local rows = blocks(bufnr)[6]
      assert.are.equal(12, #rows)
      assert.are.equal(string.format("│ ... %d earlier lines: <leader>jv", n - 11), rows[1])
      assert.are.equal("│ " .. n, rows[12])
    end
    ipynb.update_cell_outputs(other, 1, nil, counted(30))
    assert.are.equal("│ 1", blocks(other)[6][1])

    session.get(bufnr).runtime:set_cell({ index = 1, status = "idle" })
    output.running_changed(bufnr)
    local rows = blocks(bufnr)[6]
    assert.are.same({ "│ 1", "│ 11", "│ ... 19 more lines: <leader>jv" }, { rows[1], rows[11], rows[12] })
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
    vim.wo[notebook_win].colorcolumn = "80"
    vim.wo[notebook_win].signcolumn = "yes"
    vim.wo[notebook_win].relativenumber = true
    vim.wo[notebook_win].wrap = false

    vim.api.nvim_win_set_cursor(notebook_win, { 5, 0 })
    local scratch = output.open(bufnr, 5)
    assert.are.equal(scratch, vim.api.nvim_get_current_buf())
    assert.are.equal("cell 2 output", vim.fn.expand("%:t"))
    local wo = vim.wo[0]
    assert.are.same(
      { "", "no", "0", false, true, true },
      { wo.colorcolumn, wo.signcolumn, wo.foldcolumn, wo.relativenumber, wo.wrap, wo.linebreak }
    )
    assert.are.same({ "80", "yes" }, { vim.wo[notebook_win].colorcolumn, vim.wo[notebook_win].signcolumn })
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

  it("leaves margin columns free at the right of every row", function()
    output.setup({
      margin = 1,
      fill = true,
      gap = 1,
      max_lines = 3,
      header = function(width)
        return string.rep("-", width)
      end,
    })
    nb_cells[2].outputs = { stream(string.rep("abcdefghij", 200) .. "\n" .. string.rep("x", 30) .. "\n") }
    local bufnr = open_notebook(nb_cells)
    local info = vim.fn.getwininfo(vim.api.nvim_get_current_win())[1]
    local rows = blocks(bufnr)[6]
    output.setup({ margin = 0, fill = false, gap = 0, max_lines = 12, header = false })
    assert.are.equal(5, #rows)
    for r, row in ipairs(rows) do
      assert.are.equal(info.width - info.textoff - 1, vim.api.nvim_strwidth(row), "row " .. r)
    end
    assert.is_truthy(rows[5]:match("^│ %.%.%. "))
  end)

  it("sizes the full output split by the rows its text wraps to", function()
    local cap = math.floor(vim.o.lines / 2)
    nb_cells[2].outputs = { stream(string.rep("abcdefghij", 2000)) }
    nb_cells[4].outputs = { stream(string.rep("word ", 40) .. "\nend\n") }
    local bufnr = open_notebook(nb_cells)
    output.open(bufnr, 5)
    assert.are.equal(cap, vim.api.nvim_win_get_height(0))
    vim.cmd("close")

    output.open(bufnr, 13)
    local rows = vim.api.nvim_win_text_height(0, {}).all
    assert.is_true(rows > 3 and rows < cap)
    assert.are.equal(rows, vim.api.nvim_win_get_height(0))
    vim.cmd("close")

    nb_cells[4].outputs = { stream("short\n") }
    output.open(open_notebook(nb_cells), 13)
    assert.are.equal(3, vim.api.nvim_win_get_height(0))
    vim.cmd("close")
  end)
end)

describe("output.virt_lines with inline images", function()
  it("shows image rows whole and leaves them out of the cap", function()
    local text = { lines = {} }
    for i = 1, 5 do
      text.lines[i] = { tostring(i), "IpynbPeekOutput" }
    end
    local picture = { lines = { { "[image]", "IpynbPeekOutputPlaceholder" } }, kind = "image", image = {} }
    local function image_rows()
      return { { { "│ ", "x" }, { "img1", "x" } }, { { "│ ", "x" }, { "img2", "x" } } }
    end
    local virt = output.virt_lines({ text, picture }, 20, 3, "x", false, image_rows)
    assert.are.same({ "│ 1", "│ 2", "│ ... 3 more lines: x", "│ img1", "│ img2" }, vim.tbl_map(row_text, virt))
    virt = output.virt_lines({ text, picture }, 20, 3, "x", true, image_rows)
    assert.are.same({ "│ ... 3 earlier lines:", "│ 4", "│ 5", "│ img1", "│ img2" }, vim.tbl_map(row_text, virt))
    virt = output.virt_lines({ picture, text }, 20, 3, "x", true, image_rows)
    assert.are.same({ "│ img1", "│ img2", "│ ... 3 more lines: x", "│ 4", "│ 5" }, vim.tbl_map(row_text, virt))
    virt = output.virt_lines({ picture }, 20, 3, "x", false, function() end)
    assert.are.same({ "│ [image]" }, vim.tbl_map(row_text, virt))
  end)
end)

describe("inline images in notebook buffers", function()
  local image = require("ipynb-peek.image")
  local real_backend = image.backend
  -- PNG headers that decode whole: 640x480 and 200x100
  local BIG = vim.base64.encode("\137PNG\r\n\26\n\0\0\0\13IHDR\0\0\2\128\0\0\1\224\8\2\0\0\0\0")
  local SMALL = vim.base64.encode("\137PNG\r\n\26\n\0\0\0\13IHDR\0\0\0\200\0\0\0\100\8\2\0\0\0\0")
  local calls, stub

  local function png(data)
    return { output_type = "display_data", metadata = {}, data = { ["image/png"] = data, ["text/plain"] = "<Figure>" } }
  end

  before_each(function()
    calls = {}
    stub = {
      cell_size = function()
        return 10, 20
      end,
      transmit = function(id, path, cols, rows)
        calls[#calls + 1] = { "transmit", id, path, cols, rows }
      end,
      delete = function(id)
        calls[#calls + 1] = { "delete", id }
      end,
    }
    image.backend = function()
      return stub
    end
    output.setup({ enable = true, max_lines = 12, images = "inline", image_lines = 10 }, "x")
  end)

  after_each(function()
    image.backend = real_backend
    output.setup({ enable = false, images = "placeholder", fill = false })
    vim.cmd("silent! %bwipeout!")
  end)

  it("draws a PNG as placeholder cells between the text outputs and sends it once", function()
    local bufnr = open_notebook({ code_cell("c0", { "x" }, { stream("before\n"), png(BIG), stream("after\n") }) })
    local rows = blocks(bufnr)[1]
    assert.are.equal(12, #rows)
    assert.are.same({ "│ before", "│ after" }, { rows[1], rows[12] })
    -- 640x480 in 10x20 cells, 78 columns and 10 rows at most: 27x10
    local placeholder = vim.fn.nr2char(0x10EEEE)
    local first = vim.fn.nr2char(0x0305)
    assert.are.equal("│ " .. placeholder .. first .. first, vim.fn.strcharpart(rows[2], 0, 5))
    assert.are.equal(2 + 27 * 3, vim.fn.strchars(rows[2]))

    assert.are.equal(1, #calls)
    local id, path = calls[1][2], calls[1][3]
    assert.are.same({ "transmit", id, path, 27, 10 }, calls[1])
    assert.are.equal("\137PNG", vim.fn.readblob(path):sub(1, 4))
    local mark = vim.api.nvim_buf_get_extmarks(bufnr, ns, 0, -1, { details = true })[1]
    local hl = mark[4].virt_lines[2][2][2]
    assert.are.equal(id, vim.api.nvim_get_hl(0, { name = hl }).fg)

    vim.api.nvim_exec_autocmds("VimResized", {})
    vim.wait(100)
    assert.are.equal(1, #calls)
    -- a tmux client attaching from a new terminal window
    vim.api.nvim_exec_autocmds("FocusGained", {})
    assert.are.same(calls[1], calls[2])
  end)

  it("pads image rows with fill and leaves the placeholder cells' group alone", function()
    output.setup({ fill = true })
    local bufnr = open_notebook({ code_cell("c0", { "x" }, { png(BIG) }) })
    local text_width = vim.api.nvim_win_get_width(0) - vim.fn.getwininfo(vim.api.nvim_get_current_win())[1].textoff
    local mark = vim.api.nvim_buf_get_extmarks(bufnr, ns, 0, -1, { details = true })[1]
    local row = mark[4].virt_lines[1]
    assert.are.equal(3, #row)
    assert.are.equal("IpynbPeekImage" .. calls[1][2], row[2][2])
    assert.are.equal(string.rep(" ", text_width - 2 - 27), row[3][1])
  end)

  it("keeps the placeholder line without a backend or with images off", function()
    image.backend = function()
      return nil
    end
    local bufnr = open_notebook({ code_cell("c0", { "x" }, { png(BIG) }) })
    assert.are.same({ "│ [image/png 640x480: open the preview]" }, blocks(bufnr)[1])
    vim.cmd("silent! %bwipeout!")

    image.backend = function()
      return stub
    end
    output.setup({ images = "placeholder" })
    bufnr = open_notebook({ code_cell("c0", { "x" }, { png(BIG) }) })
    assert.are.same({ "│ [image/png 640x480: open the preview]" }, blocks(bufnr)[1])
    assert.are.same({}, calls)
  end)

  it("frees images on new outputs, on toggle and on wipe", function()
    local bufnr = open_notebook({ code_cell("c0", { "x" }, { png(BIG) }) })
    local first = calls[1][2]
    ipynb.update_cell_outputs(bufnr, 0, 2, { png(SMALL) })
    -- 200x100 at its own size
    local second, path = calls[2][2], calls[2][3]
    assert.are.same({ { "transmit", second, path, 20, 5 }, { "delete", first } }, { calls[2], calls[3] })
    assert.are.equal(5, #blocks(bufnr)[1])

    output.set(bufnr, "off")
    assert.are.same({ "delete", second }, calls[4])
    output.set(bufnr, "on")
    assert.are.equal("transmit", calls[5][1])
    assert.are.equal(1, vim.fn.filereadable(path))

    vim.cmd("bwipeout!")
    assert.are.same({ "delete", calls[5][2] }, calls[6])
    assert.are.equal(0, vim.fn.filereadable(path))
  end)

  it("places an image again when its cell comes back", function()
    local bufnr = open_notebook({
      code_cell("c0", { "a" }, { stream("a\n") }),
      code_cell("c1", { "b" }, { png(BIG) }),
    })
    assert.are.equal(1, #calls)
    local saved = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
    vim.api.nvim_buf_set_lines(bufnr, 3, -1, false, {})
    vim.api.nvim_exec_autocmds("TextChanged", { buffer = bufnr })
    assert.is_true(vim.wait(1000, function()
      return #calls == 2
    end))
    assert.are.same({ "delete", calls[1][2] }, calls[2])

    vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, saved)
    vim.api.nvim_exec_autocmds("TextChanged", { buffer = bufnr })
    assert.is_true(vim.wait(1000, function()
      return #calls == 3
    end))
    assert.are.equal("transmit", calls[3][1])
    assert.are.equal(10, #blocks(bufnr)[4])
  end)
end)

describe("output block edge", function()
  local image = require("ipynb-peek.image")
  local real_backend, real_grid, real_wrap = image.backend, image.grid, output.wrap
  local calls, grids, wraps

  local function u32(n)
    return string.char(math.floor(n / 16777216) % 256, math.floor(n / 65536) % 256, math.floor(n / 256) % 256, n % 256)
  end
  -- 2000x100: wide enough that the block width sets its columns
  local WIDE = vim.base64.encode("\137PNG\r\n\26\n\0\0\0\13IHDR" .. u32(2000) .. u32(100) .. "\8\2\0\0\0\0")

  local function png(data)
    return { output_type = "display_data", metadata = {}, data = { ["image/png"] = data, ["text/plain"] = "<Figure>" } }
  end

  local function text_width()
    return vim.api.nvim_win_get_width(0) - vim.fn.getwininfo(vim.api.nvim_get_current_win())[1].textoff
  end

  local function marks(bufnr)
    return vim.api.nvim_buf_get_extmarks(bufnr, ns, 0, -1, { details = true })
  end

  before_each(function()
    calls, grids, wraps = {}, 0, 0
    local stub = {
      cell_size = function()
        return 10, 20
      end,
      transmit = function(id, _, cols, rows)
        calls[#calls + 1] = { "transmit", id, cols, rows }
      end,
      delete = function(id)
        calls[#calls + 1] = { "delete", id }
      end,
    }
    image.backend = function()
      return stub
    end
    image.grid = function(...)
      grids = grids + 1
      return real_grid(...)
    end
    output.wrap = function(...)
      wraps = wraps + 1
      return real_wrap(...)
    end
  end)

  after_each(function()
    image.backend, image.grid, output.wrap = real_backend, real_grid, real_wrap
    output.setup({ enable = false, images = "placeholder", header = false, fill = false, gap = 0, edge = false })
    vim.cmd("silent! %bwipeout!")
  end)

  it("leaves every row as it was while off", function()
    output.setup({
      enable = true,
      fill = true,
      gap = 1,
      header = function()
        return "out"
      end,
    }, "x")
    local bufnr = open_notebook({ code_cell("c0", { "x" }, { stream("a\n") }) })
    local before = marks(bufnr)[1][4].virt_lines
    output.setup({ edge = { "┃", "Edge" } })
    assert.are_not.same(before, marks(bufnr)[1][4].virt_lines)
    output.setup({ edge = false })
    assert.are.same(before, marks(bufnr)[1][4].virt_lines)
  end)

  it("ends gap, header, text, more and image rows in the edge, in the last column", function()
    local widths = {}
    output.setup({
      enable = true,
      max_lines = 3,
      images = "inline",
      image_lines = 4,
      fill = true,
      gap = 1,
      header = function(width)
        widths[#widths + 1] = width
        return "out"
      end,
      edge = { "┃", "Edge" },
    }, "x")
    local bufnr = open_notebook({ code_cell("c0", { "x" }, { stream("a\nb\nc\nd\n"), png(WIDE) }) })
    local width = text_width()
    local virt = marks(bufnr)[1][4].virt_lines
    -- gap, header, two text rows, the more row, two image rows
    assert.are.equal(7, #virt)
    assert.are.same({ width - 1 }, widths)
    assert.are.same({ "transmit", calls[1][2], width - 3, 2 }, calls[1])
    for r, line in ipairs(virt) do
      assert.are.same({ "┃", "Edge" }, line[#line], "row " .. r)
      local used = 0
      for _, chunk in ipairs(line) do
        -- an image placeholder cell is one character and two diacritics
        local image_cells = type(chunk[2]) == "string" and chunk[2]:match("^IpynbPeekImage")
        used = used + (image_cells and vim.fn.strchars(chunk[1]) / 3 or vim.api.nvim_strwidth(chunk[1]))
      end
      assert.are.equal(width, used, "row " .. r)
    end
    assert.are.same({ { string.rep(" ", width - 1), "IpynbPeekOutputGap" }, { "┃", "Edge" } }, virt[1])
    assert.is_truthy(row_text(virt[2]):match("^out +┃$"))
    assert.is_truthy(row_text(virt[3]):match("^│ a +┃$"))
    assert.is_truthy(row_text(virt[4]):match("^│ b +┃$"))
    assert.is_truthy(row_text(virt[5]):match("^│ %.%.%. 2 more lines: x +┃$"))
    assert.are.equal("IpynbPeekImage" .. calls[1][2], virt[6][2][2])
  end)

  it("pads rows up to the edge without fill", function()
    output.setup({ enable = true, edge = { "┃", "Edge" } }, "x")
    local bufnr = open_notebook({ code_cell("c0", { "x" }, { stream("ab\n") }) })
    local width = text_width()
    assert.are.same({
      { "│ ", "IpynbPeekOutputGutter" },
      { "ab", "IpynbPeekOutput" },
      { string.rep(" ", width - 5) },
      { "┃", "Edge" },
    }, marks(bufnr)[1][4].virt_lines[1])
  end)

  it("asks a function for each cell's edge", function()
    local seen = {}
    output.setup({
      enable = true,
      edge = function(info)
        seen[#seen + 1] = { info.bufnr, info.cell, info.row }
        if info.cell ~= 2 then
          return { "|", "Edge" .. info.cell }
        end
      end,
    }, "x")
    local bufnr = open_notebook({
      code_cell("c1", { "a\n", "\n", "b" }, { stream("1\n") }),
      code_cell("c2", { "c" }, { stream("2\n") }),
      code_cell("c3", { "d" }, { stream("3\n") }),
    })
    assert.are.same({ { bufnr, 1, 4 }, { bufnr, 2, 7 }, { bufnr, 3, 10 } }, seen)
    local all = marks(bufnr)
    assert.are.same({ "|", "Edge1" }, all[1][4].virt_lines[1][4])
    assert.are.same({ { "│ ", "IpynbPeekOutputGutter" }, { "2", "IpynbPeekOutput" } }, all[2][4].virt_lines[1])
    assert.are.same({ "|", "Edge3" }, all[3][4].virt_lines[1][4])
  end)

  it("restyles a new highlight in place, without re-wrapping or images", function()
    local hl, mark = "Edge", "┃"
    output.setup({
      enable = true,
      images = "inline",
      image_lines = 4,
      edge = function()
        return { mark, hl }
      end,
    }, "x")
    local bufnr = open_notebook({ code_cell("c0", { "x" }, { stream(string.rep("word ", 30) .. "\n"), png(WIDE) }) })
    local before = marks(bufnr)[1][4].virt_lines
    local sent = #calls
    wraps, grids = 0, 0

    hl = "EdgeActive"
    output.restyle(bufnr)
    local after = marks(bufnr)[1][4].virt_lines
    assert.are.equal(#before, #after)
    for r, line in ipairs(after) do
      assert.are.same({ "┃", "EdgeActive" }, line[#line])
      assert.are.same(vim.list_slice(before[r], 1, #line - 1), vim.list_slice(line, 1, #line - 1))
    end
    assert.are.same({ 0, 0, sent }, { wraps, grids, #calls })

    -- a draw that finds only a new highlight takes the same path
    hl = "Edge"
    vim.api.nvim_exec_autocmds("TextChanged", { buffer = bufnr })
    assert.is_true(vim.wait(1000, function()
      local line = marks(bufnr)[1][4].virt_lines[1]
      return line[#line][2] == "Edge"
    end))
    assert.are.same({ 0, 0, sent }, { wraps, grids, #calls })

    -- new edge text is a new width: the block is drawn again
    mark = "||"
    output.restyle(bufnr)
    assert.is_true(vim.wait(1000, function()
      local line = marks(bufnr)[1][4].virt_lines[1]
      return line[#line][1] == "||"
    end))
    assert.is_true(wraps > 0)
    assert.is_true(grids > 0)
  end)

  it("drops the edge of a cell that no longer has one, from restyle or a draw", function()
    local on = true
    output.setup({
      enable = true,
      edge = function()
        return on and { "┃", "Edge" } or nil
      end,
    }, "x")
    local bufnr = open_notebook({ code_cell("c0", { "x" }, { stream("a\n") }) })
    local plain = { { "│ ", "IpynbPeekOutputGutter" }, { "a", "IpynbPeekOutput" } }
    local function first_row()
      return marks(bufnr)[1][4].virt_lines[1]
    end
    assert.are.same({ "┃", "Edge" }, first_row()[4])

    on = false
    output.restyle(bufnr)
    assert.is_true(vim.wait(1000, function()
      return vim.deep_equal(plain, first_row())
    end))

    on = true
    output.restyle(bufnr)
    assert.is_true(vim.wait(1000, function()
      return #first_row() == 4
    end))
    assert.are.same({ "┃", "Edge" }, first_row()[4])

    on = false
    vim.api.nvim_exec_autocmds("TextChanged", { buffer = bufnr })
    assert.is_true(vim.wait(1000, function()
      return vim.deep_equal(plain, first_row())
    end))
  end)

  it("restyles nothing for a block whose mark is gone", function()
    local hl = "Edge"
    output.setup({
      enable = true,
      edge = function()
        return { "┃", hl }
      end,
    }, "x")
    local bufnr = open_notebook({ code_cell("c0", { "x" }, { stream("a\n") }) })
    vim.api.nvim_buf_clear_namespace(bufnr, ns, 0, -1)
    hl = "EdgeActive"
    assert.has_no.errors(function()
      output.restyle(bufnr)
    end)
    assert.are.same({}, marks(bufnr))
  end)

  it("cuts the more row to a narrow block, so the edge stays in the last column", function()
    local lines = {}
    for i = 1, 4 do
      lines[i] = { tostring(i), "IpynbPeekOutput" }
    end
    local parts = { { lines = lines } }
    local virt = output.virt_lines(parts, 19, 3, "<leader>io", false, nil, { "│", "Edge" })
    for r, line in ipairs(virt) do
      assert.are.same({ "│", "Edge" }, line[#line], "row " .. r)
      assert.are.equal(22, vim.api.nvim_strwidth(row_text(line)), "row " .. r)
    end
    assert.are.equal("│ ... 2 more lines:  │", row_text(virt[3]))
    assert.are.equal("│ ... 2 more lines:", row_text(output.virt_lines(parts, 19, 3, "<leader>io")[3]))
  end)

  it("cuts the more row to a narrow block without an edge too", function()
    local lines = {}
    for i = 1, 500 do
      lines[i] = { "line " .. i, "IpynbPeekOutput" }
    end
    for cap = 1, 3 do
      for _, follow in ipairs({ false, true }) do
        local virt = output.virt_lines({ { lines = lines } }, 20, cap, ":IpynbPeekOutputOpen", follow)
        for r, line in ipairs(virt) do
          assert.is_true(vim.api.nvim_strwidth(row_text(line)) <= 22, ("cap %d row %d"):format(cap, r))
        end
      end
    end
  end)
end)

-- Last in the file: these specs hand the spec coroutine back to the main loop
-- after each key, so keys run one per idle cycle and fire the events a person
-- typing gets. Keys fed as one string would merge those events.
describe("output blocks while typing", function()
  local image = require("ipynb-peek.image")
  local real_backend, real_wrap, real_getwininfo = image.backend, output.wrap, vim.fn.getwininfo
  local bufnr, seen

  local function idle(ms)
    local co = coroutine.running()
    vim.defer_fn(function()
      coroutine.resume(co)
    end, ms or 150)
    coroutine.yield()
  end

  local function press(...)
    for _, key in ipairs({ ... }) do
      seen = {}
      vim.api.nvim_input(key)
      idle()
    end
  end

  --- 1-based row and column of the first output mark.
  local function at()
    local mark = vim.api.nvim_buf_get_extmarks(bufnr, ns, 0, -1, {})[1]
    return mark and { mark[2] + 1, mark[3] }
  end

  --- What at() and {extra} gave at the last {event} of the last key, after
  --- the plugin's own handlers ran.
  local function at_event(event)
    for i = #seen, 1, -1 do
      if seen[i][1] == event then
        return seen[i][2], seen[i][3]
      end
    end
    error(event .. " did not fire", 2)
  end

  local function open(nb_cells, cursor, extra)
    bufnr = open_notebook(nb_cells)
    vim.api.nvim_win_set_cursor(0, cursor)
    seen = {}
    local group = vim.api.nvim_create_augroup("OutputSpecTyping", { clear = true })
    local events = { "InsertEnter", "CursorMovedI", "TextChangedI", "InsertLeave", "ModeChanged", "TextChanged" }
    for _, event in ipairs(events) do
      vim.api.nvim_create_autocmd(event, {
        group = group,
        buffer = bufnr,
        callback = function()
          seen[#seen + 1] = { event, at(), extra and extra() }
        end,
      })
    end
  end

  -- rows: 1 "# %%", 2 "x = 1", 3 "print(x)", 4 "", 5 "# %%", 6 "y = 2"
  local function two_cells()
    return {
      code_cell("c1", { "x = 1\n", "print(x)" }, { stream("1\n") }),
      code_cell("c2", { "y = 2" }, { stream("2\n") }),
    }
  end

  local function rows(first, last)
    return vim.api.nvim_buf_get_lines(bufnr, first - 1, last, false)
  end

  before_each(function()
    output.setup({ enable = true, max_lines = 12 }, "x")
  end)

  after_each(function()
    if vim.api.nvim_get_mode().mode ~= "n" then
      press("<Esc>")
    end
    image.backend, output.wrap, vim.fn.getwininfo = real_backend, real_wrap, real_getwininfo
    pcall(vim.api.nvim_del_augroup_by_name, "OutputSpecTyping")
    output.setup({ enable = false, images = "placeholder" })
    vim.cmd("silent! %bwipeout!")
  end)

  it("puts the row o opens under the last code row above the block at once", function()
    open(two_cells(), { 3, 0 })
    assert.are.same({ 3, 8 }, at())
    press("o")
    assert.are.same({ "print(x)", "", "" }, rows(3, 5))
    assert.are.same({ 4, 0 }, at_event("InsertEnter"))
    assert.are.same({ 4, 0 }, at_event("TextChangedI"))
    assert.are.same({ "│ 1" }, blocks(bufnr)[3])
  end)

  it("leaves the block in place when the first character is typed", function()
    open(two_cells(), { 3, 0 })
    press("o", "a")
    assert.are.same({ 4, 1 }, at_event("CursorMovedI"))
    assert.are.same({ 4, 1 }, at_event("TextChangedI"))
    idle(100)
    assert.are.same({ 4, 1 }, at())
  end)

  it("lets its right gravity carry the block onto the row Enter splits off the last code row", function()
    open(two_cells(), { 3, 0 })
    press("A", "<CR>")
    assert.are.same({ "print(x)", "", "" }, rows(3, 5))
    assert.are.same({ 4, 0 }, at_event("CursorMovedI"))
    assert.are.same({ 4, 0 }, at_event("TextChangedI"))
  end)

  it("drops a row left blank under the block again on leaving Insert mode", function()
    open(two_cells(), { 3, 0 })
    press("o")
    assert.are.same({ 4, 0 }, at_event("TextChangedI"))
    press("<Esc>")
    assert.are.same({ "", "" }, rows(4, 5))
    assert.are.same({ 3, 8 }, at_event("InsertLeave"))
    idle(100)
    assert.are.same({ 3, 8 }, at())
  end)

  it("pulls in the blank row after the code that i starts Insert mode on", function()
    open(two_cells(), { 4, 0 })
    press("i")
    assert.are.same({ 4, 0 }, at_event("InsertEnter"))
    assert.are.same({ 4, 0 }, at())
    press("<Esc>")
    assert.are.same({ 3, 8 }, at_event("InsertLeave"))
  end)

  it("drops the held row at once when Ctrl-C leaves Insert mode", function()
    open(two_cells(), { 4, 0 })
    press("i")
    assert.are.same({ 4, 0 }, at())
    press("<C-c>")
    assert.are.equal("n", vim.api.nvim_get_mode().mode)
    assert.are.same({ 3, 8 }, at_event("ModeChanged"))
    -- no text changed, so no later draw would catch it
    idle(100)
    assert.are.same({ 3, 8 }, at())
  end)

  it("keeps the held row while a Ctrl-O command is pending", function()
    open(two_cells(), { 4, 0 })
    press("i", "<C-o>")
    assert.are.equal("niI", vim.api.nvim_get_mode().mode)
    assert.are.same({ 4, 0 }, at_event("ModeChanged"))
    press("<Esc>")
    assert.are.equal("i", vim.api.nvim_get_mode().mode)
    assert.are.same({ 4, 0 }, at())
  end)

  it("drops the held row when Insert mode moves to another window", function()
    open(two_cells(), { 4, 0 })
    vim.cmd("vsplit")
    vim.api.nvim_win_set_buf(0, vim.api.nvim_create_buf(false, true))
    vim.cmd("wincmd p")
    press("i")
    assert.are.same({ 4, 0 }, at())
    press("<Cmd>wincmd p<CR>")
    assert.are.equal("i", vim.api.nvim_get_mode().mode)
    assert.are_not.equal(bufnr, vim.api.nvim_get_current_buf())
    assert.are.same({ 3, 8 }, at())
    press("<Cmd>wincmd p<CR>")
    assert.are.same({ 4, 0 }, at())
    vim.cmd("only")
  end)

  it("keeps a whitespace-only row from autoindent above the block", function()
    open({ code_cell("c1", { "for i in range(3):\n", "    y = i" }, { stream("0\n") }) }, { 3, 0 })
    vim.bo[bufnr].autoindent = true
    press("o")
    local indent = rows(4, 4)[1]
    assert.is_truthy(indent:match("^ +$"))
    assert.are.same({ 4, #indent }, at_event("TextChangedI"))
    press("z")
    assert.are.same({ 4, #indent + 1 }, at_event("TextChangedI"))
  end)

  it("keeps the block of the last cell under the row o opens at the end of the buffer", function()
    local function last_block()
      local marks = vim.api.nvim_buf_get_extmarks(bufnr, ns, 0, -1, {})
      return { marks[#marks][2] + 1, marks[#marks][3] }
    end
    open(two_cells(), { 6, 0 }, last_block)
    assert.are.same({ 6, 5 }, last_block())
    press("o")
    assert.are.equal(7, vim.api.nvim_buf_line_count(bufnr))
    assert.are.same({ 7, 0 }, select(2, at_event("TextChangedI")))
    press("b")
    assert.are.same({ 7, 1 }, select(2, at_event("TextChangedI")))
  end)

  it("moves the block up at once when x empties the last code row", function()
    open({
      code_cell("c1", { "x = 1\n", "z" }, { stream("1\n") }),
      code_cell("c2", { "y = 2" }, { stream("2\n") }),
    }, { 3, 0 })
    assert.are.same({ 3, 1 }, at())
    press("x")
    assert.are.same({ "x = 1", "", "" }, rows(2, 4))
    assert.are.same({ 2, 5 }, at_event("TextChanged"))
  end)

  it("moves the block up at once when the row typed under the code becomes a marker", function()
    open(two_cells(), { 4, 0 })
    press("i", "#", " ", "%")
    assert.are.same({ 4, 3 }, at_event("TextChangedI"))
    press("%")
    assert.are.same({ "print(x)", "# %%", "# %%" }, rows(3, 5))
    assert.are.same({ 3, 8 }, at_event("TextChangedI"))
  end)

  it("draws nothing while the cursor moves over code rows in Insert mode", function()
    open(two_cells(), { 2, 0 })
    press("i")
    -- every draw reads back where each block is
    local real_get = vim.api.nvim_buf_get_extmark_by_id
    local reads = 0
    vim.api.nvim_buf_get_extmark_by_id = function(...)
      reads = reads + 1
      return real_get(...)
    end
    local ok, err = pcall(press, "<Down>", "<End>", "<Up>")
    vim.api.nvim_buf_get_extmark_by_id = real_get
    assert(ok, err)
    assert.are.same({ 2, 5 }, vim.api.nvim_win_get_cursor(0))
    assert.are.equal(0, reads)
  end)

  it("keeps the row being typed in its cell for timer and kernel draws", function()
    open(two_cells(), { 3, 0 })
    press("o")
    assert.are.same({ 4, 0 }, at_event("TextChangedI"))
    vim.api.nvim_exec_autocmds("VimResized", {})
    idle(100)
    assert.are.equal("i", vim.api.nvim_get_mode().mode)
    assert.are.same({ 4, 0 }, at())
    ipynb.update_cell_outputs(bufnr, 0, 2, { stream("fresh\n") })
    assert.are.same({ "│ fresh" }, blocks(bufnr)[3])
  end)

  it("places the block at once without reading the width or sending images", function()
    local calls, wraps = {}, 0
    local stub = {
      cell_size = function()
        return 10, 20
      end,
      transmit = function(id)
        calls[#calls + 1] = { "transmit", id }
      end,
      delete = function(id)
        calls[#calls + 1] = { "delete", id }
      end,
    }
    image.backend = function()
      return stub
    end
    output.wrap = function(...)
      wraps = wraps + 1
      return real_wrap(...)
    end
    output.setup({ images = "inline", image_lines = 4 })
    local png = vim.base64.encode("\137PNG\r\n\26\n\0\0\0\13IHDR\0\0\2\128\0\0\1\224\8\2\0\0\0\0")
    local outputs = {
      stream(string.rep("word ", 40) .. "\n"),
      { output_type = "display_data", metadata = {}, data = { ["image/png"] = png, ["text/plain"] = "<Figure>" } },
    }
    open({ code_cell("c1", { "x = 1" }, outputs) }, { 2, 0 }, function()
      return { wraps, #calls }
    end)
    assert.are.same({ { "transmit", calls[1][2] } }, calls)
    -- a window that reports another text offset than the last draw used
    vim.fn.getwininfo = function(...)
      local info = real_getwininfo(...)
      for _, win in ipairs(info) do
        win.textoff = win.textoff + 10
      end
      return info
    end
    wraps = 0
    press("o")
    local pos, counts = at_event("TextChangedI")
    assert.are.same({ 3, 0 }, pos)
    assert.are.same({ 0, 1 }, counts)
    -- the debounced draw does read it
    idle(100)
    assert.is_true(wraps > 0)
  end)
end)
