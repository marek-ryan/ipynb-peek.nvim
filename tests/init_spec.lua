local server_start_calls = 0
local last_start_opts = nil
local requests = {}
local cancelled_keys = {}

local server_stub = {
  port = 1,
  ready = true,
  url = "http://127.0.0.1:1/?token=t",
  start = function(opts)
    server_start_calls = server_start_calls + 1
    last_start_opts = opts
    return true
  end,
  stop = function() end,
}
package.loaded["ipynb-peek.server"] = server_stub
local browser_calls = {}
package.loaded["ipynb-peek.browser"] = {
  open = function(url, preference)
    table.insert(browser_calls, { "open", url, preference })
  end,
  close = function()
    table.insert(browser_calls, { "close" })
  end,
}
package.loaded["ipynb-peek.client"] = {
  request = function(cmd, fields, cb)
    table.insert(requests, { cmd = cmd, fields = fields, cb = cb })
  end,
  debounce = function(_, _, callback)
    callback()
  end,
  throttle = function(_, _, callback)
    callback()
  end,
  debounced_request = function() end,
  cancel_key = function(key)
    table.insert(cancelled_keys, key)
  end,
  cancel_debounced = function() end,
}

local M = require("ipynb-peek")
local session = require("ipynb-peek.session")

local function make_buffer(lines, name)
  local bufnr = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, lines)
  if name then
    vim.api.nvim_buf_set_name(bufnr, name)
  end
  vim.api.nvim_set_current_buf(bufnr)
  return bufnr
end

describe("M.jump_to_next_cell / M.jump_to_previous_cell", function()
  local lines = { "# %%", "1", "", "# %%", "2", "", "# %%", "3", "", "# %%", "4" }

  before_each(function()
    local esc = vim.api.nvim_replace_termcodes("<Esc>", true, false, true)
    vim.api.nvim_feedkeys(esc, "x", false)
  end)

  it("jumps forward and backward and stops cleanly at ends", function()
    make_buffer(lines)
    vim.api.nvim_win_set_cursor(0, { 2, 0 })
    M.jump_to_next_cell()
    assert.are.equal(5, vim.api.nvim_win_get_cursor(0)[1])
    M.jump_to_previous_cell()
    assert.are.equal(2, vim.api.nvim_win_get_cursor(0)[1])
    M.jump_to_previous_cell()
    assert.are.equal(2, vim.api.nvim_win_get_cursor(0)[1])
    vim.api.nvim_win_set_cursor(0, { 11, 0 })
    M.jump_to_next_cell()
    assert.are.equal(11, vim.api.nvim_win_get_cursor(0)[1])
  end)

  it("honors counts via mapped keys and skips markdown cells", function()
    local mixed = {
      "# %% [markdown]",
      "# Heading 1",
      "# %%",
      "code1",
      "# %% [markdown]",
      "# Heading 2",
      "# %%",
      "code2",
    }
    local bufnr = make_buffer(mixed)
    vim.keymap.set("n", "]j", M.jump_to_next_cell, { buffer = bufnr })
    vim.api.nvim_win_set_cursor(0, { 1, 0 })
    vim.api.nvim_feedkeys("2]j", "x", false)
    assert.are.equal(8, vim.api.nvim_win_get_cursor(0)[1])
  end)
end)

