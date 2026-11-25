local markdown = require("ipynb-peek.markdown")
local ipynb = require("ipynb-peek.ipynb")

-- Parsers come from the runtimepath, or from IPYNB_PEEK_PARSER_DIR for local
-- runs (e.g. ~/.local/share/nvim/site/parser).
local parser_dir = vim.env.IPYNB_PEEK_PARSER_DIR
if parser_dir and parser_dir ~= "" then
  vim.opt.runtimepath:append(vim.fn.fnamemodify(parser_dir, ":p:h:h"))
end

local function has_parser(lang)
  local ok, added = pcall(vim.treesitter.language.add, lang)
  return ok and added == true
end

local available = has_parser("python") and has_parser("markdown") and has_parser("markdown_inline")

local lines = {
  "# %% [markdown]",
  "# # Title",
  "#",
  "# Some **bold** text",
  "",
  "# %%",
  "# a code comment",
  "x = 1",
}

local function make_buffer(name, text)
  local bufnr = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_name(bufnr, vim.fn.tempname() .. name)
  vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, text or lines)
  if name == ".ipynb" then
    markdown.attach(bufnr)
  end
  vim.treesitter.start(bufnr, "python")
  local parser = vim.treesitter.get_parser(bufnr, "python")
  parser:parse(true)
  return bufnr, parser
end

local function captures_on_row(bufnr, row)
  local query = vim.treesitter.query.get("python", "highlights")
  local root = vim.treesitter.get_parser(bufnr, "python"):trees()[1]:root()
  local found = {}
  for id, node, metadata in query:iter_captures(root, bufnr, row, row + 1) do
    local name = query.captures[id]
    if name == "ipynb_peek.markdown" or name == "conceal" then
      local r = vim.treesitter.get_range(node, bufnr, metadata[id])
      found[name] = { r[1], r[2], r[4], r[5] }
    end
  end
  return found
end

local function fold_levels(bufnr)
  vim.api.nvim_set_current_buf(bufnr)
  local levels = {}
  for lnum = 1, vim.api.nvim_buf_line_count(bufnr) do
    levels[lnum] = vim.treesitter.foldexpr(lnum)
  end
  return levels
end

local function has_capture(bufnr, row, col, wanted)
  for _, cap in ipairs(vim.treesitter.get_captures_at_pos(bufnr, row, col)) do
    if cap.capture == wanted then
      return true
    end
  end
  return false
end

