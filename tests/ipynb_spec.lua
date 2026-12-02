local ipynb = require("ipynb-peek.ipynb")

describe("ipynb pure Lua reader/writer", function()
  it("handles empty/brand-new notebook input with valid nbformat 4.5 skeleton", function()
    local nb = ipynb.decode_notebook("")
    assert.are.equal(4, nb.nbformat)
    assert.are.equal(5, nb.nbformat_minor)
    assert.are.same({}, nb.cells)

    local encoded = ipynb.encode_notebook(nb)
    assert.is_truthy(encoded:find('"metadata": {}', 1, true))
    assert.is_truthy(encoded:find('"cells": []', 1, true))
    -- Pretty-printed across multiple lines
    assert.is_truthy(encoded:find("\n", 1, true))
  end)

  it("generates unique valid nbformat 4.5 cell ids when missing", function()
    local nb = ipynb.from_lines({ "# %%", "a = 1", "", "# %%", "b = 2" }, {})
    assert.are.equal(2, #nb.cells)
    local id1, id2 = nb.cells[1].id, nb.cells[2].id
    assert.is_truthy(type(id1) == "string" and id1:match("^[a-zA-Z0-9%-_]+$"))
    assert.is_truthy(type(id2) == "string" and id2:match("^[a-zA-Z0-9%-_]+$"))
    assert.are_not.equal(id1, id2)

    local encoded = ipynb.encode_notebook(nb)
    local decoded = vim.json.decode(encoded)
    assert.are.equal(id1, decoded.cells[1].id)
    assert.are.equal(id2, decoded.cells[2].id)
  end)

  it("round-trips code, markdown, raw, metadata, tags, editable/deletable, outputs", function()
    local original_json = vim.json.encode({
      nbformat = 4,
      nbformat_minor = 5,
      metadata = {
        kernelspec = { name = "python3", display_name = "Python 3" },
      },
      cells = {
        {
          id = "cell-md",
          cell_type = "markdown",
          metadata = { tags = { "intro" } },
          source = { "# Title\n", "\n", "Some prose" },
        },
        {
          id = "cell-code",
          cell_type = "code",
          execution_count = 3,
          metadata = {
            tags = { "skip-run-all", "a'b" },
            editable = false,
            deletable = false,
            custom_key = "keep-me",
          },
          source = { "# !TODO keep comment\n", "x = 1" },
          outputs = {
            { output_type = "stream", name = "stdout", text = { "hi\n" } },
            {
              output_type = "execute_result",
              execution_count = 3,
              data = { ["text/plain"] = "1" },
              metadata = vim.empty_dict(),
            },
          },
        },
        {
          id = "cell-raw",
          cell_type = "raw",
          metadata = vim.empty_dict(),
          source = { "raw line" },
        },
      },
    })

    local nb = ipynb.decode_notebook(original_json)
    local lines, state = ipynb.to_lines(nb)

    assert.are.equal('# %% [markdown] tags=["intro"]', lines[1])
    assert.are.equal("# # Title", lines[2])
    assert.are.equal("#", lines[3])
    assert.are.equal("# Some prose", lines[4])
    assert.are.equal("", lines[5])
    assert.is_truthy(lines[6]:find("editable=false", 1, true))
    assert.is_truthy(lines[6]:find("deletable=false", 1, true))

    local rebuilt = ipynb.from_lines(lines, state)
    assert.are.equal(3, #rebuilt.cells)
    assert.are.equal("cell-md", rebuilt.cells[1].id)
    assert.are.same({ "# Title\n", "\n", "Some prose" }, rebuilt.cells[1].source)
    assert.are.equal("cell-code", rebuilt.cells[2].id)
    assert.are.equal(3, rebuilt.cells[2].execution_count)
    assert.are.equal("keep-me", rebuilt.cells[2].metadata.custom_key)
    assert.are.same({ "skip-run-all", "a'b" }, rebuilt.cells[2].metadata.tags)
    assert.is_false(rebuilt.cells[2].metadata.editable)
    assert.is_false(rebuilt.cells[2].metadata.deletable)
    assert.are.equal(2, #rebuilt.cells[2].outputs)
    assert.are.equal("raw", rebuilt.cells[3].cell_type)
    assert.are.same({ "raw line" }, rebuilt.cells[3].source)

    local json_out = ipynb.encode_notebook(rebuilt)
    assert.is_nil(json_out:find('"metadata": []', 1, true))
    assert.is_nil(json_out:find('"metadata":[]', 1, true))
    local reparsed = vim.json.decode(json_out)
    assert.are.equal("python3", reparsed.metadata.kernelspec.name)
    assert.are.equal(3, reparsed.cells[2].execution_count)
  end)

  it("preserves buffer on undo after read_buffer and marks modified on output update", function()
    local tmp = vim.fn.tempname() .. ".ipynb"
    local initial = ipynb.encode_notebook({
      nbformat = 4,
      nbformat_minor = 5,
      metadata = vim.empty_dict(),
      cells = {
        {
          id = "c0",
          cell_type = "code",
          metadata = vim.empty_dict(),
          execution_count = vim.NIL,
          outputs = {},
          source = { "a = 1" },
        },
      },
    })
    vim.fn.writefile(vim.split(initial, "\n", { plain = true }), tmp)

    local bufnr = vim.api.nvim_create_buf(false, false)
    vim.api.nvim_set_current_buf(bufnr)
    ipynb.read_buffer(bufnr, tmp)
    assert.are.equal("python", vim.bo[bufnr].filetype)
    assert.is_false(vim.bo[bufnr].modified)
    assert.are.same({ "# %%", "a = 1" }, vim.api.nvim_buf_get_lines(bufnr, 0, -1, false))

    -- Pressing undo immediately after opening must NOT wipe the buffer
    vim.cmd("silent! undo")
    assert.are.same({ "# %%", "a = 1" }, vim.api.nvim_buf_get_lines(bufnr, 0, -1, false))

    -- Updating outputs sets modified = true so :x/:q don't silently drop them
    ipynb.update_cell_outputs(bufnr, 0, 1, {
      { output_type = "stream", name = "stdout", text = "ok\n" },
    })
    assert.is_true(vim.bo[bufnr].modified)

    ipynb.write_buffer(bufnr, tmp)
    assert.is_false(vim.bo[bufnr].modified)

    local saved = table.concat(vim.fn.readfile(tmp), "\n")
    local decoded = vim.json.decode(saved)
    assert.are.equal(1, decoded.cells[1].execution_count)
    assert.are.same({ "ok\n" }, decoded.cells[1].outputs[1].text)
    assert.are.equal("c0", decoded.cells[1].id)
    os.remove(tmp)
  end)

  it("handles repeated output reports from a running cell", function()
    local tmp = vim.fn.tempname() .. ".ipynb"
    local initial = ipynb.encode_notebook({
      nbformat = 4,
      nbformat_minor = 5,
      metadata = vim.empty_dict(),
      cells = {
        {
          id = "c0",
          cell_type = "code",
          metadata = vim.empty_dict(),
          execution_count = vim.NIL,
          outputs = {},
          source = { "a = 1" },
        },
      },
    })
    vim.fn.writefile(vim.split(initial, "\n", { plain = true }), tmp)
    local bufnr = vim.api.nvim_create_buf(false, false)
    vim.api.nvim_set_current_buf(bufnr)
    ipynb.read_buffer(bufnr, tmp)

    local function report(text)
      ipynb.update_cell_outputs(bufnr, 0, 1, { { output_type = "stream", name = "stdout", text = text } })
    end

    report("1\n")
    assert.is_true(vim.bo[bufnr].modified)
    ipynb.write_buffer(bufnr, tmp)
    local saved = vim.fn.readfile(tmp)

    -- The idle event repeats the last live one: nothing left to save
    report("1\n")
    assert.is_false(vim.bo[bufnr].modified)
    assert.are.same(saved, vim.fn.readfile(tmp))

    -- Same outputs, edited source: the stored source still follows the buffer
    vim.api.nvim_buf_set_lines(bufnr, 1, 2, false, { "a = 2" })
    report("1\n")
    assert.are.equal("a = 2", vim.b[bufnr].ipynb_state.cells[1].source)

    ipynb.write_buffer(bufnr, tmp)
    report("1\n2\n")
    assert.is_true(vim.bo[bufnr].modified)
    assert.are.same({ "1\n", "2\n" }, vim.b[bufnr].ipynb_state.cells[1].outputs[1].text)
    os.remove(tmp)
  end)

  it("stores kernel outputs as nbformat line lists and leaves outputs from disk alone", function()
    local tmp = vim.fn.tempname() .. ".ipynb"
    local function code_cell(id, source, outputs)
      return {
        id = id,
        cell_type = "code",
        metadata = vim.empty_dict(),
        execution_count = vim.NIL,
        outputs = outputs,
        source = { source },
      }
    end
    local initial = ipynb.encode_notebook({
      nbformat = 4,
      nbformat_minor = 5,
      metadata = vim.empty_dict(),
      cells = {
        code_cell("c0", "a = 1", { { output_type = "stream", name = "stdout", text = "x\ny\n" } }),
        code_cell("c1", "b = 2", {}),
      },
    })
    vim.fn.writefile(vim.split(initial, "\n", { plain = true }), tmp, "b")

    local bufnr = vim.api.nvim_create_buf(false, false)
    vim.api.nvim_set_current_buf(bufnr)
    ipynb.read_buffer(bufnr, tmp)
    ipynb.update_cell_outputs(bufnr, 1, 1, {
      { output_type = "stream", name = "stdout", text = "one\r\ntwo\rthree\nfour" },
      {
        output_type = "display_data",
        metadata = {},
        data = {
          ["text/plain"] = "<Figure>",
          ["text/html"] = "<b>\nbold\226\128\168</b>\n",
          ["text/markdown"] = "",
          ["image/svg+xml"] = "<svg>\n</svg>",
          ["image/png"] = "aGk=\n",
          ["application/json"] = { key = "1\n2" },
        },
      },
    })
    ipynb.write_buffer(bufnr, tmp)

    local saved = table.concat(vim.fn.readfile(tmp, "b"), "\n")
    local decoded = vim.json.decode(saved)
    assert.are.equal("x\ny\n", decoded.cells[1].outputs[1].text)

    local outputs = decoded.cells[2].outputs
    assert.are.same({ "one\r\n", "two\r", "three\n", "four" }, outputs[1].text)
    local data = outputs[2].data
    assert.are.same({ "<Figure>" }, data["text/plain"])
    assert.are.same({ "<b>\n", "bold\226\128\168", "</b>\n" }, data["text/html"])
    assert.are.same({ "<svg>\n", "</svg>" }, data["image/svg+xml"])
    assert.are.equal("aGk=\n", data["image/png"])
    assert.are.equal("1\n2", data["application/json"].key)
    assert.is_not_nil(saved:find('"text/markdown": []', 1, true))
    os.remove(tmp)
  end)
end)

describe("ipynb output reports after cell edits", function()
  local function code(id, source, ec, text)
    return {
      id = id,
      cell_type = "code",
      metadata = vim.empty_dict(),
      execution_count = ec or vim.NIL,
      outputs = text and { { output_type = "stream", name = "stdout", text = { text } } } or {},
      source = { source },
    }
  end

  local function md(id, source)
    return { id = id, cell_type = "markdown", metadata = vim.empty_dict(), source = { source } }
  end

  local OLD_IDS = { c0 = true, m0 = true, c1 = true }
  local path, bufnr, original

  -- Buffer lines:
  -- 1 "# %%"            2 "a = 1"      3 ""
  -- 4 "# %% [markdown]" 5 "# # Title"  6 ""
  -- 7 "# %%"            8 "b = 2"
  before_each(function()
    path = vim.fn.tempname() .. ".ipynb"
    original = ipynb.encode_notebook({
      nbformat = 4,
      nbformat_minor = 5,
      metadata = vim.empty_dict(),
      cells = { code("c0", "a = 1", 1, "a\n"), md("m0", "# Title"), code("c1", "b = 2", 2, "b\n") },
    })
    vim.fn.writefile(vim.split(original, "\n", { plain = true }), path, "b")
    bufnr = vim.api.nvim_create_buf(false, false)
    vim.api.nvim_set_current_buf(bufnr)
    ipynb.read_buffer(bufnr, path)
  end)

  after_each(function()
    vim.api.nvim_buf_delete(bufnr, { force = true })
    os.remove(path)
  end)

  local function report(index, ec, text)
    ipynb.update_cell_outputs(bufnr, index, ec, {
      { output_type = "stream", name = "stdout", text = text },
    })
    local stored = vim.b[bufnr].ipynb_state.cells
    local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
    local count = #ipynb.saved_cells(lines, require("ipynb-peek.cells").parse(bufnr))
    assert.are.equal(count, #stored)
    for i = 1, count do
      assert.are.equal("table", type(stored[i]))
    end
  end

  local function save()
    ipynb.write_buffer(bufnr, path)
    assert.is_false(vim.bo[bufnr].modified)
    return table.concat(vim.fn.readfile(path, "b"), "\n")
  end

  --- Each expected cell is { source, outputs = { texts }, ec, id }; id = false
  --- asks for a generated id that no original cell had.
  local function assert_cells(saved, expected)
    local decoded = vim.json.decode(saved)
    assert.are.equal(#expected, #decoded.cells)
    local seen = {}
    for i, want in ipairs(expected) do
      local got = decoded.cells[i]
      assert.are.equal(want[1], table.concat(got.source), "source of cell " .. i)
      if want.id then
        assert.are.equal(want.id, got.id, "id of cell " .. i)
      else
        assert.is_nil(OLD_IDS[got.id], "id of cell " .. i)
      end
      assert.is_nil(seen[got.id])
      seen[got.id] = true
      if got.cell_type == "code" then
        local texts = {}
        for j, out in ipairs(got.outputs) do
          texts[j] = table.concat(out.text)
        end
        assert.are.same(want.outputs or {}, texts, "outputs of cell " .. i)
        assert.are.equal(want.ec or vim.NIL, got.execution_count, "execution_count of cell " .. i)
      else
        assert.is_nil(got.outputs)
        assert.is_nil(want.outputs)
      end
    end
  end

  it("saves a new code cell's outputs after appending markdown and code", function()
    vim.api.nvim_buf_set_lines(bufnr, -1, -1, false, { "", "# %% [markdown]", "# notes", "", "# %%", "z = 3" })
    report(4, 3, "z\n")
    assert.is_true(vim.bo[bufnr].modified)
    assert_cells(save(), {
      { "a = 1", outputs = { "a\n" }, ec = 1, id = "c0" },
      { "# Title", id = "m0" },
      { "b = 2", outputs = { "b\n" }, ec = 2, id = "c1" },
      { "notes", id = false },
      { "z = 3", outputs = { "z\n" }, ec = 3, id = false },
    })
  end)

  it("follows a cell pushed down by an insert above it", function()
    vim.api.nvim_buf_set_lines(bufnr, 6, 6, false, { "# %%", "n = 0", "" })
    report(3, 5, "b2\n")
    assert_cells(save(), {
      { "a = 1", outputs = { "a\n" }, ec = 1, id = "c0" },
      { "# Title", id = "m0" },
      { "n = 0", id = false },
      { "b = 2", outputs = { "b2\n" }, ec = 5, id = "c1" },
    })
  end)

  it("follows a cell pulled up by a delete above it", function()
    vim.api.nvim_buf_set_lines(bufnr, 0, 3, false, {})
    report(1, 6, "b3\n")
    assert_cells(save(), {
      { "# Title", id = "m0" },
      { "b = 2", outputs = { "b3\n" }, ec = 6, id = "c1" },
    })
  end)

  it("keeps outputs and ids on two swapped cells", function()
    vim.api.nvim_buf_set_lines(bufnr, 1, 2, false, { "b = 2" })
    vim.api.nvim_buf_set_lines(bufnr, 7, 8, false, { "a = 1" })
    report(0, 7, "b4\n")
    report(2, 8, "a4\n")
    assert_cells(save(), {
      { "b = 2", outputs = { "b4\n" }, ec = 7, id = "c1" },
      { "# Title", id = "m0" },
      { "a = 1", outputs = { "a4\n" }, ec = 8, id = "c0" },
    })
  end)

  it("takes a report for a cell several positions past the stored list", function()
    vim.api.nvim_buf_set_lines(bufnr, -1, -1, false, { "", "# %%", "x1", "", "# %%", "x2", "", "# %%", "x3" })
    report(5, 9, "x3\n")
    assert_cells(save(), {
      { "a = 1", outputs = { "a\n" }, ec = 1, id = "c0" },
      { "# Title", id = "m0" },
      { "b = 2", outputs = { "b\n" }, ec = 2, id = "c1" },
      { "x1", id = false },
      { "x2", id = false },
      { "x3", outputs = { "x3\n" }, ec = 9, id = false },
    })
  end)

  it("ignores a report for a cell that no longer exists", function()
    local before = vim.deepcopy(vim.b[bufnr].ipynb_state)
    ipynb.update_cell_outputs(bufnr, 3, 4, { { output_type = "stream", name = "stdout", text = "gone\n" } })
    ipynb.update_cell_outputs(bufnr, 1, 4, { { output_type = "stream", name = "stdout", text = "md\n" } })
    assert.are.same(before, vim.b[bufnr].ipynb_state)
    assert.is_false(vim.bo[bufnr].modified)
    assert.are.equal(original, save())
  end)

  it("keeps each output on its cell when reports come in reverse order", function()
    vim.api.nvim_buf_set_lines(bufnr, -1, -1, false, { "", "# %%", "p = 1", "", "# %%", "q = 2" })
    report(4, 11, "q\n")
    report(3, 10, "p\n")
    assert_cells(save(), {
      { "a = 1", outputs = { "a\n" }, ec = 1, id = "c0" },
      { "# Title", id = "m0" },
      { "b = 2", outputs = { "b\n" }, ec = 2, id = "c1" },
      { "p = 1", outputs = { "p\n" }, ec = 10, id = false },
      { "q = 2", outputs = { "q\n" }, ec = 11, id = false },
    })
  end)

  it("brings back a cut cell's id and outputs when it is pasted after a report", function()
    vim.api.nvim_buf_set_lines(bufnr, 0, 3, false, {})
    report(1, 12, "b5\n")
    vim.api.nvim_buf_set_lines(bufnr, -1, -1, false, { "", "# %%", "a = 1" })
    assert_cells(save(), {
      { "# Title", id = "m0" },
      { "b = 2", outputs = { "b5\n" }, ec = 12, id = "c1" },
      { "a = 1", outputs = { "a\n" }, ec = 1, id = "c0" },
    })
  end)

  it("brings back an edited cell that a report dropped when undo restores it", function()
    vim.bo[bufnr].undolevels = 1000
    vim.api.nvim_buf_set_lines(bufnr, 7, 8, false, { "b = 20" })
    vim.cmd("let &undolevels = &undolevels")
    vim.api.nvim_buf_set_lines(bufnr, 5, 8, false, {})
    report(0, 3, "a2\n")
    vim.cmd("silent undo")
    assert_cells(save(), {
      { "a = 1", outputs = { "a2\n" }, ec = 3, id = "c0" },
      { "# Title", id = "m0" },
      { "b = 20", outputs = { "b\n" }, ec = 2, id = "c1" },
    })
  end)

  it("brings back an edited cell merged away at a report when undo splits it again", function()
    vim.bo[bufnr].undolevels = 1000
    vim.api.nvim_buf_set_lines(bufnr, 4, 5, false, { "# # Title 2" })
    vim.cmd("let &undolevels = &undolevels")
    vim.api.nvim_buf_set_lines(bufnr, 3, 4, false, {})
    report(1, 4, "b2\n")
    vim.cmd("silent undo")
    assert_cells(save(), {
      { "a = 1", outputs = { "a\n" }, ec = 1, id = "c0" },
      { "# Title 2", id = "m0" },
      { "b = 2", outputs = { "b2\n" }, ec = 4, id = "c1" },
    })
  end)

  it("keeps a cell inserted above an edited cell off that cell's entry", function()
    vim.api.nvim_buf_set_lines(bufnr, 7, 8, false, { "b = 5" })
    vim.api.nvim_buf_set_lines(bufnr, 6, 6, false, { "# %%", "n = 0", "" })
    report(3, 5, "b5\n")
    assert_cells(save(), {
      { "a = 1", outputs = { "a\n" }, ec = 1, id = "c0" },
      { "# Title", id = "m0" },
      { "n = 0", id = false },
      { "b = 5", outputs = { "b5\n" }, ec = 5, id = "c1" },
    })
  end)

  it("keeps an edited cell's id and outputs when a cell is added below it", function()
    vim.api.nvim_buf_set_lines(bufnr, 7, 8, false, { "b = 20" })
    vim.api.nvim_buf_set_lines(bufnr, -1, -1, false, { "", "# %%", "d = 4" })
    assert_cells(save(), {
      { "a = 1", outputs = { "a\n" }, ec = 1, id = "c0" },
      { "# Title", id = "m0" },
      { "b = 20", outputs = { "b\n" }, ec = 2, id = "c1" },
      { "d = 4", id = false },
    })
  end)

  it("gives a new cell typed where a report dropped a cell a fresh entry", function()
    vim.api.nvim_buf_set_lines(bufnr, 5, 8, false, {})
    report(0, 3, "a2\n")
    vim.api.nvim_buf_set_lines(bufnr, -1, -1, false, { "", "# %%", "n = 0" })
    assert_cells(save(), {
      { "a = 1", outputs = { "a2\n" }, ec = 3, id = "c0" },
      { "# Title", id = "m0" },
      { "n = 0", id = false },
    })
  end)

  it("saves an unchanged notebook byte for byte, also after a report that changes nothing", function()
    assert.are.equal(original, save())
    ipynb.update_cell_outputs(bufnr, 2, 2, { { output_type = "stream", name = "stdout", text = "b\n" } })
    assert.is_false(vim.bo[bufnr].modified)
    assert.are.equal(original, save())
  end)

  it("keeps a cell moved to the end with its blank separator row", function()
    vim.api.nvim_buf_set_lines(bufnr, 0, 3, false, {})
    vim.api.nvim_buf_set_lines(bufnr, -1, -1, false, { "# %%", "a = 1", "" })
    local cells = require("ipynb-peek.cells")
    local parsed, lines = cells.snapshot(bufnr)
    local sources = {}
    for i, cell in ipairs(parsed) do
      sources[i] = cells.display_source_from_lines(lines, cell)
    end
    assert.are.equal("c0", ipynb.match_cells(vim.b[bufnr].ipynb_state, parsed, sources)[3].id)
    report(1, 7, "b7\n")
    assert_cells(save(), {
      { "# Title", id = "m0" },
      { "b = 2", outputs = { "b7\n" }, ec = 7, id = "c1" },
      { "a = 1", outputs = { "a\n" }, ec = 1, id = "c0" },
    })
  end)

  it("saves an unchanged notebook whose last cell ends in a newline byte for byte", function()
    original = ipynb.encode_notebook({
      nbformat = 4,
      nbformat_minor = 5,
      metadata = vim.empty_dict(),
      cells = { code("c0", "a = 1", 1, "a\n"), code("c1", "b = 2\n", 2, "b\n") },
    })
    vim.fn.writefile(vim.split(original, "\n", { plain = true }), path, "b")
    ipynb.read_buffer(bufnr, path)
    assert.are.same({ "# %%", "a = 1", "", "# %%", "b = 2", "" }, vim.api.nvim_buf_get_lines(bufnr, 0, -1, false))
    assert.are.equal(original, save())
    report(1, 2, "b\n")
    assert.are.equal(original, save())
  end)

  it("saves text above the first marker as a code cell of its own", function()
    vim.api.nvim_buf_set_lines(bufnr, 0, 0, false, { "", "import os" })
    local expected = {
      { "import os", id = false },
      { "a = 1", outputs = { "a\n" }, ec = 1, id = "c0" },
      { "# Title", id = "m0" },
      { "b = 2", outputs = { "b\n" }, ec = 2, id = "c1" },
    }
    assert_cells(save(), expected)
    report(0, 5, "a5\n")
    expected[2] = { "a = 1", outputs = { "a5\n" }, ec = 5, id = "c0" }
    assert_cells(save(), expected)
    ipynb.read_buffer(bufnr, path)
    assert.are.same({ "# %%", "import os", "", "# %%", "a = 1" }, vim.api.nvim_buf_get_lines(bufnr, 0, 5, false))
  end)

  it("shows the outputs a save keeps when text sits above the first marker", function()
    local function failed(id, source, ec)
      local cell = code(id, source, ec)
      cell.outputs = { { output_type = "error", ename = "E", evalue = id, traceback = {} } }
      return cell
    end
    original = ipynb.encode_notebook({
      nbformat = 4,
      nbformat_minor = 5,
      metadata = vim.empty_dict(),
      cells = { failed("c0", "a = 1", 1), md("m0", "# Title"), failed("c1", "b = 2", 2) },
    })
    vim.fn.writefile(vim.split(original, "\n", { plain = true }), path, "b")
    vim.api.nvim_buf_set_name(bufnr, path)
    ipynb.read_buffer(bufnr, path)
    vim.api.nvim_buf_set_lines(bufnr, 7, 8, false, { "print(total)" })
    vim.api.nvim_buf_set_lines(bufnr, 1, 2, false, { "zz = load()" })
    vim.api.nvim_buf_set_lines(bufnr, 0, 0, false, { "import os" })
    local shown = require("ipynb-peek.output").error_cells(bufnr)
    local saved = vim.json.decode(ipynb.buffer_to_json(bufnr)).cells
    assert.are.equal(4, #saved)
    for i = 0, 2 do
      local outputs = saved[i + 2].outputs or {}
      assert.are.equal(#outputs > 0, shown(i), "cell " .. (i + 1))
    end
    assert.is_false(shown(0))
    assert.is_true(shown(2))
  end)

  it("adds nothing for blank rows above the first marker", function()
    vim.api.nvim_buf_set_lines(bufnr, 0, 0, false, { "", "  " })
    assert.are.equal(original, save())
  end)

  it("saves the text of a buffer without markers", function()
    vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, { "import os" })
    assert_cells(save(), { { "import os", id = false } })
  end)

  it("saves over a stored list that holds a non-table entry", function()
    local state = vim.b[bufnr].ipynb_state
    state.cells[2] = vim.NIL
    vim.b[bufnr].ipynb_state = state
    report(2, 13, "b6\n")
    assert_cells(save(), {
      { "a = 1", outputs = { "a\n" }, ec = 1, id = "c0" },
      { "# Title", id = false },
      { "b = 2", outputs = { "b6\n" }, ec = 13, id = "c1" },
    })
  end)
end)

describe("ipynb files that cannot be read as notebooks", function()
  local path, bufnr, messages, notify

  before_each(function()
    path = vim.fn.tempname() .. ".ipynb"
    bufnr = vim.api.nvim_create_buf(false, false)
    vim.api.nvim_buf_set_name(bufnr, path)
    vim.api.nvim_set_current_buf(bufnr)
    messages = {}
    notify = vim.notify
    vim.notify = function(msg)
      messages[#messages + 1] = msg
    end
  end)

  after_each(function()
    vim.notify = notify
    vim.api.nvim_buf_delete(bufnr, { force = true })
    vim.fn.setfperm(path, "rw-r--r--")
    os.remove(path)
  end)

  local function bytes()
    return table.concat(vim.fn.readfile(path, "b"), "\n")
  end

  for name, text in pairs({
    ["truncated JSON"] = '{\n "cells": [\n',
    ["a JSON list"] = "[1, 2, 3]\n",
    ["an object without cells"] = '{"name": "x"}\n',
    ["an nbformat 3 file"] = '{"nbformat": 3, "worksheets": []}\n',
  }) do
    it("shows the text of " .. name .. " and refuses to save over it", function()
      vim.fn.writefile(vim.split(text, "\n", { plain = true }), path, "b")
      ipynb.read_buffer(bufnr, path)
      assert.are.same(vim.fn.readfile(path), vim.api.nvim_buf_get_lines(bufnr, 0, -1, false))
      assert.is_false(vim.bo[bufnr].modified)
      assert.is_truthy(messages[1]:find("could not be read as a notebook", 1, true))

      vim.api.nvim_buf_set_lines(bufnr, -1, -1, false, { "x = 1" })
      ipynb.write_buffer(bufnr, path)
      assert.are.equal(text, bytes())
      assert.is_true(vim.bo[bufnr].modified)
    end)
  end

  it("refuses to save over a file it cannot read", function()
    local original = ipynb.encode_notebook({ cells = {} })
    vim.fn.writefile(vim.split(original, "\n", { plain = true }), path, "b")
    vim.fn.setfperm(path, "-w-------")
    ipynb.read_buffer(bufnr, path)
    ipynb.write_buffer(bufnr, path)
    vim.fn.setfperm(path, "rw-r--r--")
    assert.are.equal(original, bytes())
  end)

  it("reads the file again once it is fixed", function()
    vim.fn.writefile({ '{"cells": [' }, path)
    ipynb.read_buffer(bufnr, path)
    vim.fn.writefile({ '{"nbformat": 4, "nbformat_minor": 5, "metadata": {}, "cells": []}' }, path)
    ipynb.read_buffer(bufnr, path)
    assert.are.equal("python", vim.bo[bufnr].filetype)
    vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, { "# %%", "x = 1" })
    ipynb.write_buffer(bufnr, path)
    assert.are.equal("x = 1", table.concat(vim.json.decode(bytes()).cells[1].source))
  end)

  it("opens a new file and a 0-byte file as empty notebooks that save", function()
    for _, make in ipairs({ function() end, function()
      vim.fn.writefile({}, path, "b")
    end }) do
      os.remove(path)
      make()
      ipynb.read_buffer(bufnr, path)
      assert.are.same({ "# %%", "" }, vim.api.nvim_buf_get_lines(bufnr, 0, -1, false))
      assert.are.equal(0, #messages)
      ipynb.write_buffer(bufnr, path)
      assert.are.equal(4, vim.json.decode(bytes()).nbformat)
    end
  end)
end)

describe("ipynb writes to a file other than the buffer's own", function()
  local dir, own, bufnr, original

  local function read(path)
    return table.concat(vim.fn.readfile(path, "b"), "\n")
  end

  before_each(function()
    ipynb.setup_autocmds()
    dir = vim.fn.tempname()
    vim.fn.mkdir(dir, "p")
    own = dir .. "/a.ipynb"
    original = ipynb.encode_notebook({
      cells = {
        { id = "c0", cell_type = "code", metadata = vim.empty_dict(), outputs = {}, source = { "a = 1" } },
      },
    })
    vim.fn.writefile(vim.split(original, "\n", { plain = true }), own, "b")
    vim.cmd("edit " .. vim.fn.fnameescape(own))
    bufnr = vim.api.nvim_get_current_buf()
    vim.api.nvim_buf_set_lines(bufnr, -1, -1, false, { "b = 2" })
  end)

  after_each(function()
    vim.api.nvim_buf_delete(bufnr, { force = true })
    vim.fn.delete(dir, "rf")
  end)

  it("leaves the buffer modified and its state alone after :w other.ipynb", function()
    local state = vim.b[bufnr].ipynb_state
    vim.cmd("write " .. vim.fn.fnameescape(dir .. "/other.ipynb"))
    assert.is_truthy(read(dir .. "/other.ipynb"):find("b = 2", 1, true))
    assert.are.equal(original, read(own))
    assert.is_true(vim.bo[bufnr].modified)
    assert.are.same(state, vim.b[bufnr].ipynb_state)
  end)

  it("treats :saveas and :file followed by :w as saving the buffer's own file", function()
    vim.cmd("saveas " .. vim.fn.fnameescape(dir .. "/b.ipynb"))
    assert.is_false(vim.bo[bufnr].modified)
    assert.is_truthy(read(dir .. "/b.ipynb"):find("b = 2", 1, true))

    vim.api.nvim_buf_set_lines(bufnr, -1, -1, false, { "c = 3" })
    vim.cmd("file " .. vim.fn.fnameescape(dir .. "/c.ipynb"))
    vim.cmd("write")
    assert.is_false(vim.bo[bufnr].modified)
    assert.is_truthy(read(dir .. "/c.ipynb"):find("c = 3", 1, true))
    assert.are.equal(original, read(own))
  end)

  it("refuses to append to a notebook or write a range of lines as one", function()
    local notices = {}
    local notify = vim.notify
    vim.notify = function(msg)
      notices[#notices + 1] = msg
    end
    local other = dir .. "/other.ipynb"
    vim.fn.writefile(vim.split(original, "\n", { plain = true }), other, "b")
    pcall(vim.cmd, "write >> " .. vim.fn.fnameescape(other))
    pcall(vim.cmd, "1,2write! " .. vim.fn.fnameescape(other))
    pcall(vim.cmd, "1,2write " .. vim.fn.fnameescape(dir .. "/part.ipynb"))
    vim.notify = notify
    assert.are.equal(original, read(other))
    assert.are.equal(original, read(own))
    assert.are.equal(0, vim.fn.filereadable(dir .. "/part.ipynb"))
    assert.are.equal(3, #notices)
    assert.is_truthy(notices[1]:find("appended lines", 1, true))
    assert.is_truthy(notices[3]:find("a range of lines", 1, true))
  end)
end)

describe("ipynb save keeps the file it replaces", function()
  local dir, bufnr

  before_each(function()
    dir = vim.fn.tempname()
    vim.fn.mkdir(dir .. "/real", "p")
  end)

  after_each(function()
    vim.api.nvim_buf_delete(bufnr, { force = true })
    vim.fn.delete(dir, "rf")
  end)

  local function edit_and_save(path)
    local nb = ipynb.encode_notebook({ cells = {} })
    if vim.fn.filereadable(path) == 0 then
      vim.fn.writefile(vim.split(nb, "\n", { plain = true }), path, "b")
    end
    bufnr = vim.api.nvim_create_buf(false, false)
    vim.api.nvim_buf_set_name(bufnr, path)
    ipynb.read_buffer(bufnr, path)
    vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, { "# %%", "edited = 1" })
    ipynb.write_buffer(bufnr, path)
  end

  it("keeps the permission bits", function()
    local path = dir .. "/private.ipynb"
    vim.fn.writefile({}, path)
    vim.fn.setfperm(path, "rw-rw----")
    edit_and_save(path)
    assert.are.equal("rw-rw----", vim.fn.getfperm(path))
    assert.is_truthy(table.concat(vim.fn.readfile(path), "\n"):find("edited = 1", 1, true))
  end)

  it("writes through a symlink to its target", function()
    local target, link = dir .. "/real/target.ipynb", dir .. "/link.ipynb"
    vim.fn.writefile({}, target)
    assert.is_truthy(vim.uv.fs_symlink(target, link))
    edit_and_save(link)
    assert.are.equal("link", vim.fn.getftype(link))
    assert.is_truthy(table.concat(vim.fn.readfile(target), "\n"):find("edited = 1", 1, true))
  end)

  it("writes through a symlink into a directory it cannot add files to", function()
    local target, link = dir .. "/real/target.ipynb", dir .. "/link.ipynb"
    vim.fn.writefile({}, target)
    assert.is_truthy(vim.uv.fs_symlink(target, link))
    vim.fn.setfperm(dir .. "/real", "r-xr-xr-x")
    edit_and_save(link)
    vim.fn.setfperm(dir .. "/real", "rwxr-xr-x")
    assert.are.equal("link", vim.fn.getftype(link))
    assert.is_truthy(table.concat(vim.fn.readfile(target), "\n"):find("edited = 1", 1, true))
    assert.is_false(vim.bo[bufnr].modified)
  end)

  it("keeps the file's hard links", function()
    local path, other = dir .. "/a.ipynb", dir .. "/b.ipynb"
    vim.fn.writefile({}, path)
    assert.is_truthy(vim.uv.fs_link(path, other))
    edit_and_save(path)
    assert.are.equal(2, vim.uv.fs_stat(path).nlink)
    assert.is_truthy(table.concat(vim.fn.readfile(other), "\n"):find("edited = 1", 1, true))
  end)
end)

describe("ipynb notebooks older than nbformat 4.5", function()
  local lines = { "# %%", "a = 1", "", "# %% [markdown]", "# Title" }

  it("saves them without cell ids and keeps their minor version", function()
    for minor = 0, 4 do
      local nb = ipynb.from_lines(lines, { nbformat = 4, nbformat_minor = minor })
      local saved = vim.json.decode(ipynb.encode_notebook(nb))
      assert.are.equal(minor, saved.nbformat_minor)
      assert.are.equal(2, #saved.cells)
      for _, cell in ipairs(saved.cells) do
        assert.is_nil(cell.id)
      end
    end
  end)

  it("still gives 4.5 cells ids", function()
    local nb = ipynb.from_lines(lines, { nbformat = 4, nbformat_minor = 5 })
    local saved = vim.json.decode(ipynb.encode_notebook(nb))
    assert.is_truthy(saved.cells[1].id)
    assert.is_truthy(saved.cells[2].id)
  end)
end)

describe("ipynb empty notebooks", function()
  it("saves an untouched empty notebook with no cells, and what is typed once there is something", function()
    local path = vim.fn.tempname() .. ".ipynb"
    local original = ipynb.encode_notebook({ cells = {} })
    vim.fn.writefile(vim.split(original, "\n", { plain = true }), path, "b")
    local bufnr = vim.api.nvim_create_buf(false, false)
    vim.api.nvim_buf_set_name(bufnr, path)
    vim.api.nvim_set_current_buf(bufnr)
    ipynb.read_buffer(bufnr, path)
    assert.are.same({ "# %%", "" }, vim.api.nvim_buf_get_lines(bufnr, 0, -1, false))

    local function save()
      ipynb.write_buffer(bufnr, path)
      assert.is_false(vim.bo[bufnr].modified)
      return table.concat(vim.fn.readfile(path, "b"), "\n")
    end
    assert.are.equal(original, save())
    assert.are.equal(original, save())

    vim.api.nvim_buf_set_lines(bufnr, 1, 2, false, { "x = 1" })
    local cells = vim.json.decode(save()).cells
    assert.are.equal(1, #cells)
    assert.are.equal("x = 1", table.concat(cells[1].source))

    vim.api.nvim_buf_delete(bufnr, { force = true })
    os.remove(path)
  end)
end)

describe("ipynb cell attachments", function()
  local png = { ["image/png"] = "iVBORw0KGgo=" }
  local path, bufnr, original

  before_each(function()
    path = vim.fn.tempname() .. ".ipynb"
    original = vim.json.encode({
      nbformat = 4,
      nbformat_minor = 5,
      metadata = vim.empty_dict(),
      cells = {
        {
          id = "m0",
          cell_type = "markdown",
          metadata = vim.empty_dict(),
          attachments = { ["image.png"] = png },
          source = { "![img](attachment:image.png)" },
        },
        { id = "c0", cell_type = "code", metadata = vim.empty_dict(), execution_count = vim.NIL, outputs = {}, source = { "a = 1" } },
        {
          id = "r0",
          cell_type = "raw",
          metadata = vim.empty_dict(),
          attachments = { ["raw.png"] = png },
          source = { "raw" },
        },
      },
    })
    vim.fn.writefile(vim.split(original, "\n", { plain = true }), path, "b")
    bufnr = vim.api.nvim_create_buf(false, false)
    vim.api.nvim_set_current_buf(bufnr)
    ipynb.read_buffer(bufnr, path)
  end)

  after_each(function()
    vim.api.nvim_buf_delete(bufnr, { force = true })
    os.remove(path)
  end)

  local function save()
    ipynb.write_buffer(bufnr, path)
    return table.concat(vim.fn.readfile(path, "b"), "\n")
  end

  it("keeps them on an unchanged save", function()
    assert.are.same(vim.json.decode(original), vim.json.decode(save()))
  end)

  it("keeps them on an edited markdown cell", function()
    vim.api.nvim_buf_set_lines(bufnr, 1, 2, false, { "# Before ![img](attachment:image.png)" })
    local saved = vim.json.decode(save()).cells
    assert.are.same({ ["image.png"] = png }, saved[1].attachments)
    assert.are.same({ ["raw.png"] = png }, saved[3].attachments)
    assert.is_nil(saved[2].attachments)
  end)

  it("drops them with their cell", function()
    vim.api.nvim_buf_set_lines(bufnr, 0, 3, false, {})
    local saved = vim.json.decode(save()).cells
    assert.are.equal(2, #saved)
    assert.is_nil(saved[1].attachments)
    assert.are.same({ ["raw.png"] = png }, saved[2].attachments)
  end)
end)

describe("ipynb matching with identical and deleted cells", function()
  -- Buffer lines:
  -- 1 "# %%" 2 "df.head()"        3 ""
  -- 4 "# %%" 5 "df = df.dropna()" 6 ""
  -- 7 "# %%" 8 "df.head()"
  local state
  before_each(function()
    local function code(id, source)
      local out = { output_type = "stream", name = "stdout", text = { "OUT-" .. id } }
      return { id = id, cell_type = "code", metadata = vim.empty_dict(), execution_count = 1, outputs = { out }, source = { source } }
    end
    local _
    _, state = ipynb.to_lines({ cells = { code("A", "df.head()"), code("B", "df = df.dropna()"), code("C", "df.head()") } })
  end)

  --- Each expected cell is { id, output }; id = false asks for a new id.
  local function assert_saved(lines, expected)
    local saved = ipynb.from_lines(lines, state).cells
    assert.are.equal(#expected, #saved)
    for i, want in ipairs(expected) do
      local got = saved[i]
      if want[1] then
        assert.are.equal(want[1], got.id, "id of cell " .. i)
      else
        assert.is_nil(({ A = true, B = true, C = true })[got.id], "id of cell " .. i)
      end
      local texts = {}
      for j, out in ipairs(got.outputs) do
        texts[j] = table.concat(out.text)
      end
      assert.are.same(want[2] and { want[2] } or {}, texts, "outputs of cell " .. i)
    end
  end

  it("keeps the second of two identical cells when the first is deleted", function()
    assert_saved({ "# %%", "df = df.dropna()", "", "# %%", "df.head()" }, { { "B", "OUT-B" }, { "C", "OUT-C" } })
  end)

  it("keeps the second of two identical cells when the first is edited below a new cell", function()
    assert_saved(
      { "# %%", "x = 0", "", "# %%", "df.head(3)", "", "# %%", "df = df.dropna()", "", "# %%", "df.head()" },
      { { false }, { "A", "OUT-A" }, { "B", "OUT-B" }, { "C", "OUT-C" } }
    )
  end)

  it("gives a rewritten cell next to a deleted one a new entry", function()
    assert_saved({ "# %%", "df.head()", "", "# %%", "plot(df)" }, { { "A", "OUT-A" }, { false } })
  end)
end)

describe("ipynb matching with cells added or deleted elsewhere", function()
  local cells = require("ipynb-peek.cells")

  --- Ids the saved cells and the shown outputs take for {sources}, one
  --- string per cell, with "NEW" for a new entry.
  local function ids_for(stored, sources)
    local nb_cells = {}
    for i, item in ipairs(stored) do
      nb_cells[i] = {
        id = item[1],
        cell_type = "code",
        metadata = { custom = { keep = true } },
        execution_count = i,
        outputs = { { output_type = "stream", name = "stdout", text = { "OUT-" .. item[1] } } },
        source = { item[2] },
      }
    end
    local _, state = ipynb.to_lines({ cells = nb_cells })
    local lines = {}
    for i, source in ipairs(sources) do
      vim.list_extend(lines, i > 1 and { "", "# %%" } or { "# %%" })
      vim.list_extend(lines, vim.split(source, "\n"))
    end
    local function tag(id)
      return state.cells[1] and vim.iter(state.cells):any(function(c)
        return c.id == id
      end) and id or "NEW"
    end
    local saved, shown = {}, {}
    for i, cell in ipairs(ipynb.from_lines(lines, state).cells) do
      saved[i] = tag(cell.id)
      if saved[i] ~= "NEW" then
        assert.are.same({ keep = true }, cell.metadata.custom)
        assert.are.equal("OUT-" .. cell.id, table.concat(cell.outputs[1].text))
      end
    end
    local parsed = cells.parse_lines(lines)
    local display = {}
    for i, cell in ipairs(parsed) do
      display[i] = cells.display_source_from_lines(lines, cell)
    end
    for i, entry in pairs(ipynb.match_cells(state, parsed, display)) do
      shown[i] = entry.id
    end
    for i = 1, #saved do
      shown[i] = shown[i] or "NEW"
    end
    assert.are.same(saved, shown)
    return saved
  end

  local abcd = { { "A", "import numpy as np" }, { "B", "df = load('data.csv')\ndf.head()" }, { "C", "plot(df)" }, { "D", "summary(df)" } }
  local rewritten = "for row in rows:\n    total += row.value"

  it("keeps a rewritten cell's entry when a cell was added or deleted elsewhere", function()
    local base = { "import numpy as np", rewritten, "plot(df)", "summary(df)" }
    assert.are.same({ "A", "B", "C", "D", "NEW" }, ids_for(abcd, vim.list_extend(vim.deepcopy(base), { "e = 5" })))
    assert.are.same({ "A", "B", "C" }, ids_for(abcd, { base[1], base[2], base[3] }))
    assert.are.same({ "NEW", "A", "B", "C", "D" }, ids_for(abcd, vim.list_extend({ "e = 5" }, base)))
    -- one cell for two stored entries: either may be the deleted one
    assert.are.same({ "A", "NEW", "D" }, ids_for(abcd, { base[1], rewritten, "summary(df)" }))
  end)

  it("keeps each copy of a repeated cell on its own when a cell is inserted at the top", function()
    local p = "print(1)"
    local stored = { { "p1", p }, { "p2", p }, { "a", "a = 1" }, { "p3", p } }
    assert.are.same({ "NEW", "p1", "p2", "a", "p3" }, ids_for(stored, { "x = 9", p, p, "a = 1", p }))
  end)

  it("keeps repeated cells on their own entries when no cell was added or removed", function()
    local swapped = { { "a", "x = 2" }, { "b", "x = 1" }, { "c", "x = 2" }, { "d", "x = 1" } }
    assert.are.same({ "b", "a", "c", "d" }, ids_for(swapped, { "x = 1", "x = 2", "x = 2", "x = 1" }))
    local twice = { { "a", "df.describe()" }, { "b", "df.describe()" }, { "c", "x = 2" } }
    assert.are.same({ "a", "b", "c" }, ids_for(twice, { "df.describe() # v2", "df.describe()", "x = 2" }))
    local blanks = { { "a", "import numpy as np" }, { "b", "x = 1" }, { "c", "" }, { "d", "" } }
    assert.are.same({ "a", "b", "c", "d" }, ids_for(blanks, { "", "x = 1", "", "" }))
  end)

  it("keeps a moved cell's copy in order with it", function()
    local p = "print(1)"
    local stored = { { "p1", p }, { "p2", p }, { "a", "a = 1" } }
    assert.are.same({ "a", "p1", "p2" }, ids_for(stored, { "a = 1", p, p }))
  end)

  it("follows a swapped cell's text over its position", function()
    local stored = { { "a", "df.tail()" }, { "b", 'print("out-A")' }, { "c", "" }, { "d", "result = f(1, 2)" } }
    assert.are.same({ "a", "d", "c", "b" }, ids_for(stored, { "df.tail()", "result = f(1, 2)", "", 'print("out-A")' }))
  end)
end)

describe("ipynb cell metadata the marker shows", function()
  local path, bufnr, original

  before_each(function()
    path = vim.fn.tempname() .. ".ipynb"
    local function code(id, metadata)
      return { id = id, cell_type = "code", metadata = metadata, execution_count = vim.NIL, outputs = {}, source = { id } }
    end
    original = ipynb.encode_notebook({
      cells = {
        code("c0", { editable = true, deletable = true, tags = {} }),
        code("c1", { editable = false, tags = { "keep" }, other = 1 }),
      },
    })
    vim.fn.writefile(vim.split(original, "\n", { plain = true }), path, "b")
    bufnr = vim.api.nvim_create_buf(false, false)
    vim.api.nvim_set_current_buf(bufnr)
    ipynb.read_buffer(bufnr, path)
  end)

  after_each(function()
    vim.api.nvim_buf_delete(bufnr, { force = true })
    os.remove(path)
  end)

  local function save()
    ipynb.write_buffer(bufnr, path)
    return table.concat(vim.fn.readfile(path, "b"), "\n")
  end

  it("keeps editable, deletable and an empty tag list the marker leaves alone", function()
    assert.is_truthy(original:find('"tags": []', 1, true))
    assert.are.equal(original, save())
  end)

  it("writes what an edited marker says", function()
    vim.api.nvim_buf_set_lines(bufnr, 0, 1, false, { '# %% tags=["new"] deletable=false' })
    vim.api.nvim_buf_set_lines(bufnr, 3, 4, false, { "# %%" })
    local saved = vim.json.decode(save()).cells
    assert.are.same({ editable = true, deletable = false, tags = { "new" } }, saved[1].metadata)
    assert.are.same({ other = 1 }, saved[2].metadata)
  end)
end)

describe("ipynb matching with an emptied cell above an empty one", function()
  it("keeps the emptied cell's id and output off the empty cell below it", function()
    local function code(id, source, ec, text)
      local outs = text and { { output_type = "stream", name = "stdout", text = { text } } } or {}
      return { id = id, cell_type = "code", metadata = vim.empty_dict(), execution_count = ec, outputs = outs, source = { source } }
    end
    local _, state = ipynb.to_lines({
      cells = {
        code("A", "a = 1", 1, "out-A\n"),
        { id = "M", cell_type = "markdown", metadata = vim.empty_dict(), source = { "Middle notes." } },
        code("C", 'print("out-C")', 3, "out-C\n"),
        code("E", "", 4),
        code("D", 'print("out-D")', 5, "out-D\n"),
      },
    })
    -- A moved to the end, then C's only code row deleted
    local lines = { "# %% [markdown]", "# Middle notes.", "", "# %%", "", "# %%", "", "# %%", 'print("out-D")', "# %%", "a = 1" }
    local saved = ipynb.from_lines(lines, state).cells
    assert.are.same({ "M", "C", "E", "D", "A" }, vim.tbl_map(function(c)
      return c.id
    end, saved))
    assert.are.equal(3, saved[2].execution_count)
    assert.are.equal("out-C\n", table.concat(saved[2].outputs[1].text))
    assert.are.equal(4, saved[3].execution_count)
    assert.are.same({}, saved[3].outputs)
  end)
end)

describe("ipynb files that cannot be written", function()
  it("opens them 'readonly', like Vim opens other files", function()
    local path = vim.fn.tempname() .. ".ipynb"
    vim.fn.writefile(vim.split(ipynb.encode_notebook({ cells = {} }), "\n", { plain = true }), path, "b")
    local function opened_readonly()
      local bufnr = vim.api.nvim_create_buf(false, false)
      ipynb.read_buffer(bufnr, path)
      local readonly = vim.bo[bufnr].readonly
      vim.api.nvim_buf_delete(bufnr, { force = true })
      return readonly
    end
    vim.fn.setfperm(path, "r--r--r--")
    assert.is_true(opened_readonly())
    vim.fn.setfperm(path, "rw-r--r--")
    assert.is_false(opened_readonly())
    os.remove(path)
  end)
end)