describe("M.jump_to_cell", function()
  local lines = { "# %%", "1", "", "# %%", "2", "", "# %%", "3" }

  before_each(function()
    local esc = vim.api.nvim_replace_termcodes("<Esc>", true, false, true)
    vim.api.nvim_feedkeys(esc, "x", false)
  end)

  it("jumps directly when given a valid target", function()
    make_buffer(lines)
    vim.api.nvim_win_set_cursor(0, { 2, 0 })
    M.jump_to_cell(3)
    assert.are.equal(8, vim.api.nvim_win_get_cursor(0)[1])
  end)

  it("warns instead of prompting on explicit invalid targets (0, -1, 'foo')", function()
    make_buffer(lines)
    vim.api.nvim_win_set_cursor(0, { 2, 0 })
    local prompted = false
    local warnings = {}
    local orig_input = vim.ui.input
    local orig_notify = vim.notify
    vim.ui.input = function()
      prompted = true
    end
    vim.notify = function(msg)
      table.insert(warnings, msg)
    end

    M.jump_to_cell(0)
    M.jump_to_cell(-1)
    M.jump_to_cell("foo")

    vim.ui.input = orig_input
    vim.notify = orig_notify

    assert.is_false(prompted)
    assert.are.equal(3, #warnings)
    assert.are.equal(2, vim.api.nvim_win_get_cursor(0)[1])
  end)
end)

describe("M.run_cell_and_advance", function()
  local mixed = {
    "# %% [markdown]",
    "# Title",
    "# %%",
    "x = 1",
    "# %% [raw]",
    "raw text",
    "# %% [markdown]",
    "# End",
  }
  local orig_notify = vim.notify
  local notifications

  before_each(function()
    M.close()
    requests = {}
    server_start_calls = 0
    notifications = {}
    vim.notify = function(msg)
      table.insert(notifications, msg)
    end
  end)

  after_each(function()
    vim.notify = orig_notify
    M.close()
    vim.cmd("silent! only")
  end)

  it("steps over markdown and raw cells without a session", function()
    make_buffer(mixed, vim.fn.tempname() .. ".ipynb")
    vim.api.nvim_win_set_cursor(0, { 2, 0 })
    M.run_cell_and_advance()
    assert.are.equal(4, vim.api.nvim_win_get_cursor(0)[1])

    vim.api.nvim_win_set_cursor(0, { 6, 0 })
    M.run_cell_and_advance()
    assert.are.equal(8, vim.api.nvim_win_get_cursor(0)[1])

    -- the last cell has nowhere to go
    M.run_cell_and_advance()
    assert.are.equal(8, vim.api.nvim_win_get_cursor(0)[1])

    assert.are.same({}, notifications)
    assert.are.same({}, requests)
    assert.are.equal(0, server_start_calls)
  end)

  it("runs a code cell and moves to the next one", function()
    make_buffer(mixed, vim.fn.tempname() .. ".ipynb")
    M.open()
    last_start_opts.on_ready()
    requests = {}

    vim.api.nvim_win_set_cursor(0, { 4, 0 })
    M.run_cell_and_advance()
    assert.are.equal(1, #requests)
    assert.are.same({ "execute", 1, "x = 1" }, { requests[1].cmd, requests[1].fields.index, requests[1].fields.code })
    assert.are.equal(6, vim.api.nvim_win_get_cursor(0)[1])
  end)

  it("keeps the warning for plain run cell on a markdown cell", function()
    make_buffer(mixed, vim.fn.tempname() .. ".ipynb")
    M.open()
    last_start_opts.on_ready()
    requests = {}

    vim.api.nvim_win_set_cursor(0, { 2, 0 })
    M.run_cell()
    assert.are.equal(2, vim.api.nvim_win_get_cursor(0)[1])
    assert.are.same({}, requests)
    assert.is_truthy(notifications[#notifications]:find("not a code cell", 1, true))
  end)

  it("moves the current window when the notebook shows in a split", function()
    local bufnr = make_buffer(mixed, vim.fn.tempname() .. ".ipynb")
    vim.cmd("split")
    local other = vim.api.nvim_get_current_win()
    vim.cmd("wincmd j")
    local current = vim.api.nvim_get_current_win()
    assert.are_not.equal(current, vim.fn.bufwinid(bufnr))
    vim.api.nvim_win_set_cursor(other, { 1, 0 })
    vim.api.nvim_win_set_cursor(current, { 2, 0 })

    M.run_cell_and_advance()
    assert.are.equal(4, vim.api.nvim_win_get_cursor(current)[1])

    M.open()
    last_start_opts.on_ready()
    M.run_cell_and_advance()
    assert.are.equal(6, vim.api.nvim_win_get_cursor(current)[1])
    assert.are.equal(1, vim.api.nvim_win_get_cursor(other)[1])
  end)

  describe("with new_cell_on_advance", function()
    local cells = require("ipynb-peek.cells")

    local function buffer_lines(bufnr)
      return vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
    end

    before_each(function()
      M.config.new_cell_on_advance = true
    end)

    after_each(function()
      M.config.new_cell_on_advance = false
    end)

    it("appends a code cell after the last one and moves into it", function()
      local bufnr = make_buffer({ "# %%", "x = 1", "# %%", "y = 2" }, vim.fn.tempname() .. ".ipynb")
      M.open()
      last_start_opts.on_ready()
      requests = {}

      vim.api.nvim_win_set_cursor(0, { 4, 0 })
      M.run_cell_and_advance()
      assert.are.same({ "# %%", "x = 1", "# %%", "y = 2", "", "# %%", "" }, buffer_lines(bufnr))
      assert.are.equal(7, vim.api.nvim_win_get_cursor(0)[1])
      assert.are.equal(1, #requests)
      assert.are.same({ "execute", 1, "y = 2" }, { requests[1].cmd, requests[1].fields.index, requests[1].fields.code })
      local parsed = cells.parse(bufnr)
      assert.are.equal(3, #parsed)
      assert.are.equal("code", parsed[3].cell_type)
      assert.are.equal("y = 2", cells.source(bufnr, parsed[2]))

      -- the empty cell it landed on does not grow another one
      M.run_cell_and_advance()
      assert.are.equal(7, #buffer_lines(bufnr))
      assert.are.equal(7, vim.api.nvim_win_get_cursor(0)[1])
    end)

    it("keeps the last cell's source when the buffer ends in a blank line", function()
      local bufnr = make_buffer({ "# %%", "y = 2", "" }, vim.fn.tempname() .. ".ipynb")
      M.open()
      last_start_opts.on_ready()
      local before = cells.source(bufnr, cells.parse(bufnr)[1])

      vim.api.nvim_win_set_cursor(0, { 2, 0 })
      M.run_cell_and_advance()
      assert.are.same({ "# %%", "y = 2", "", "", "# %%", "" }, buffer_lines(bufnr))
      assert.are.equal(6, vim.api.nvim_win_get_cursor(0)[1])
      assert.are.equal(before, cells.source(bufnr, cells.parse(bufnr)[1]))
    end)

    it("appends after a last markdown cell without a session", function()
      local bufnr = make_buffer(mixed, vim.fn.tempname() .. ".ipynb")
      vim.api.nvim_win_set_cursor(0, { 8, 0 })
      M.run_cell_and_advance()
      assert.are.equal(11, #buffer_lines(bufnr))
      assert.are.same({ "# End", "", "# %%", "" }, vim.api.nvim_buf_get_lines(bufnr, 7, -1, false))
      assert.are.equal(11, vim.api.nvim_win_get_cursor(0)[1])
      assert.are.same({}, notifications)
      assert.are.same({}, requests)
      assert.are.equal(0, server_start_calls)
    end)

    it("still moves to an existing next cell without adding one", function()
      local bufnr = make_buffer(mixed, vim.fn.tempname() .. ".ipynb")
      vim.api.nvim_win_set_cursor(0, { 2, 0 })
      M.run_cell_and_advance()
      assert.are.equal(4, vim.api.nvim_win_get_cursor(0)[1])
      assert.are.same(mixed, buffer_lines(bufnr))
    end)

    it("adds nothing when the run is refused", function()
      local bufnr = make_buffer({ "# %%", "x = 1" }, vim.fn.tempname() .. ".ipynb")
      vim.api.nvim_win_set_cursor(0, { 2, 0 })
      M.run_cell_and_advance()
      assert.are.same({ "# %%", "x = 1" }, buffer_lines(bufnr))
      assert.are.equal(2, vim.api.nvim_win_get_cursor(0)[1])
      assert.is_truthy(notifications[#notifications]:find("no notebook session is running", 1, true))
    end)

    it("leaves a buffer that is not modifiable alone", function()
      local bufnr = make_buffer({ "# %% [markdown]", "# End" }, vim.fn.tempname() .. ".ipynb")
      vim.bo[bufnr].modifiable = false
      vim.api.nvim_win_set_cursor(0, { 2, 0 })
      M.run_cell_and_advance()
      assert.are.same({ "# %% [markdown]", "# End" }, buffer_lines(bufnr))
      assert.are.equal(2, vim.api.nvim_win_get_cursor(0)[1])
      assert.are.same({}, notifications)
    end)

    it("moves only the current window when the notebook shows in a split", function()
      local bufnr = make_buffer({ "# %% [markdown]", "# End" }, vim.fn.tempname() .. ".ipynb")
      vim.cmd("split")
      local other = vim.api.nvim_get_current_win()
      vim.cmd("wincmd j")
      local current = vim.api.nvim_get_current_win()
      vim.api.nvim_win_set_cursor(other, { 1, 0 })
      vim.api.nvim_win_set_cursor(current, { 2, 0 })

      M.run_cell_and_advance()
      assert.are.equal(5, #buffer_lines(bufnr))
      assert.are.equal(5, vim.api.nvim_win_get_cursor(current)[1])
      assert.are.equal(1, vim.api.nvim_win_get_cursor(other)[1])
    end)

    it("takes the new cell back with one undo", function()
      local original = { "# %% [markdown]", "# End" }
      local bufnr = make_buffer(original, vim.fn.tempname() .. ".ipynb")
      vim.bo[bufnr].undolevels = 1000
      vim.api.nvim_win_set_cursor(0, { 2, 0 })
      M.run_cell_and_advance()
      assert.are.equal(5, #buffer_lines(bufnr))
      vim.cmd("silent undo")
      assert.are.same(original, buffer_lines(bufnr))
    end)
  end)
end)

describe("M.open / M.close regressions", function()
  before_each(function()
    M.close()
    requests = {}
    cancelled_keys = {}
    server_start_calls = 0
    browser_calls = {}
  end)

  after_each(function()
    M.close()
    M.config.browser = "default"
  end)

  it("reopens the app window on a running preview and closes it with the preview", function()
    M.config.browser = "app"
    make_buffer({ "# %%", "x = 1" }, vim.fn.tempname() .. ".ipynb")
    M.open()
    last_start_opts.on_ready()
    M.open()
    M.close()
    assert.are.equal(1, server_start_calls)
    assert.are.same({
      { "open", server_stub.url, "app" },
      { "open", server_stub.url, "app" },
      { "close" },
    }, browser_calls)
  end)

  it("opens the preview again on a running session for every browser setting", function()
    local notifications = {}
    local orig_notify = vim.notify
    vim.notify = function(msg)
      table.insert(notifications, msg)
    end
    for _, preference in ipairs({ "default", false, { "surf" } }) do
      M.config.browser = preference
      make_buffer({ "# %%", "x = 1" }, vim.fn.tempname() .. ".ipynb")
      browser_calls = {}
      M.open()
      last_start_opts.on_ready()
      M.open()
      assert.are.same({
        { "open", server_stub.url, preference },
        { "open", server_stub.url, preference },
      }, browser_calls)
      M.close()
    end
    vim.notify = orig_notify
    assert.are.equal(3, server_start_calls)
    assert.are.same({}, notifications)
  end)

  it("clears buffer-local autocmds on M.close() so old buffer delete keeps new session", function()
    local first = make_buffer({ "# %%", "x = 1" }, vim.fn.tempname() .. ".ipynb")
    M.open()
    last_start_opts.on_ready()
    assert.is_true(session.is_active())
    M.close()

    local second = make_buffer({ "# %%", "y = 2" }, vim.fn.tempname() .. ".ipynb")
    M.open()
    last_start_opts.on_ready()
    assert.is_true(session.is_active())
    assert.are.equal(second, session.bufnr)

    vim.api.nvim_buf_delete(first, { force = true })
    assert.is_true(session.is_active())
    assert.are.equal(second, session.bufnr)
  end)

  it("does not trigger render on BufEnter or BufWritePost (uses sync on save)", function()
    local bufnr = make_buffer({ "# %%", "x = 1" }, vim.fn.tempname() .. ".ipynb")
    M.open()
    last_start_opts.on_ready()
    requests = {}

    vim.api.nvim_exec_autocmds("BufEnter", { buffer = bufnr })
    assert.are.equal(0, #requests)

    vim.api.nvim_exec_autocmds("BufWritePost", { buffer = bufnr })
    assert.are.equal(1, #requests)
    assert.are.equal("sync", requests[1].cmd)
  end)

  it("sends cell, line in cell, body length and window ratio on cursor moves", function()
    local lines = { "# %%", "a = 1", "", "# %% [markdown]", "# title", "# text" }
    local bufnr = make_buffer(lines, vim.fn.tempname() .. ".ipynb")
    M.open()
    last_start_opts.on_ready()
    requests = {}

    vim.api.nvim_win_set_cursor(0, { 6, 0 })
    vim.api.nvim_exec_autocmds("CursorMoved", { buffer = bufnr })
    assert.are.equal(1, #requests)
    assert.are.equal("cursor", requests[1].cmd)
    local fields = requests[1].fields
    assert.are.same({ 1, 2, 2 }, { fields.index, fields.line, fields.lines })
    assert.is_true(fields.ratio > 0 and fields.ratio < 1)

    -- an unchanged position is not sent again
    vim.api.nvim_exec_autocmds("CursorMovedI", { buffer = bufnr })
    vim.api.nvim_exec_autocmds("WinScrolled", { buffer = bufnr })
    assert.are.equal(1, #requests)
  end)

  it("sends only the cell index with line_sync = false", function()
    local lines = { "# %%", "a = 1", "b = 2" }
    local bufnr = make_buffer(lines, vim.fn.tempname() .. ".ipynb")
    M.config.line_sync = false
    M.open()
    requests = {}
    -- the position goes out once the server is ready, line moves inside the cell do not
    last_start_opts.on_ready()

    vim.api.nvim_win_set_cursor(0, { 2, 0 })
    vim.api.nvim_exec_autocmds("CursorMoved", { buffer = bufnr })
    vim.api.nvim_win_set_cursor(0, { 3, 0 })
    vim.api.nvim_exec_autocmds("CursorMoved", { buffer = bufnr })
    M.config.line_sync = "both"
    local sent = vim.tbl_filter(function(r)
      return r.cmd == "cursor"
    end, requests)
    assert.are.equal(1, #sent)
    assert.are.same({ index = 0 }, sent[1].fields)
  end)

  it("follows the preview in mode both and marks the cursor echo", function()
    local lines = { "# %%" }
    for k = 1, 60 do
      lines[#lines + 1] = "v" .. k .. " = " .. k
    end
    local bufnr = make_buffer(lines, vim.fn.tempname() .. ".ipynb")
    M.open()
    last_start_opts.on_ready()
    requests = {}

    last_start_opts.on_event({ type = "preview_line", source = "scroll", index = 0, line = 30, ratio = 0.5 })
    assert.are.equal(31, vim.api.nvim_win_get_cursor(0)[1])
    assert.are.equal(1, #requests)
    local fields = requests[1].fields
    assert.are.same({ 0, 30, "preview", true }, { fields.index, fields.line, fields.from, fields.follow })

    -- the cursor autocmds see the position already sent
    vim.api.nvim_exec_autocmds("CursorMoved", { buffer = bufnr })
    vim.api.nvim_exec_autocmds("WinScrolled", { buffer = bufnr })
    assert.are.equal(1, #requests)

    -- other modes leave the cursor alone
    M.set_sync("forward")
    assert.is_nil(requests[2].fields.follow)
    last_start_opts.on_event({ type = "preview_line", source = "click", index = 0, line = 5, ratio = 0.5 })
    assert.are.equal(31, vim.api.nvim_win_get_cursor(0)[1])
    M.set_sync("off")
    assert.are.same({ index = 0 }, requests[3].fields)
    M.set_sync("both")
    assert.are.equal(4, #requests)
    assert.is_true(requests[4].fields.follow)
  end)

  it("confirms every click the cursor takes, and none it refuses", function()
    local lines = { "# %%" }
    for k = 1, 60 do
      lines[#lines + 1] = "v" .. k .. " = " .. k
    end
    make_buffer(lines, vim.fn.tempname() .. ".ipynb")
    M.open()
    last_start_opts.on_ready()
    requests = {}

    last_start_opts.on_event({ type = "preview_line", source = "click", index = 0, line = 30, ratio = 0.5 })
    assert.are.equal(31, vim.api.nvim_win_get_cursor(0)[1])
    assert.are.equal(1, #requests)
    assert.are.same({ 0, 30, "click" }, { requests[1].fields.index, requests[1].fields.line, requests[1].fields.from })

    -- a click on the line already under the cursor, at its height, still answers the page
    last_start_opts.on_event({ type = "preview_line", source = "click", index = 0, line = 30, ratio = 0.5 })
    assert.are.equal(2, #requests)
    assert.are.equal("click", requests[2].fields.from)
    -- a scroll to the same place does not
    last_start_opts.on_event({ type = "preview_line", source = "scroll", index = 0, line = 30, ratio = 0.5 })
    assert.are.equal(2, #requests)

    -- outside normal mode the click is refused and nothing goes back
    local get_mode = vim.api.nvim_get_mode
    vim.api.nvim_get_mode = function()
      return { mode = "i", blocking = false }
    end
    last_start_opts.on_event({ type = "preview_line", source = "click", index = 0, line = 5, ratio = 0.5 })
    vim.api.nvim_get_mode = get_mode
    assert.are.equal(31, vim.api.nvim_win_get_cursor(0)[1])
    assert.are.equal(2, #requests)
  end)

  it("tells the page about a new sync mode from another window", function()
    local bufnr = make_buffer({ "# %%", "a = 1", "b = 2" }, vim.fn.tempname() .. ".ipynb")
    M.open()
    last_start_opts.on_ready()
    vim.api.nvim_win_set_cursor(0, { 3, 0 })
    local nb_win = vim.api.nvim_get_current_win()
    vim.cmd("vsplit")
    vim.cmd("enew")
    local other_win = vim.api.nvim_get_current_win()
    requests = {}

    M.set_sync("forward")
    assert.are.equal(1, #requests)
    assert.are.same({ 0, 2 }, { requests[1].fields.index, requests[1].fields.line })
    assert.is_nil(requests[1].fields.follow)
    M.set_sync("both")
    assert.are.equal(2, #requests)
    assert.is_true(requests[2].fields.follow)

    -- a scroll in the page moves the notebook window, a click also focuses it
    last_start_opts.on_event({ type = "preview_line", source = "scroll", index = 0, line = 0, ratio = 0.5 })
    assert.are.equal(1, vim.api.nvim_win_get_cursor(nb_win)[1])
    assert.are.equal(other_win, vim.api.nvim_get_current_win())
    last_start_opts.on_event({ type = "preview_line", source = "click", index = 0, line = 2, ratio = 0.5 })
    assert.are.equal(3, vim.api.nvim_win_get_cursor(nb_win)[1])
    assert.are.equal(nb_win, vim.api.nvim_get_current_win())
    vim.api.nvim_win_close(other_win, true)
    assert.are.equal(bufnr, vim.api.nvim_get_current_buf())
  end)

  describe("a double click in the preview", function()
    local events, au

    local function long_notebook()
      local lines = { "# %%" }
      for k = 1, 60 do
        lines[#lines + 1] = "v" .. k .. " = " .. k
      end
      local bufnr = make_buffer(lines, vim.fn.tempname() .. ".ipynb")
      M.open()
      last_start_opts.on_ready()
      requests = {}
      return bufnr
    end

    local function focus(line, extra)
      last_start_opts.on_event(vim.tbl_extend("force", {
        type = "preview_line",
        source = "focus",
        index = 0,
        line = line,
        ratio = 0.5,
      }, extra or {}))
    end

    before_each(function()
      events = {}
      au = vim.api.nvim_create_autocmd("User", {
        pattern = "IpynbPeekFocus",
        callback = function(ev)
          table.insert(events, ev.data)
        end,
      })
    end)

    after_each(function()
      vim.api.nvim_del_autocmd(au)
      M.config.line_sync = "both"
      vim.cmd("silent! only")
      vim.cmd("silent! tabonly")
    end)

    it("brings the notebook window up at the line under every line_sync", function()
      local bufnr = long_notebook()
      local nb_win = vim.api.nvim_get_current_win()
      vim.cmd("vsplit")
      vim.cmd("enew")
      local other_win = vim.api.nvim_get_current_win()

      for k, mode in ipairs({ "off", "forward", "both" }) do
        M.set_sync(mode)
        vim.api.nvim_set_current_win(other_win)
        requests = {}
        focus(10 * k)
        assert.are.equal(nb_win, vim.api.nvim_get_current_win())
        assert.are.equal(10 * k + 1, vim.api.nvim_win_get_cursor(nb_win)[1])
        assert.are.same({ bufnr = bufnr, cell = 1, line = 10 * k + 1 }, events[k])
        -- the page hears it as a click, so it does not scroll back at the reader
        assert.are.equal(1, #requests)
        assert.are.equal("click", requests[1].fields.from)
      end
      -- placed at the clicked height, as a click would
      assert.are.equal(math.floor(0.5 * vim.api.nvim_win_get_height(nb_win)) + 1, vim.fn.winline())
    end)

    it("switches to the tabpage that shows the notebook, or shows it here", function()
      local bufnr = long_notebook()
      local nb_win = vim.api.nvim_get_current_win()
      vim.cmd("tabnew")
      focus(5)
      assert.are.equal(nb_win, vim.api.nvim_get_current_win())
      assert.are.equal(6, vim.api.nvim_win_get_cursor(0)[1])

      vim.cmd("enew")
      assert.are.equal(-1, vim.fn.bufwinid(bufnr))
      focus(7)
      assert.are.equal(bufnr, vim.api.nvim_get_current_buf())
      assert.are.equal(8, vim.api.nvim_win_get_cursor(0)[1])
      assert.are.equal(2, #events)
    end)

    it("ends an insert begun in another buffer and leaves the command line alone", function()
      long_notebook()
      local nb_win = vim.api.nvim_get_current_win()
      vim.cmd("vsplit")
      vim.cmd("enew")
      local other_win = vim.api.nvim_get_current_win()
      local get_mode, stops = vim.api.nvim_get_mode, 0
      vim.cmd.stopinsert = function()
        stops = stops + 1
      end
      local mode = "i"
      vim.api.nvim_get_mode = function()
        return { mode = mode, blocking = false }
      end

      focus(20)
      assert.are.equal(1, stops)
      assert.are.equal(nb_win, vim.api.nvim_get_current_win())
      -- an insert in the notebook itself carries on at the new line
      focus(25)
      assert.are.equal(1, stops)
      assert.are.equal(26, vim.api.nvim_win_get_cursor(nb_win)[1])

      mode = "c"
      vim.api.nvim_set_current_win(other_win)
      requests = {}
      focus(30)
      vim.api.nvim_get_mode = get_mode
      vim.cmd.stopinsert = nil
      assert.are.equal(other_win, vim.api.nvim_get_current_win())
      assert.are.equal(26, vim.api.nvim_win_get_cursor(nb_win)[1])
      assert.are.equal(0, #requests)
      -- the terminal still comes up to show the prompt
      assert.are.same({ cell = 1, line = 31 }, { cell = events[3].cell, line = events[3].line })
    end)

    it("leaves a pending operator in its own buffer", function()
      long_notebook()
      local nb_win = vim.api.nvim_get_current_win()
      local before = vim.api.nvim_win_get_cursor(nb_win)[1]
      vim.cmd("vsplit")
      vim.cmd("enew")
      local other_win = vim.api.nvim_get_current_win()
      local get_mode = vim.api.nvim_get_mode
      vim.api.nvim_get_mode = function()
        return { mode = "no", blocking = false }
      end

      focus(30)
      vim.api.nvim_get_mode = get_mode
      assert.are.equal(other_win, vim.api.nvim_get_current_win())
      assert.are.equal(before, vim.api.nvim_win_get_cursor(nb_win)[1])
      assert.are.equal(0, #requests)
      assert.are.same({ cell = 1, line = 31 }, { cell = events[1].cell, line = events[1].line })
    end)

    it("shows a hidden notebook in a normal window, not in the current float", function()
      local bufnr = long_notebook()
      local main = vim.api.nvim_get_current_win()
      vim.cmd("enew")
      local fbuf = vim.api.nvim_create_buf(false, true)
      local float = vim.api.nvim_open_win(fbuf, true, { relative = "editor", row = 1, col = 1, width = 20, height = 3 })

      focus(7)
      local cur, in_float = vim.api.nvim_get_current_win(), vim.api.nvim_win_get_buf(float)
      vim.api.nvim_win_close(float, true)
      assert.are.equal(fbuf, in_float)
      assert.are.equal(main, cur)
      assert.are.equal(bufnr, vim.api.nvim_win_get_buf(main))
      assert.are.equal(8, vim.api.nvim_win_get_cursor(main)[1])
      assert.are.equal(1, #events)
    end)

    it("ignores a cell that is not there", function()
      long_notebook()
      focus(1, { index = 4 })
      assert.are.equal(0, #events)
      assert.are.equal(0, #requests)
    end)
  end)

  it("flushes sync_now before dag_query in run_affected, run_slice, deps, audit", function()
    local lines = { "# %%", "a = 1", "# %%", "b = 2", "# %%", "c = a + 3" }
    make_buffer(lines, vim.fn.tempname() .. ".ipynb")
    M.open()
    last_start_opts.on_ready()
    requests = {}
    cancelled_keys = {}

    vim.api.nvim_win_set_cursor(0, { 2, 0 })
    M.run_affected()
    assert.are.equal("sync", cancelled_keys[1])
    assert.are.equal("sync", requests[1].cmd)
    assert.are.equal("dag_query", requests[2].cmd)
    assert.are.equal("affected", requests[2].fields.kind)
    assert.are.equal(0, requests[2].fields.index)

    requests[2].cb({ ok = true, indices = { 0, 2 } })
    assert.are.equal("execute", requests[3].cmd)
    assert.are.equal(0, requests[3].fields.index)

    last_start_opts.on_event({
      type = "cell_status",
      index = 0,
      status = "idle",
      execution_count = 1,
      has_error = false,
    })
    assert.are.equal("execute", requests[4].cmd)
    assert.are.equal(2, requests[4].fields.index)

    -- run_slice
    requests = {}
    vim.api.nvim_win_set_cursor(0, { 6, 0 })
    M.run_slice()
    assert.are.equal("sync", requests[1].cmd)
    assert.are.equal("dag_query", requests[2].cmd)
    assert.are.equal("upstream", requests[2].fields.kind)

    -- deps & audit
    requests = {}
    M.deps()
    assert.are.equal("sync", requests[1].cmd)
    assert.are.equal("dag_query", requests[2].cmd)
    assert.are.equal("deps", requests[2].fields.kind)

    requests = {}
    M.audit()
    assert.are.equal("sync", requests[1].cmd)
    assert.are.equal("dag_query", requests[2].cmd)
    assert.are.equal("audit", requests[2].fields.kind)
  end)

  it("lets a cell's output block follow its output while the cell runs", function()
    local ipynb = require("ipynb-peek.ipynb")
    local output = require("ipynb-peek.output")
    local ns = vim.api.nvim_create_namespace("ipynb-peek-output")
    output.setup({ enable = true, max_lines = 4 }, "<leader>jv")
    local path = vim.fn.tempname() .. ".ipynb"
    local notebook = ipynb.encode_notebook({
      nbformat = 4,
      nbformat_minor = 5,
      metadata = vim.empty_dict(),
      cells = {
        {
          cell_type = "code",
          metadata = vim.empty_dict(),
          execution_count = vim.NIL,
          outputs = {},
          source = { "run()" },
        },
      },
    })
    vim.fn.writefile(vim.split(notebook, "\n", { plain = true }), path, "b")
    local bufnr = make_buffer({}, path)
    ipynb.read_buffer(bufnr, path)
    local function rows()
      local mark = vim.api.nvim_buf_get_extmarks(bufnr, ns, 0, -1, { details = true })[1]
      return vim.tbl_map(function(line)
        return line[2][1]
      end, mark[4].virt_lines)
    end
    local function outputs(n)
      local text = {}
      for i = 1, n do
        text[i] = "line " .. i .. "\n"
      end
      last_start_opts.on_event({
        type = "cell_outputs",
        index = 0,
        outputs = { { output_type = "stream", name = "stdout", text = text } },
      })
    end

    M.open()
    last_start_opts.on_ready()
    last_start_opts.on_event({ type = "cell_status", index = 0, status = "busy" })
    outputs(3)
    assert.are.same({ "line 1", "line 2", "line 3" }, rows())
    outputs(9)
    assert.are.same({ "... 6 earlier lines: <leader>jv", "line 7", "line 8", "line 9" }, rows())
    last_start_opts.on_event({ type = "cell_status", index = 0, status = "idle", execution_count = 1 })
    assert.are.same({ "line 1", "line 2", "line 3", "... 6 more lines: <leader>jv" }, rows())

    last_start_opts.on_event({ type = "cell_status", index = 0, status = "busy" })
    assert.are.equal("line 9", rows()[4])
    M.close()
    assert.are.equal("line 1", rows()[1])
    output.setup({ enable = false })
  end)

  it("rejects a second notebook while one session is running", function()
    local first = make_buffer({ "# %%", "1" }, vim.fn.tempname() .. ".ipynb")
    M.open()
    make_buffer({ "# %%", "2" }, vim.fn.tempname() .. ".ipynb")
    local notifications = {}
    local orig_notify = vim.notify
    vim.notify = function(msg)
      table.insert(notifications, msg)
    end
    M.open()
    vim.notify = orig_notify
    assert.are.equal(1, server_start_calls)
    assert.is_truthy(notifications[1]:find("already running for another notebook", 1, true))
    assert.are.equal(first, session.bufnr)
  end)

  it("tears down cleanly on unexpected server exit while active", function()
    make_buffer({ "# %%", "1" }, vim.fn.tempname() .. ".ipynb")
    M.open()
    last_start_opts.on_ready()
    assert.is_true(session.is_active())

    last_start_opts.on_exit()
    assert.are.equal("idle", session.state)
  end)

  it("repaints status signs after a caching statuscolumn has dropped the old ones", function()
    local bufnr = make_buffer({ "# %%", "1" }, vim.fn.tempname() .. ".ipynb")
    M.open()
    last_start_opts.on_ready()

    -- like snacks.statuscolumn: signs are read once and kept until the cache is wiped
    local cache, shown = {}, {}
    _G.ipynb_peek_test_statuscolumn = function()
      local lnum = vim.v.lnum
      if cache[lnum] == nil then
        local marks = vim.api.nvim_buf_get_extmarks(
          bufnr,
          -1,
          { lnum - 1, 0 },
          { lnum - 1, -1 },
          { details = true, type = "sign" }
        )
        cache[lnum] = marks[1] and vim.trim(marks[1][4].sign_text) or ""
      end
      shown[lnum] = cache[lnum]
      return cache[lnum] .. " "
    end
    local win = vim.api.nvim_get_current_win()
    vim.wo[win].statuscolumn = "%!v:lua.ipynb_peek_test_statuscolumn()"

    local client_stub = package.loaded["ipynb-peek.client"]
    local debounce = client_stub.debounce
    local pending = {}
    client_stub.debounce = function(key, _, callback)
      pending[key] = callback
    end

    last_start_opts.on_event({ type = "cell_status", index = 0, status = "busy", has_error = false })
    vim.cmd.redraw()
    assert.are.equal("●", shown[1])
    last_start_opts.on_event({
      type = "cell_status",
      index = 0,
      status = "idle",
      execution_count = 1,
      duration_ms = 3,
      has_error = false,
    })
    last_start_opts.on_event({ type = "dag_status", stale = {} })
    vim.cmd.redraw()
    assert.are.equal("●", shown[1])

    cache = {}
    for _, callback in pairs(pending) do
      callback()
    end
    vim.cmd.redraw()

    client_stub.debounce = debounce
    vim.wo[win].statuscolumn = ""
    _G.ipynb_peek_test_statuscolumn = nil
    assert.are.equal("✓", shown[1])
  end)
end)

describe("M.start and start_on_run", function()
  local orig_notify = vim.notify
  local notifications

  local function sent()
    return vim.tbl_map(function(r)
      return r.cmd
    end, requests)
  end

  before_each(function()
    M.close()
    requests = {}
    server_start_calls = 0
    browser_calls = {}
    notifications = {}
    vim.notify = function(msg)
      table.insert(notifications, msg)
    end
  end)

  after_each(function()
    vim.notify = orig_notify
    M.close()
    M.config.start_on_run = false
    M.config.browser = "default"
    M.config.startup_timeout_ms = 10000
    server_stub.error = nil
  end)

  it("starts a session without a preview and runs cells on it", function()
    make_buffer({ "# %%", "x = 1" }, vim.fn.tempname() .. ".ipynb")
    M.start()
    assert.are.equal(1, server_start_calls)
    assert.are.equal("starting", session.state)
    last_start_opts.on_ready()
    assert.is_true(session.is_active())
    assert.are.same({}, browser_calls)
    assert.are.same({ "render", "cursor" }, sent())

    requests = {}
    vim.api.nvim_win_set_cursor(0, { 2, 0 })
    M.run_cell()
    assert.are.same({ "execute" }, sent())

    M.start()
    assert.are.equal(1, server_start_calls)
    assert.is_truthy(notifications[#notifications]:find("already running", 1, true))
  end)

  it("opens the preview on a started session without a second server", function()
    M.config.browser = false
    make_buffer({ "# %%", "x = 1" }, vim.fn.tempname() .. ".ipynb")
    M.start()
    -- asked for twice while starting, opened once when ready
    M.open()
    M.open()
    assert.are.same({}, browser_calls)
    last_start_opts.on_ready()
    assert.are.same({ { "open", server_stub.url, false } }, browser_calls)
    M.open()
    assert.are.equal(2, #browser_calls)
    assert.are.equal(1, server_start_calls)
  end)

  it("refuses runs without a session when start_on_run is off", function()
    make_buffer({ "# %%", "x = 1", "# %%", "y = 2" }, vim.fn.tempname() .. ".ipynb")
    vim.api.nvim_win_set_cursor(0, { 2, 0 })
    M.run_cell_and_advance()
    M.run_all()
    assert.are.equal(2, vim.api.nvim_win_get_cursor(0)[1])
    assert.are.equal(0, server_start_calls)
    assert.are.equal(2, #notifications)
    assert.is_truthy(notifications[1]:find("no notebook session is running", 1, true))
  end)

  it("starts the session on the first run and sends queued runs behind the render", function()
    M.config.start_on_run = true
    make_buffer({ "# %%", "x = 1", "# %%", "y = x + 1", "# %%", "z = 3" }, vim.fn.tempname() .. ".ipynb")
    vim.api.nvim_win_set_cursor(0, { 2, 0 })
    M.run_cell_and_advance()
    assert.are.equal(4, vim.api.nvim_win_get_cursor(0)[1])
    M.run_cell_and_advance()
    assert.are.equal(6, vim.api.nvim_win_get_cursor(0)[1])
    assert.are.equal(1, server_start_calls)
    assert.are.same({}, requests)
    assert.are.same({ "[ipynb-peek] starting the kernel…" }, notifications)

    last_start_opts.on_ready()
    assert.are.same({ "render", "execute", "execute", "cursor" }, sent())
    assert.are.same({ 0, "x = 1" }, { requests[2].fields.index, requests[2].fields.code })
    assert.are.same({ 1, "y = x + 1" }, { requests[3].fields.index, requests[3].fields.code })
    assert.are.same({}, browser_calls)

    requests = {}
    M.run_cell()
    assert.are.same({ "execute" }, sent())
    assert.are.equal(1, #notifications)
  end)

  it("queues run all and run slice, and keeps a second notebook out", function()
    M.config.start_on_run = true
    local first = make_buffer({ "# %%", "a = 1", "# %%", "b = a" }, vim.fn.tempname() .. ".ipynb")
    M.run_all()
    vim.api.nvim_win_set_cursor(0, { 4, 0 })
    M.run_slice()

    make_buffer({ "# %%", "c = 1" }, vim.fn.tempname() .. ".ipynb")
    vim.api.nvim_win_set_cursor(0, { 2, 0 })
    M.run_cell()
    assert.are.equal(1, server_start_calls)
    assert.is_truthy(notifications[#notifications]:find("belongs to the notebook", 1, true))

    vim.api.nvim_set_current_buf(first)
    last_start_opts.on_ready()
    assert.are.same({ "render", "execute", "sync", "dag_query", "cursor" }, sent())
    assert.are.equal(0, requests[2].fields.index)
    assert.are.same({ "upstream", 1 }, { requests[4].fields.kind, requests[4].fields.index })
  end)

  it("drops queued runs with an error when the server fails or times out", function()
    M.config.start_on_run = true
    make_buffer({ "# %%", "x = 1" }, vim.fn.tempname() .. ".ipynb")
    vim.api.nvim_win_set_cursor(0, { 2, 0 })

    M.run_cell()
    local dead = last_start_opts
    server_stub.error = "boom"
    dead.on_exit()
    assert.are.equal("idle", session.state)
    assert.are.equal("[ipynb-peek] boom", notifications[#notifications])
    dead.on_ready()
    assert.are.same({}, requests)

    local orig_start = server_stub.start
    server_stub.start = function()
      server_start_calls = server_start_calls + 1
      return false
    end
    notifications = {}
    server_stub.error = "no python"
    M.run_cell()
    server_stub.start = orig_start
    assert.are.same({ "[ipynb-peek] no python" }, notifications)
    assert.are.equal("idle", session.state)

    M.config.startup_timeout_ms = 20
    M.run_cell()
    assert.are.equal(3, server_start_calls)
    assert.is_true(vim.wait(1000, function()
      return session.state == "idle"
    end))
    assert.are.equal("[ipynb-peek] server timed out after 20ms", notifications[#notifications])
    assert.are.same({}, requests)
  end)
end)