describe("markdown cells", function()
  if not available then
    pending("needs the python, markdown and markdown_inline parsers")
    return
  end

  local ts_indent = { comment_parsers = { comment = true } }
  package.loaded["nvim-treesitter.indent"] = package.loaded["nvim-treesitter.indent"] or ts_indent
  markdown.setup({ conceal_prefix = true })

  it("injects markdown into markdown cells only", function()
    local bufnr, parser = make_buffer(".ipynb")
    assert.is_not_nil(parser:children().ipynb_markdown)
    assert.is_true(has_capture(bufnr, 1, 4, "markup.heading.1"))
    assert.is_true(has_capture(bufnr, 3, 9, "markup.strong"))
    assert.is_false(has_capture(bufnr, 6, 4, "markup.heading.1"))
  end)

  it("conceals the prefix and highlights the text after it", function()
    local bufnr = make_buffer(".ipynb")
    local found = captures_on_row(bufnr, 1)
    assert.are.same({ 1, 0, 1, 2 }, found.conceal)
    assert.are.same({ 1, 2, 1, 9 }, found["ipynb_peek.markdown"])
    assert.are.same({ 2, 0, 2, 1 }, captures_on_row(bufnr, 2).conceal)
  end)

  it("leaves markers, code comments and non-notebook buffers alone", function()
    local bufnr = make_buffer(".ipynb")
    assert.are.same({}, captures_on_row(bufnr, 0))
    assert.are.same({}, captures_on_row(bufnr, 6))
    local plain, parser = make_buffer(".py")
    assert.is_nil(parser:children().ipynb_markdown)
    assert.are.same({}, captures_on_row(plain, 1))
  end)

  it("adds the injection to notebook parsers only", function()
    for _, file in ipairs(vim.treesitter.query.get_files("python", "injections")) do
      assert.is_nil(file:find("markdown-cells", 1, true))
    end
    local query = vim.treesitter.query.get("python", "injections")
    assert.is_falsy(query and query.has_combined_injections)
  end)

  it("sets the injection up when a notebook is read and reloaded", function()
    ipynb.setup_autocmds()
    local path = vim.fn.tempname() .. ".ipynb"
    vim.fn.writefile({ ipynb.encode_notebook(ipynb.from_lines(lines)) }, path)
    vim.cmd("edit " .. vim.fn.fnameescape(path))
    local bufnr = vim.api.nvim_get_current_buf()
    local function check()
      vim.treesitter.start(bufnr, "python")
      local parser = vim.treesitter.get_parser(bufnr, "python")
      parser:parse(true)
      assert.is_not_nil(parser:children().ipynb_markdown)
      assert.is_true(has_capture(bufnr, 1, 4, "markup.heading.1"))
      return parser
    end
    local first = check()
    vim.cmd("enew")
    vim.cmd("bunload " .. bufnr)
    vim.cmd("buffer " .. bufnr)
    assert.are_not.equal(first, check())
    vim.cmd("bwipeout! " .. bufnr)
  end)

  it("keeps the injection when a treesitter foldexpr runs during a reload", function()
    ipynb.setup_autocmds()
    local path = vim.fn.tempname() .. ".ipynb"
    vim.fn.writefile({ ipynb.encode_notebook(ipynb.from_lines(lines)) }, path)
    vim.wo.foldmethod = "expr"
    vim.wo.foldexpr = "v:lua.vim.treesitter.foldexpr()"
    vim.cmd("edit " .. vim.fn.fnameescape(path))
    local bufnr = vim.api.nvim_get_current_buf()
    local function check(heading)
      vim.treesitter.start(bufnr, "python")
      local parser = vim.treesitter.get_parser(bufnr, "python")
      parser:parse(true)
      assert.is_not_nil(parser:children().ipynb_markdown)
      assert.is_true(has_capture(bufnr, 1, 4, "markup.heading.1"))
      assert.are.equal("# # " .. heading, vim.api.nvim_buf_get_lines(bufnr, 1, 2, false)[1])
    end
    check("Title")
    vim.cmd("edit!")
    check("Title")

    local changed = vim.deepcopy(lines)
    changed[2] = "# # Changed"
    vim.fn.writefile({ ipynb.encode_notebook(ipynb.from_lines(changed)) }, path)
    vim.uv.fs_utime(path, os.time() + 5, os.time() + 5)
    vim.bo[bufnr].autoread = true
    vim.cmd("checktime " .. bufnr)
    check("Changed")

    vim.wo.foldmethod = "manual"
    vim.wo.foldexpr = "0"
    vim.cmd("bwipeout! " .. bufnr)
  end)

  it("keeps nvim-treesitter's indentexpr on the python tree", function()
    local indent = package.loaded["nvim-treesitter.indent"]
    assert.is_true(indent.comment_parsers.ipynb_markdown)
    assert.is_true(indent.comment_parsers.ipynb_html)
  end)

  it("adds no html folds across code cells", function()
    if not has_parser("html") then
      pending("needs the html parser")
      return
    end
    if not vim.treesitter.query.get("html", "folds") then
      vim.treesitter.query.set("html", "folds", "(element) @fold")
    end
    local text = {
      "# %% [markdown]",
      "# <div>",
      "#",
      "# Intro",
      "",
      "# %%",
      "def f():",
      "    return 1",
      "",
      "# %% [markdown]",
      "# <p>",
      "# more",
      "# </p>",
      "# </div>",
    }
    local bufnr, parser = make_buffer(".ipynb", text)
    assert.is_not_nil(parser:children().ipynb_markdown:children().ipynb_html)
    assert.is_nil(vim.treesitter.query.get("ipynb_html", "folds"))
    local plain = make_buffer(".py", text)
    assert.are.same(fold_levels(plain), fold_levels(bufnr))
  end)

  it("adds no markdown folds across code cells", function()
    local bufnr = make_buffer(".ipynb", {
      "# %% [markdown]",
      "# # Title",
      "",
      "# %%",
      "x = 1",
      "",
      "# %% [markdown]",
      "# More text",
    })
    assert.is_not_nil(vim.treesitter.query.get("markdown", "folds"))
    assert.is_nil(vim.treesitter.query.get("ipynb_markdown", "folds"))
    vim.api.nvim_set_current_buf(bufnr)
    assert.are.equal("0", vim.treesitter.foldexpr(5))
  end)

  it("links markdown-specific highlight groups", function()
    vim.api.nvim_set_hl(0, "@markup.heading.1.markdown", { fg = "#ff0000" })
    vim.api.nvim_set_hl(0, "@tag.html", { fg = "#00ff00" })
    vim.cmd("doautocmd ColorScheme")
    local hl = vim.api.nvim_get_hl(0, { name = "@markup.heading.1.ipynb_markdown" })
    assert.are.equal("@markup.heading.1.markdown", hl.link)
    assert.are.equal("@tag.html", vim.api.nvim_get_hl(0, { name = "@tag.ipynb_html" }).link)
  end)

  it("accepts a boolean markdown option", function()
    local peek = require("ipynb-peek")
    peek.setup({ browser = false, markdown = true })
    assert.is_true(peek.config.markdown.enable)
    assert.is_true(peek.config.markdown.conceal_prefix)
  end)

  it("raises conceallevel and keeps the user's concealcursor", function()
    vim.o.conceallevel = 0
    vim.o.concealcursor = "nc"
    local bufnr = make_buffer(".ipynb")
    vim.api.nvim_set_current_buf(bufnr)
    assert.are.equal(2, vim.wo.conceallevel)
    assert.are.equal("nc", vim.wo.concealcursor)
    vim.o.concealcursor = ""
  end)

  it("follows edits that change a cell's type", function()
    local bufnr, parser = make_buffer(".ipynb")
    vim.api.nvim_buf_set_lines(bufnr, 0, 1, false, { "# %%" })
    parser:parse(true)
    assert.are.same({}, captures_on_row(bufnr, 1))
    assert.is_false(has_capture(bufnr, 1, 4, "markup.heading.1"))
  end)
end)
