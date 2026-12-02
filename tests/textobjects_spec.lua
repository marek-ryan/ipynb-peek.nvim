local cells = require("ipynb-peek.cells")
local textobjects = require("ipynb-peek.textobjects")
local runtime = require("ipynb-peek.runtime")

local function make_buffer(lines)
  local bufnr = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, lines)
  vim.api.nvim_set_current_buf(bufnr)
  return bufnr
end

local lines = { "# %%", "a = 1", "b = 2", "# %%", "c = 3", "# %%", "# %%", "d = 4" }

describe("textobjects.range", function()
  it("inner excludes the marker, around includes it", function()
    local parsed = cells.parse(make_buffer(lines))
    assert.are.same({ 2, 3 }, { textobjects.range(parsed[1], "inner") })
    assert.are.same({ 1, 3 }, { textobjects.range(parsed[1], "around") })
  end)

  it("has no inner range for a bare marker", function()
    local parsed = cells.parse(make_buffer(lines))
    assert.is_nil(textobjects.range(parsed[3], "inner"))
    assert.are.same({ 6, 6 }, { textobjects.range(parsed[3], "around") })
  end)
end)

describe("textobjects.select", function()
  it("`vic` selects the body linewise", function()
    make_buffer(lines)
    vim.api.nvim_win_set_cursor(0, { 3, 0 })
    textobjects.select("inner")
    assert.are.equal("V", vim.fn.mode())
    assert.are.equal(2, vim.fn.line("v"))
    assert.are.equal(3, vim.fn.line("."))
    vim.cmd("normal! \27")
  end)

  it("`dac` deletes the cell including its marker", function()
    local bufnr = make_buffer(lines)
    vim.api.nvim_win_set_cursor(0, { 5, 0 })
    textobjects.select("around")
    vim.cmd("normal! d")
    assert.are.same(
      { "# %%", "a = 1", "b = 2", "# %%", "# %%", "d = 4" },
      vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
    )
  end)
end)

describe("textobjects boundary, error, and stale motions", function()
  local parsed
  before_each(function()
    parsed = cells.parse(make_buffer(lines))
  end)

  it("finds next and previous markers", function()
    assert.are.equal(4, textobjects.boundary_target(parsed, 2, "next"))
    assert.is_nil(textobjects.boundary_target(parsed, 7, "next"))
    assert.are.equal(4, textobjects.boundary_target(parsed, 5, "prev"))
    assert.are.equal(1, textobjects.boundary_target(parsed, 4, "prev"))
    assert.is_nil(textobjects.boundary_target(parsed, 1, "prev"))
  end)

  it("walks to next and previous errored cell", function()
    local errors = { [0] = false, [1] = true, [2] = false, [3] = true }
    local has_error = function(i)
      return errors[i] == true
    end
    assert.are.equal(4, textobjects.error_target(parsed, 1, "next", has_error))
    assert.are.equal(7, textobjects.error_target(parsed, 4, "next", has_error))
    assert.is_nil(textobjects.error_target(parsed, 7, "next", has_error))
    assert.are.equal(4, textobjects.error_target(parsed, 7, "prev", has_error))
  end)

  it("walks to next and previous stale cell (]s / [s)", function()
    local stale = { [0] = false, [1] = true, [2] = false, [3] = true }
    local is_stale = function(i)
      return stale[i] == true
    end
    assert.are.equal(4, textobjects.stale_target(parsed, 1, "next", is_stale))
    assert.are.equal(7, textobjects.stale_target(parsed, 4, "next", is_stale))
    assert.is_nil(textobjects.stale_target(parsed, 7, "next", is_stale))
    assert.are.equal(4, textobjects.stale_target(parsed, 7, "prev", is_stale))
    assert.is_nil(textobjects.stale_target(parsed, 4, "prev", is_stale))
  end)

  it("finds no previous errored or stale cell from above the first marker", function()
    local preamble = cells.parse(make_buffer({ "import os", "", "# %%", "a", "# %%", "b" }))
    local every = function()
      return true
    end
    assert.is_nil(textobjects.error_target(preamble, 1, "prev", every))
    assert.is_nil(textobjects.stale_target(preamble, 2, "prev", every))
    assert.are.equal(3, textobjects.error_target(preamble, 1, "next", every))
  end)
end)

describe("runtime", function()
  local rt

  before_each(function()
    rt = runtime.new()
  end)

  it("tracks error cells, busy time, and stale map", function()
    rt:set_cell({ index = 2, status = "idle", has_error = true })
    assert.is_true(rt:has_error(2))
    assert.is_false(rt:has_error(0))

    rt:set_cell({ index = 1, status = "busy" })
    local index = rt:busy()
    assert.are.equal(1, index)
    rt:set_cell({ index = 1, status = "idle" })
    assert.is_nil(rt:busy())

    rt:set_stale({ ["0"] = { edited = true }, ["2"] = { edited = false } })
    assert.is_true(rt:is_stale(0))
    assert.is_false(rt:is_stale(1))
    assert.is_true(rt:is_stale(2))
    assert.are.equal(2, rt:stale_count())
  end)
end)

describe("error and stale jumps before a session", function()
  local ipynb = require("ipynb-peek.ipynb")
  local orig_notify = vim.notify
  local messages

  local function code(id, source, outputs)
    return {
      id = id,
      cell_type = "code",
      metadata = vim.empty_dict(),
      execution_count = vim.NIL,
      outputs = outputs,
      source = source,
    }
  end

  local function open_notebook()
    local path = vim.fn.tempname() .. ".ipynb"
    local text = ipynb.encode_notebook({
      nbformat = 4,
      nbformat_minor = 5,
      metadata = vim.empty_dict(),
      cells = {
        code("c1", { "a = 1" }, {}),
        code("c2", { "1 / 0" }, {
          {
            output_type = "error",
            ename = "ZeroDivisionError",
            evalue = "division by zero",
            traceback = { "ZeroDivisionError: division by zero" },
          },
        }),
        code("c3", { "b = 2" }, { { output_type = "stream", name = "stdout", text = "ok\n" } }),
      },
    })
    vim.fn.writefile(vim.split(text, "\n", { plain = true }), path, "b")
    local bufnr = vim.api.nvim_create_buf(false, false)
    vim.api.nvim_buf_set_name(bufnr, path)
    vim.api.nvim_set_current_buf(bufnr)
    ipynb.read_buffer(bufnr, path)
    return bufnr
  end

  before_each(function()
    messages = {}
    vim.notify = function(msg)
      messages[#messages + 1] = msg
    end
  end)

  after_each(function()
    vim.notify = orig_notify
    vim.cmd("silent! %bwipeout!")
  end)

  it("jumps to a cell whose saved outputs hold an error", function()
    local parsed = cells.parse(open_notebook())
    vim.api.nvim_win_set_cursor(0, { 1, 0 })
    textobjects.jump_error("next")
    assert.are.equal(parsed[2].start_line, vim.fn.line("."))
    textobjects.jump_error("next")
    assert.are.same({ "[ipynb-peek] no next cell with an error" }, messages)
    vim.api.nvim_win_set_cursor(0, { parsed[3].start_line, 0 })
    textobjects.jump_error("prev")
    assert.are.equal(parsed[2].start_line, vim.fn.line("."))
  end)

  it("says nothing has run yet when asked for a stale cell", function()
    open_notebook()
    vim.api.nvim_win_set_cursor(0, { 1, 0 })
    textobjects.jump_stale("next")
    assert.are.same({ "[ipynb-peek] no stale cell: nothing has run yet" }, messages)
    assert.are.equal(1, vim.fn.line("."))
  end)
end)
