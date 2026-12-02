local server_start_calls = 0
local last_start_opts = nil
local requests = {}
local cancelled_keys = {}
-- every server.new() in start order; each keeps its own start opts
local servers = {}

-- the real Client, for specs that need its timers
package.loaded["ipynb-peek.client"] = nil
local real_client = require("ipynb-peek.client")

local server_stub = {
  port = 1,
  ready = true,
  url = "http://127.0.0.1:1/?token=t",
  start = function(self, opts)
    server_start_calls = server_start_calls + 1
    last_start_opts = opts
    self.opts = opts
    return true
  end,
  stop = function(self)
    self.stopped = true
  end,
  send = function(self, cmd, fields, cb)
    table.insert(requests, { cmd = cmd, fields = fields, cb = cb, server = self })
  end,
}
-- instances fall back to the module table, so a spec can still set
-- server_stub.error / server_stub.start for every server
server_stub.new = function()
  local srv = setmetatable({}, { __index = server_stub })
  table.insert(servers, srv)
  return srv
end
package.loaded["ipynb-peek.server"] = server_stub
local browser_calls = {}
-- slot of every browser open/close, in call order
local browser_slots = {}
package.loaded["ipynb-peek.browser"] = {
  open = function(url, preference, _, slot)
    table.insert(browser_calls, { "open", url, preference })
    table.insert(browser_slots, { "open", slot })
  end,
  close = function(slot)
    table.insert(browser_calls, { "close" })
    table.insert(browser_slots, { "close", slot })
  end,
}
local client_stub = {
  request = function(self, cmd, fields, cb)
    table.insert(requests, { cmd = cmd, fields = fields, cb = cb, server = self.server })
  end,
  debounce = function(_, _, _, callback)
    callback()
  end,
  throttle = function(_, _, _, callback)
    callback()
  end,
  debounced_request = function() end,
  cancel_key = function(_, key)
    table.insert(cancelled_keys, key)
  end,
  cancel_all = function() end,
}
local function stub_client(srv)
  return setmetatable({ server = srv }, { __index = client_stub })
end
local new_client = stub_client
client_stub.new = function(srv)
  return new_client(srv)
end
package.loaded["ipynb-peek.client"] = client_stub

local M = require("ipynb-peek")
local session = require("ipynb-peek.session")

-- the oldest live session; most specs run one at a time
local function live()
  return session.list()[1]
end

local function live_state()
  local sess = live()
  return sess and sess.state or "idle"
end

local function live_bufnr()
  local sess = live()
  return sess and sess.bufnr
end

local function live_active()
  local sess = live()
  return sess ~= nil and sess:is_active()
end

local function make_buffer(lines, name)
  local bufnr = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, lines)
  if name then
    vim.api.nvim_buf_set_name(bufnr, name)
  end
  vim.api.nvim_set_current_buf(bufnr)
  return bufnr
end

describe("M.setup", function()
  it("maps no keys with keymaps = false", function()
    local defaults = vim.deepcopy(M.config.keymaps)
    local ok, err = pcall(M.setup, { keymaps = false })
    local bufnr = make_buffer({ "# %%", "1" }, vim.fn.tempname() .. ".ipynb")
    vim.api.nvim_exec_autocmds("BufEnter", { buffer = bufnr })
    local mapped = vim.tbl_filter(function(lhs)
      return not vim.tbl_isempty(vim.fn.maparg(lhs, "n", false, true))
    end, vim.tbl_values(defaults))
    M.setup({ keymaps = defaults })
    assert.is_true(ok, err)
    assert.are.same({}, mapped)
  end)
end)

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

  it("moves the current window when the notebook shows in a split", function()
    local bufnr = make_buffer(lines)
    vim.cmd("split")
    local other = vim.api.nvim_get_current_win()
    vim.cmd("wincmd j")
    local current = vim.api.nvim_get_current_win()
    assert.are_not.equal(current, vim.fn.bufwinid(bufnr))
    vim.api.nvim_win_set_cursor(other, { 1, 0 })
    vim.api.nvim_win_set_cursor(current, { 2, 0 })

    M.jump_to_next_cell()
    assert.are.equal(5, vim.api.nvim_win_get_cursor(current)[1])
    M.jump_to_cell(4)
    assert.are.equal(11, vim.api.nvim_win_get_cursor(current)[1])
    assert.are.equal(1, vim.api.nvim_win_get_cursor(other)[1])
    vim.cmd("silent! only")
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
    M.close_all()
    requests = {}
    server_start_calls = 0
    notifications = {}
    vim.notify = function(msg)
      table.insert(notifications, msg)
    end
  end)

  after_each(function()
    vim.notify = orig_notify
    M.close_all()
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

  it("refuses session commands in a notebook shown as raw text", function()
    local bufnr = make_buffer({ "{ not json", "# %%", "x = 1" }, vim.fn.tempname() .. ".ipynb")
    vim.b[bufnr].ipynb_read_error = "bad json"
    vim.api.nvim_win_set_cursor(0, { 3, 0 })
    for _, command in ipairs({ M.run_cell, M.run_cell_and_advance, M.run_all, M.open, M.start, M.restart_kernel }) do
      notifications = {}
      command()
      assert.are.equal(1, #notifications)
      assert.is_truthy(notifications[1]:find("could not be read", 1, true))
    end
    assert.are.equal(0, server_start_calls)
    assert.are.same({}, requests)
  end)

  it("sends no empty code cell to the kernel", function()
    make_buffer({ "# %%", "a = 1", "# %%", "", "# %%", "b = 2" }, vim.fn.tempname() .. ".ipynb")
    M.open()
    last_start_opts.on_ready()
    requests = {}

    vim.api.nvim_win_set_cursor(0, { 3, 0 })
    M.run_cell()
    M.run_cell_and_advance()
    assert.are.same({}, requests)
    assert.are.equal(6, vim.api.nvim_win_get_cursor(0)[1])

    M.run_all()
    assert.are.same({ "execute", 0 }, { requests[1].cmd, requests[1].fields.index })
    requests[1].cb({ ok = true })
    last_start_opts.on_event({ type = "cell_status", index = 0, status = "idle", execution_count = 1 })
    assert.are.equal(2, #requests)
    assert.are.same({ 2, "b = 2" }, { requests[2].fields.index, requests[2].fields.code })
  end)

  it("stops run all at a cell the kernel aborted", function()
    make_buffer({ "# %%", "a = 1", "# %%", "b = 2" }, vim.fn.tempname() .. ".ipynb")
    M.open()
    last_start_opts.on_ready()
    requests = {}

    M.run_all()
    assert.are.same({ "execute", 0 }, { requests[1].cmd, requests[1].fields.index })
    requests[1].cb({ ok = true })
    last_start_opts.on_event({ type = "cell_status", index = 0, status = "idle", execution_count = 3, aborted = true })
    assert.are.equal(1, #requests)
    assert.are.equal("[ipynb-peek] run all stopped: the kernel did not run cell 1", notifications[#notifications])
  end)

  it("says what a restart did to the kernel and to running cells", function()
    make_buffer(mixed, vim.fn.tempname() .. ".ipynb")
    M.open()
    last_start_opts.on_ready()
    requests = {}

    M.restart_kernel()
    assert.are.equal("restart", requests[1].cmd)
    requests[1].cb({ ok = true, started = true, stopped = {} })
    assert.are.equal("[ipynb-peek] kernel restarted", notifications[#notifications])

    M.restart_kernel()
    requests[2].cb({ ok = true, started = false, error = "no kernel", stopped = { 1 } })
    assert.are.equal(
      "[ipynb-peek] kernel stopped; it starts on the next run (no kernel); cell 2 did not complete",
      notifications[#notifications]
    )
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
    M.close_all()
    requests = {}
    cancelled_keys = {}
    server_start_calls = 0
    browser_calls = {}
  end)

  after_each(function()
    M.close_all()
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
    assert.is_true(live_active())
    M.close()

    local second = make_buffer({ "# %%", "y = 2" }, vim.fn.tempname() .. ".ipynb")
    M.open()
    last_start_opts.on_ready()
    assert.is_true(live_active())
    assert.are.equal(second, live_bufnr())

    vim.api.nvim_buf_delete(first, { force = true })
    assert.is_true(live_active())
    assert.are.equal(second, live_bufnr())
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

  it("jumps from the preview in the current window when the notebook shows in a split", function()
    local bufnr = make_buffer({ "# %%", "a = 1", "# %%", "b = 2", "c = 3" }, vim.fn.tempname() .. ".ipynb")
    M.open()
    last_start_opts.on_ready()
    vim.cmd("split")
    local other = vim.api.nvim_get_current_win()
    vim.cmd("wincmd j")
    local current = vim.api.nvim_get_current_win()
    assert.are_not.equal(current, vim.fn.bufwinid(bufnr))
    vim.api.nvim_win_set_cursor(other, { 1, 0 })
    vim.api.nvim_win_set_cursor(current, { 1, 0 })

    last_start_opts.on_event({ type = "goto_cell", index = 1 })
    assert.are.equal(4, vim.api.nvim_win_get_cursor(current)[1])
    last_start_opts.on_event({ type = "jump_cell_line", cell_index = 1, line_offset = 2 })
    assert.are.equal(5, vim.api.nvim_win_get_cursor(current)[1])
    assert.are.equal(1, vim.api.nvim_win_get_cursor(other)[1])
    assert.are.equal(current, vim.api.nvim_get_current_win())
    vim.cmd("silent! only")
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

  it("starts a second notebook's own session while one is running", function()
    local first = make_buffer({ "# %%", "1" }, vim.fn.tempname() .. ".ipynb")
    M.open()
    local first_opts = last_start_opts
    local second = make_buffer({ "# %%", "2" }, vim.fn.tempname() .. ".ipynb")
    local notifications = {}
    local orig_notify = vim.notify
    vim.notify = function(msg)
      table.insert(notifications, msg)
    end
    M.open()
    vim.notify = orig_notify
    assert.are.equal(2, server_start_calls)
    assert.are.same({}, notifications)
    first_opts.on_ready()
    last_start_opts.on_ready()
    assert.is_true(session.get(first):is_active())
    assert.is_true(session.get(second):is_active())
  end)

  it("tears down cleanly on unexpected server exit while active", function()
    make_buffer({ "# %%", "1" }, vim.fn.tempname() .. ".ipynb")
    M.open()
    last_start_opts.on_ready()
    assert.is_true(live_active())

    last_start_opts.on_exit()
    assert.are.equal("idle", live_state())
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
    client_stub.debounce = function(_, key, _, callback)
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
    M.close_all()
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
    M.close_all()
    M.config.start_on_run = false
    M.config.browser = "default"
    M.config.startup_timeout_ms = 10000
    server_stub.error = nil
  end)

  it("starts a session without a preview and runs cells on it", function()
    make_buffer({ "# %%", "x = 1" }, vim.fn.tempname() .. ".ipynb")
    M.start()
    assert.are.equal(1, server_start_calls)
    assert.are.equal("starting", live_state())
    last_start_opts.on_ready()
    assert.is_true(live_active())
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

  it("queues run all and run slice, and starts a second notebook on its own", function()
    M.config.start_on_run = true
    local first = make_buffer({ "# %%", "a = 1", "# %%", "b = a" }, vim.fn.tempname() .. ".ipynb")
    M.run_all()
    vim.api.nvim_win_set_cursor(0, { 4, 0 })
    M.run_slice()
    local first_opts = last_start_opts
    local first_server = servers[#servers]

    local second = make_buffer({ "# %%", "c = 1" }, vim.fn.tempname() .. ".ipynb")
    vim.api.nvim_win_set_cursor(0, { 2, 0 })
    M.run_cell()
    assert.are.equal(2, server_start_calls)
    assert.are.equal("[ipynb-peek] starting the kernel…", notifications[#notifications])
    local second_opts = last_start_opts
    local second_server = servers[#servers]

    vim.api.nvim_set_current_buf(first)
    first_opts.on_ready()
    assert.are.same({ "render", "execute", "sync", "dag_query", "cursor" }, sent())
    assert.are.equal(0, requests[2].fields.index)
    assert.are.same({ "upstream", 1 }, { requests[4].fields.kind, requests[4].fields.index })
    for _, request in ipairs(requests) do
      assert.are.equal(first_server, request.server)
    end

    requests = {}
    vim.api.nvim_set_current_buf(second)
    second_opts.on_ready()
    assert.are.same({ "render", "execute", "cursor" }, sent())
    assert.are.same({ 0, "c = 1" }, { requests[2].fields.index, requests[2].fields.code })
    for _, request in ipairs(requests) do
      assert.are.equal(second_server, request.server)
    end
  end)

  it("drops queued runs with an error when the server fails or times out", function()
    M.config.start_on_run = true
    make_buffer({ "# %%", "x = 1" }, vim.fn.tempname() .. ".ipynb")
    vim.api.nvim_win_set_cursor(0, { 2, 0 })

    M.run_cell()
    local dead = last_start_opts
    server_stub.error = "boom"
    dead.on_exit()
    assert.are.equal("idle", live_state())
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
    assert.are.equal("idle", live_state())

    M.config.startup_timeout_ms = 20
    M.run_cell()
    assert.are.equal(3, server_start_calls)
    assert.is_true(vim.wait(1000, function()
      return live_state() == "idle"
    end))
    assert.are.equal("[ipynb-peek] server timed out after 20ms", notifications[#notifications])
    assert.are.same({}, requests)
  end)
end)

describe("several notebooks", function()
  local orig_notify = vim.notify
  local notifications
  local status_ns = vim.api.nvim_create_namespace("ipynb-peek-status")

  local function notebook(lines)
    return make_buffer(lines or { "# %%", "x = 1" }, vim.fn.tempname() .. ".ipynb")
  end

  -- opens `bufnr`'s preview and readies its server; returns that stub server
  local function ready(bufnr)
    vim.api.nvim_set_current_buf(bufnr)
    M.open()
    local srv = servers[#servers]
    srv.opts.on_ready()
    return srv
  end

  local function sent_to(srv, cmd)
    return vim.tbl_filter(function(r)
      return r.server == srv and (cmd == nil or r.cmd == cmd)
    end, requests)
  end

  local function tail(bufnr)
    return vim.fn.fnamemodify(vim.api.nvim_buf_get_name(bufnr), ":t")
  end

  before_each(function()
    M.close_all()
    requests, cancelled_keys, browser_calls, browser_slots = {}, {}, {}, {}
    server_start_calls = 0
    notifications = {}
    vim.notify = function(msg)
      table.insert(notifications, msg)
    end
  end)

  after_each(function()
    vim.notify = orig_notify
    M.close_all()
    new_client = stub_client
    M.config.port = nil
    M.config.cursor_debounce_ms = 50
    M.config.start_on_run = false
    M.config.browser = "default"
    M.config.theme = "auto"
    M.config.line_sync = "both"
    vim.cmd("silent! only")
  end)

  it("starts one session per notebook, each with its own server, client and slot", function()
    local a = notebook()
    local sa = ready(a)
    local b = notebook()
    local sb = ready(b)
    assert.are.equal(2, server_start_calls)
    assert.are_not.equal(sa, sb)

    local sess_a, sess_b = session.get(a), session.get(b)
    assert.is_true(sess_a:is_active())
    assert.is_true(sess_b:is_active())
    assert.are.equal(sa, sess_a.server)
    assert.are.equal(sb, sess_b.server)
    assert.are.equal(sa, sess_a.client.server)
    assert.are.equal(sb, sess_b.client.server)
    assert.are_not.equal(sess_a.runtime, sess_b.runtime)
    assert.are.same({ 1, 2 }, { sess_a.slot, sess_b.slot })
    assert.are.same({ "render", "cursor" }, vim.tbl_map(function(r)
      return r.cmd
    end, sent_to(sb)))
    assert.are.same({}, notifications)
  end)

  it("routes a notebook's requests to its own server and its events to its own buffer", function()
    local a = notebook({ "# %%", "a = 1" })
    local sa = ready(a)
    local b = notebook({ "# %%", "b = 2" })
    local sb = ready(b)
    requests = {}

    vim.api.nvim_win_set_cursor(0, { 2, 0 })
    M.run_cell()
    M.interrupt_kernel()
    assert.are.same({ "execute", "interrupt" }, vim.tbl_map(function(r)
      return r.cmd
    end, sent_to(sb)))
    assert.are.equal("b = 2", sent_to(sb, "execute")[1].fields.code)
    assert.are.same({}, sent_to(sa))

    sa.opts.on_event({ type = "kernel", name = "kernel-a", running = true })
    sa.opts.on_event({ type = "cell_status", index = 0, status = "busy" })
    sa.opts.on_event({
      type = "cell_outputs",
      index = 0,
      outputs = { { output_type = "stream", name = "stdout", text = { "from a\n" } } },
    })
    local sess_a, sess_b = session.get(a), session.get(b)
    assert.are.equal("kernel-a", sess_a.runtime.kernel.name)
    assert.is_nil(sess_b.runtime.kernel.name)
    assert.is_true(sess_a.runtime:is_busy(0))
    assert.is_false(sess_b.runtime:is_busy(0))
    assert.are.equal(1, #vim.api.nvim_buf_get_extmarks(a, status_ns, 0, -1, {}))
    assert.are.equal(0, #vim.api.nvim_buf_get_extmarks(b, status_ns, 0, -1, {}))
    assert.are.equal(1, #vim.b[a].ipynb_state.cells[1].outputs)
    assert.is_nil(vim.b[b].ipynb_state)
  end)

  it("keeps debounce and throttle timers per session, so closing one spares the other", function()
    new_client = real_client.new
    local a = notebook()
    local sa = ready(a)
    local b = notebook()
    local sb = ready(b)
    -- both renders wait on a 0 ms timer; two syncs wait out sync_debounce_ms
    vim.api.nvim_exec_autocmds("TextChanged", { buffer = a })
    vim.api.nvim_exec_autocmds("TextChanged", { buffer = b })

    -- one cursor window open in A does not hold back B's cursor
    vim.api.nvim_set_current_buf(a)
    vim.api.nvim_win_set_cursor(0, { 2, 0 })
    vim.api.nvim_exec_autocmds("CursorMoved", { buffer = a })
    vim.api.nvim_set_current_buf(b)
    vim.api.nvim_win_set_cursor(0, { 2, 0 })
    vim.api.nvim_exec_autocmds("CursorMoved", { buffer = b })
    assert.are.equal(2, #sent_to(sa, "cursor"))
    assert.are.equal(2, #sent_to(sb, "cursor"))

    M.close(a)
    assert.is_true(vim.wait(2000, function()
      return #sent_to(sb, "sync") == 1
    end))
    assert.are.equal(1, #sent_to(sb, "render"))
    assert.are.same({}, sent_to(sa, "render"))
    assert.are.same({}, sent_to(sa, "sync"))
  end)

  it("drops a trailing cursor move once another notebook is the current buffer", function()
    new_client = real_client.new
    M.config.cursor_debounce_ms = 80
    local a = notebook({ "# %%", "a1", "a2", "a3", "a4", "a5" })
    local sa = ready(a)
    local b = notebook({ "# %%", "b1", "# %%", "b2", "b3", "b4" })
    ready(b)
    vim.cmd("silent! only")
    vim.api.nvim_win_set_buf(0, a)
    local win_a = vim.api.nvim_get_current_win()
    vim.cmd("vsplit")
    vim.api.nvim_win_set_buf(0, b)
    local win_b = vim.api.nvim_get_current_win()
    vim.api.nvim_set_current_win(win_a)
    -- the renders and the throttle windows from startup run out first
    vim.wait(150)
    requests = {}

    vim.api.nvim_win_set_cursor(win_a, { 2, 0 })
    vim.api.nvim_exec_autocmds("CursorMoved", { buffer = a })
    vim.api.nvim_win_set_cursor(win_a, { 3, 0 })
    vim.api.nvim_exec_autocmds("CursorMoved", { buffer = a })
    vim.api.nvim_set_current_win(win_b)
    vim.api.nvim_win_set_cursor(win_b, { 5, 0 })
    vim.wait(300)
    assert.are.equal(1, #sent_to(sa, "cursor"))
  end)

  it("closes the current notebook's session only, and every one with close_all", function()
    M.config.browser = "app"
    local a = notebook()
    local sa = ready(a)
    local b = notebook()
    local sb = ready(b)
    assert.are.same({ { "open", 1 }, { "open", 2 } }, browser_slots)

    vim.api.nvim_set_current_buf(a)
    vim.cmd("IpynbPeekClose")
    assert.is_nil(session.get(a))
    assert.is_true(sa.stopped)
    assert.is_nil(sb.stopped)
    assert.is_true(session.get(b):is_active())
    assert.are.same({ "close", 1 }, browser_slots[#browser_slots])
    assert.is_true(#vim.api.nvim_get_autocmds({ group = "IpynbPeek", buffer = b }) > 0)

    -- a notebook without a session closes nothing
    M.close()
    assert.are.equal("[ipynb-peek] no session is running for this notebook", notifications[#notifications])
    assert.is_true(session.get(b):is_active())

    -- a buffer that is no notebook closes the only session, as with one notebook
    make_buffer({ "scratch" })
    M.close()
    assert.is_nil(session.get(b))
    assert.is_true(sb.stopped)

    local c = notebook()
    local sc = ready(c)
    local d = notebook()
    local sd = ready(d)
    make_buffer({ "scratch" })
    notifications = {}
    vim.cmd("IpynbPeekClose")
    assert.are.equal(2, session.count())
    assert.is_truthy(notifications[1]:find("several notebook sessions are running", 1, true))
    assert.is_truthy(notifications[1]:find(":IpynbPeekCloseAll", 1, true))
    M.close(0)
    assert.are.same({ notifications[1], notifications[1] }, notifications)

    vim.cmd("IpynbPeekCloseAll")
    assert.are.equal(0, session.count())
    assert.is_true(sc.stopped)
    assert.is_true(sd.stopped)
  end)

  it("closes only the deleted notebook's session, and all of them on exit", function()
    local a = notebook()
    local sa = ready(a)
    local b = notebook()
    local sb = ready(b)
    vim.api.nvim_buf_delete(a, { force = true })
    assert.is_true(sa.stopped)
    assert.is_nil(sb.stopped)
    assert.are.same({ session.get(b) }, session.list())

    local c = notebook()
    local sc = ready(c)
    vim.api.nvim_exec_autocmds("VimLeavePre", {})
    assert.are.equal(0, session.count())
    assert.is_true(sb.stopped)
    assert.is_true(sc.stopped)
  end)

  it("closes the other notebooks when one of them fails to close", function()
    local a = notebook()
    local sa = ready(a)
    local b = notebook()
    local sb = ready(b)
    sa.stop = function()
      error("stop failed")
    end
    M.close_all()
    assert.is_true(sb.stopped)
    assert.is_nil(session.get(b))
    assert.is_truthy(notifications[#notifications]:find("closing a session failed: .*stop failed"))

    sa.stop = nil
    M.close_all()
    assert.are.equal(0, session.count())
  end)

  it("gives slot k the fixed port + k - 1 and hands a freed slot on", function()
    M.config.port = 8899
    local a = notebook()
    local sa = ready(a)
    local b = notebook()
    local sb = ready(b)
    assert.are.same({ 8899, 8900 }, { sa.opts.port, sb.opts.port })

    M.close(a)
    local c = notebook()
    local sc = ready(c)
    local d = notebook()
    local sd = ready(d)
    assert.are.same({ 8899, 8901 }, { sc.opts.port, sd.opts.port })

    M.close_all()
    M.config.port = nil
    local e = notebook()
    local f = notebook()
    assert.is_nil(ready(e).opts.port)
    assert.is_nil(ready(f).opts.port)
  end)

  it("advances a run all only on its own notebook's cell status", function()
    local a = notebook({ "# %%", "a1", "# %%", "a2" })
    local sa = ready(a)
    local b = notebook({ "# %%", "b1", "# %%", "b2" })
    local sb = ready(b)
    requests = {}

    vim.api.nvim_set_current_buf(a)
    M.run_all()
    assert.are.equal(1, #sent_to(sa, "execute"))
    -- B's own run all neither cancels A's chain nor advances it
    vim.api.nvim_set_current_buf(b)
    M.run_all()
    sb.opts.on_event({ type = "cell_status", index = 0, status = "idle", has_error = false })
    assert.are.equal(1, #sent_to(sa, "execute"))
    assert.are.same({ 0, 1 }, vim.tbl_map(function(r)
      return r.fields.index
    end, sent_to(sb, "execute")))

    sa.opts.on_event({ type = "cell_status", index = 0, status = "idle", has_error = false })
    assert.are.same({ 0, 1 }, vim.tbl_map(function(r)
      return r.fields.index
    end, sent_to(sa, "execute")))
    assert.are.equal("a2", sent_to(sa, "execute")[2].fields.code)
  end)

  it("drops late callbacks of a closed session when its notebook gets a new one", function()
    M.config.start_on_run = true
    local a = notebook({ "# %%", "x = 1" })
    vim.api.nvim_win_set_cursor(0, { 2, 0 })
    M.run_cell()
    local old = servers[#servers]
    -- a late exit that slips through then notifies instead of erroring
    old.error = "old server failed"
    M.close()
    M.run_cell()
    local new = servers[#servers]
    assert.are_not.equal(old, new)
    local state = vim.deepcopy(vim.b[a].ipynb_state)
    notifications = {}

    old.opts.on_ready()
    old.opts.on_event({ type = "cell_status", index = 0, status = "busy" })
    old.opts.on_event({
      type = "cell_outputs",
      index = 0,
      outputs = { { output_type = "stream", name = "stdout", text = { "stale\n" } } },
    })
    old.opts.on_exit()
    assert.are.same({}, requests)
    local sess = session.get(a)
    assert.is_true(sess:is_starting())
    assert.is_nil(sess.runtime.cells[0])
    assert.are.same({}, vim.api.nvim_buf_get_extmarks(a, status_ns, 0, -1, {}))
    assert.are.same(state, vim.b[a].ipynb_state)
    assert.are.same({}, notifications)

    new.opts.on_ready()
    assert.is_true(sess:is_active())
    assert.are.same({ "render", "execute", "cursor" }, vim.tbl_map(function(r)
      return r.cmd
    end, requests))
    assert.are.same({}, sent_to(old))
    old.opts.on_exit()
    assert.is_true(sess:is_active())
  end)

  it("starts a notebook's own session on a run only with start_on_run", function()
    local sa = ready(notebook())
    local b = notebook()
    vim.api.nvim_win_set_cursor(0, { 2, 0 })
    M.run_cell()
    assert.are.equal(1, server_start_calls)
    assert.are.equal(
      "[ipynb-peek] no session is running for this notebook - :IpynbPeekStart or :IpynbPeekOpen first",
      notifications[#notifications]
    )
    make_buffer({ "# %%", "y = 2" })
    vim.api.nvim_win_set_cursor(0, { 2, 0 })
    M.run_cell()
    assert.are.equal("[ipynb-peek] this command belongs to the notebook with the running session", notifications[#notifications])

    M.config.start_on_run = true
    M.run_cell()
    assert.are.equal(1, server_start_calls)
    assert.are.equal("[ipynb-peek] this command belongs to the notebook with the running session", notifications[#notifications])

    vim.api.nvim_set_current_buf(b)
    M.run_cell()
    assert.are.equal(2, server_start_calls)
    assert.are.equal("[ipynb-peek] starting the kernel…", notifications[#notifications])
    local sb = servers[#servers]
    requests = {}
    sb.opts.on_ready()
    assert.are.same({ "render", "execute", "cursor" }, vim.tbl_map(function(r)
      return r.cmd
    end, sent_to(sb)))
    assert.are.same({}, sent_to(sa))
  end)

  it("shows each window's own session in the statusline", function()
    local statusline = require("ipynb-peek.statusline")
    _G.ipynb_peek_test_kernel = function()
      return statusline.kernel_status()
    end
    local function drawn(win)
      return vim.api.nvim_eval_statusline("%!v:lua.ipynb_peek_test_kernel()", { winid = win }).str
    end
    local a = notebook()
    local sa = ready(a)
    local b = notebook()
    local sb = ready(b)
    sa.opts.on_event({ type = "kernel", name = "kernel-a", running = true })
    sb.opts.on_event({ type = "kernel", name = "kernel-b", running = true })
    local unstarted = notebook()
    local scratch = make_buffer({ "scratch" })

    vim.cmd("silent! only")
    local win_a = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_buf(win_a, a)
    vim.cmd("vsplit")
    local win_b = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_buf(win_b, b)
    vim.cmd("vsplit")
    local win_new = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_buf(win_new, unstarted)
    vim.cmd("vsplit")
    local win_scratch = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_buf(win_scratch, scratch)

    assert.are.equal("○ kernel-a (idle)", drawn(win_a))
    assert.are.equal("○ kernel-b (idle)", drawn(win_b))
    assert.are.equal("", drawn(win_new))
    session.touch(session.get(a))
    assert.are.equal("○ kernel-a (idle)", drawn(win_scratch))
    session.touch(session.get(b))
    assert.are.equal("○ kernel-b (idle)", drawn(win_scratch))

    -- outside a statusline: the current buffer, or the one asked for
    vim.api.nvim_set_current_win(win_a)
    assert.are.equal("○ kernel-a (idle)", statusline.kernel_status({ "lualine", "self" }))
    assert.is_true(statusline.is_active({}))
    assert.are.equal("○ kernel-b (idle)", statusline.kernel_status(b))
    assert.is_false(statusline.is_active(unstarted))
    _G.ipynb_peek_test_kernel = nil
  end)

  it("pushes a colorscheme change and a new sync mode to every notebook", function()
    M.config.theme = "nvim"
    local a = notebook()
    local sa = ready(a)
    local b = notebook()
    local sb = ready(b)
    vim.cmd("silent! only")
    vim.api.nvim_win_set_buf(0, a)
    vim.cmd("vsplit")
    vim.api.nvim_win_set_buf(0, b)
    requests = {}

    vim.api.nvim_exec_autocmds("ColorScheme", {})
    assert.is_true(vim.wait(1000, function()
      return #sent_to(sa, "theme") == 1 and #sent_to(sb, "theme") == 1
    end))

    M.set_sync("forward")
    assert.are.equal(1, #sent_to(sa, "cursor"))
    assert.are.equal(1, #sent_to(sb, "cursor"))
  end)

  it("names the notebook in its messages only while several run", function()
    local a = notebook()
    local sa = ready(a)
    local b = notebook()
    ready(b)
    assert.are.equal(tail(a), sa.opts.label())

    vim.api.nvim_set_current_buf(a)
    vim.api.nvim_win_set_cursor(0, { 2, 0 })
    requests = {}
    M.run_cell()
    requests[1].cb({ ok = false, error = "boom" })
    assert.are.equal("[ipynb-peek] " .. tail(a) .. ": execute error: boom", notifications[#notifications])

    M.close(b)
    assert.is_nil(sa.opts.label())
    requests = {}
    M.run_cell()
    requests[1].cb({ ok = false, error = "boom" })
    assert.are.equal("[ipynb-peek] execute error: boom", notifications[#notifications])
  end)

  it("names a closed notebook in its late replies, and a background one without cells", function()
    local a = notebook()
    ready(a)
    local b = notebook()
    ready(b)
    local name_a = tail(a)
    vim.api.nvim_set_current_buf(a)
    vim.api.nvim_win_set_cursor(0, { 2, 0 })
    requests = {}
    M.run_cell()
    -- a failure that lands once the buffer is gone still names its notebook
    vim.api.nvim_buf_delete(a, { force = true })
    requests[1].cb({ ok = false, error = "preview server exited" })
    assert.are.equal(
      "[ipynb-peek] " .. name_a .. ": execute error: preview server exited",
      notifications[#notifications]
    )

    local c = notebook({ "x = 1" })
    M.open()
    local sc = servers[#servers]
    vim.api.nvim_set_current_buf(b)
    sc.opts.on_ready()
    assert.are.equal(
      "[ipynb-peek] " .. tail(c) .. ": found no `# %%` cells in this buffer",
      notifications[#notifications]
    )
  end)

  it("lists the live sessions in :checkhealth", function()
    local health = require("ipynb-peek.health")
    local lines = {}
    local orig = {}
    for _, kind in ipairs({ "start", "ok", "info", "warn", "error" }) do
      orig[kind] = vim.health[kind]
      vim.health[kind] = function(msg)
        table.insert(lines, kind .. " " .. msg)
      end
    end
    server_stub.find_python = function() end

    health.check()
    assert.are.equal("info no notebook session running", lines[#lines])

    local a = notebook()
    local sa = ready(a)
    local b = notebook()
    ready(b)
    sa.opts.on_event({ type = "kernel", name = "python3", running = true })
    M.config.port = 8899
    lines = {}
    health.check()
    for kind, fn in pairs(orig) do
      vim.health[kind] = fn
    end
    server_stub.find_python = nil
    assert.are.same({
      "info " .. tail(a) .. ": active, port 1, kernel python3 idle",
      "info " .. tail(b) .. ": active, port 1, kernel not started",
      "info port = 8899: more notebooks take 8900, 8901, ...",
    }, vim.list_slice(lines, #lines - 2))
  end)
end)

local function sent_executes()
  local list = {}
  for _, r in ipairs(requests) do
    if r.cmd == "execute" then
      table.insert(list, { r.fields.index, r.fields.code })
    end
  end
  return list
end

describe("a run asked for while the server starts", function()
  local orig_notify = vim.notify
  local notifications

  before_each(function()
    M.close_all()
    requests = {}
    notifications = {}
    vim.notify = function(msg)
      table.insert(notifications, msg)
    end
    M.config.start_on_run = true
  end)

  after_each(function()
    vim.notify = orig_notify
    M.close_all()
    M.config.start_on_run = false
  end)

  it("runs its own cell after a cell is added above it", function()
    local bufnr = make_buffer({ "# %%", "a = 1", "# %%", "b = 2" }, vim.fn.tempname() .. ".ipynb")
    vim.api.nvim_win_set_cursor(0, { 4, 0 })
    M.run_cell()
    vim.api.nvim_buf_set_lines(bufnr, 0, 0, false, { "# %%", "z = 0" })
    last_start_opts.on_ready()
    assert.are.same({ { 2, "b = 2" } }, sent_executes())
  end)

  it("sends the source its cell had when the run was asked for", function()
    local bufnr = make_buffer({ "# %%", "a = 1" }, vim.fn.tempname() .. ".ipynb")
    vim.api.nvim_win_set_cursor(0, { 2, 0 })
    M.run_cell()
    vim.api.nvim_buf_set_lines(bufnr, 1, 2, false, { "a = pri" })
    last_start_opts.on_ready()
    assert.are.same({ { 0, "a = 1" } }, sent_executes())
  end)

  it("runs its cell after its marker row is retyped or substituted", function()
    make_buffer({ "# %%", "a = 1", "# %%", "b = 2" }, vim.fn.tempname() .. ".ipynb")
    vim.api.nvim_win_set_cursor(0, { 4, 0 })
    M.run_cell()
    vim.api.nvim_win_set_cursor(0, { 2, 0 })
    M.run_cell()
    vim.api.nvim_win_set_cursor(0, { 3, 0 })
    vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("cc# %% Load<Esc>", true, false, true), "xt", false)
    vim.cmd("1s/^# %%/# %% Setup/")
    last_start_opts.on_ready()
    assert.are.same({ { 1, "b = 2" }, { 0, "a = 1" } }, sent_executes())
  end)

  it("is dropped with a notice once its cell is deleted", function()
    local bufnr = make_buffer({ "# %%", "a = 1", "# %%", "b = 2" }, vim.fn.tempname() .. ".ipynb")
    vim.api.nvim_win_set_cursor(0, { 4, 0 })
    M.run_cell()
    vim.api.nvim_buf_set_lines(bufnr, 2, 4, false, {})
    last_start_opts.on_ready()
    assert.are.same({}, sent_executes())
    assert.is_truthy(notifications[#notifications]:find("deleted", 1, true))
  end)
end)

describe("run all while cells are added or deleted", function()
  local orig_notify = vim.notify
  local notifications

  before_each(function()
    M.close_all()
    requests = {}
    notifications = {}
    vim.notify = function(msg)
      table.insert(notifications, msg)
    end
  end)

  after_each(function()
    vim.notify = orig_notify
    M.close_all()
  end)

  local function start(lines)
    local bufnr = make_buffer(lines, vim.fn.tempname() .. ".ipynb")
    M.open()
    last_start_opts.on_ready()
    requests = {}
    M.run_all()
    requests[1].cb({ ok = true })
    return bufnr
  end

  -- an edit as the server sees it: the sync goes out and is answered
  local function edit(bufnr, first, last, lines)
    vim.api.nvim_buf_set_lines(bufnr, first, last, false, lines)
    vim.api.nvim_exec_autocmds("TextChanged", { buffer = bufnr })
    for _, r in ipairs(requests) do
      if r.cmd == "sync" and not r.answered then
        r.answered = true
        r.cb({ ok = true })
      end
    end
  end

  local function idle(index)
    last_start_opts.on_event({ type = "cell_status", index = index, status = "idle", has_error = false })
  end

  local function all_idle(count, done)
    local list = {}
    for i = 0, count - 1 do
      list[i + 1] = { index = i, status = "idle", has_error = false, execution_count = i == done and 1 or vim.NIL }
    end
    last_start_opts.on_event({ type = "cells_status", cells = list })
  end

  it("goes on after a cell is added above the running one", function()
    local bufnr = start({ "# %%", "A", "# %%", "B", "# %%", "C" })
    edit(bufnr, 0, 0, { "# %%", "new" })
    idle(1)
    idle(2)
    assert.are.same({ { 0, "A" }, { 2, "B" }, { 3, "C" } }, sent_executes())
  end)

  it("goes on when the running cell finished before the server moved it", function()
    local bufnr = start({ "# %%", "A", "# %%", "B" })
    vim.api.nvim_buf_set_lines(bufnr, 0, 0, false, { "# %%", "new" })
    idle(0)
    all_idle(3, 1)
    assert.are.same({ { 0, "A" }, { 2, "B" } }, sent_executes())
  end)

  it("skips a deleted cell and keeps each run on its own cell", function()
    local bufnr = start({ "# %%", "A", "# %%", "B", "# %%", "C", "# %%", "D" })
    edit(bufnr, 2, 4, {})
    idle(0)
    idle(1)
    idle(2)
    assert.are.same({ { 0, "A" }, { 1, "C" }, { 2, "D" } }, sent_executes())
  end)

  it("runs each cell with the source it had when run all was asked for", function()
    local bufnr = start({ "# %%", "A", "# %%", "B" })
    vim.api.nvim_buf_set_lines(bufnr, 3, 4, false, { "B edited" })
    idle(0)
    assert.are.same({ { 0, "A" }, { 1, "B" } }, sent_executes())
  end)

  it("goes on after the whole buffer is rewritten with the same text", function()
    local lines = { "# %%", "A", "# %%", "B", "# %%", "C" }
    local bufnr = start(lines)
    vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, lines)
    idle(0)
    idle(1)
    assert.are.same({ { 0, "A" }, { 1, "B" }, { 2, "C" } }, sent_executes())
  end)

  it("goes on after :e! reloads the notebook", function()
    local path = vim.fn.tempname() .. ".ipynb"
    local nb = { nbformat = 4, nbformat_minor = 5, metadata = vim.empty_dict(), cells = {} }
    for _, source in ipairs({ "A", "B", "C" }) do
      table.insert(nb.cells, {
        cell_type = "code",
        metadata = vim.empty_dict(),
        execution_count = vim.NIL,
        outputs = {},
        source = source,
      })
    end
    vim.fn.writefile({ vim.json.encode(nb) }, path)
    vim.cmd.edit(vim.fn.fnameescape(path))
    M.open()
    last_start_opts.on_ready()
    requests = {}
    M.run_all()
    requests[1].cb({ ok = true })
    vim.cmd("edit!")
    idle(0)
    idle(1)
    assert.are.same({ { 0, "A" }, { 1, "B" }, { 2, "C" } }, sent_executes())
  end)

  it("stops with a notice when a rewrite of the whole buffer changes the running cell", function()
    local bufnr = start({ "# %%", "A", "# %%", "B" })
    vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, { "# %%", "A2", "# %%", "B" })
    idle(0)
    assert.are.same({ { 0, "A" } }, sent_executes())
    assert.is_truthy((notifications[#notifications] or ""):find("run all stopped", 1, true))
  end)

  it("stops with a notice when the running cell is deleted", function()
    local bufnr = start({ "# %%", "A", "# %%", "B" })
    edit(bufnr, 0, 2, {})
    all_idle(1)
    assert.are.same({ { 0, "A" } }, sent_executes())
    assert.is_truthy(notifications[#notifications]:find("run all stopped", 1, true))
  end)
end)

describe("reports of a running cell while cells are added", function()
  local ipynb = require("ipynb-peek.ipynb")

  before_each(function()
    M.close_all()
    requests = {}
  end)

  after_each(function()
    M.close_all()
    new_client = stub_client
  end)

  local function sent_syncs()
    return vim.tbl_filter(function(r)
      return r.cmd == "sync"
    end, requests)
  end

  local function stream(index, text)
    last_start_opts.on_event({
      type = "cell_outputs",
      index = index,
      execution_count = 2,
      outputs = { { output_type = "stream", name = "stdout", text = text } },
    })
  end

  it("keeps them off a cell added above it", function()
    local bufnr = make_buffer({ "# %%", "for i in range(3): print(i)" }, vim.fn.tempname() .. ".ipynb")
    M.open()
    last_start_opts.on_ready()
    vim.api.nvim_win_set_cursor(0, { 2, 0 })
    M.run_cell()
    last_start_opts.on_event({ type = "cell_status", index = 0, status = "busy" })
    requests = {}

    vim.api.nvim_buf_set_lines(bufnr, 0, 0, false, { "# %%", "x = 'NEW'" })
    -- sent before the server moved the running cell
    stream(0, "0\n")
    last_start_opts.on_event({ type = "cell_status", index = 0, status = "busy", execution_count = 2 })
    assert.are.equal(1, #sent_syncs())
    sent_syncs()[1].cb({ ok = true })
    stream(1, "0\n1\n")

    local nb = vim.json.decode(ipynb.buffer_to_json(bufnr))
    assert.are.same({ vim.NIL, 0 }, { nb.cells[1].execution_count, #nb.cells[1].outputs })
    assert.are.same({ 2, 1 }, { nb.cells[2].execution_count, #nb.cells[2].outputs })
  end)

  local function running_with_cell_added(lines, cursor, first, added)
    local bufnr = make_buffer(lines, vim.fn.tempname() .. ".ipynb")
    M.open()
    last_start_opts.on_ready()
    vim.api.nvim_win_set_cursor(0, cursor)
    M.run_cell()
    requests = {}
    vim.api.nvim_buf_set_lines(bufnr, first, first, false, added)
    vim.api.nvim_exec_autocmds("TextChanged", { buffer = bufnr })
    return bufnr
  end

  it("keeps the last outputs a cell sends after the server's cells_status", function()
    local bufnr = running_with_cell_added({ "# %%", "x = 1", "# %%", "print(0)" }, { 4, 0 }, 4, { "# %%", "" })
    last_start_opts.on_event({
      type = "cells_status",
      cells = { { index = 0 }, { index = 1, status = "busy", execution_count = 2 }, { index = 2 } },
    })
    stream(1, "0\n")
    last_start_opts.on_event({ type = "cell_status", index = 1, status = "idle", execution_count = 2 })
    sent_syncs()[1].cb({ ok = true })

    local nb = vim.json.decode(ipynb.buffer_to_json(bufnr))
    assert.are.same({ 2, 1 }, { nb.cells[2].execution_count, #nb.cells[2].outputs })
    assert.is_false(session.get(bufnr).runtime:is_busy(1))
  end)

  it("puts reports sent before the server's cells_status on the cell with their count", function()
    local bufnr = running_with_cell_added({ "# %%", "print(0)" }, { 2, 0 }, 0, { "# %%", "x = 'NEW'" })
    -- the outputs went out before the server moved the cell, its idle status
    -- after, both before the server's list, which still shows it busy
    stream(0, "0\n")
    last_start_opts.on_event({ type = "cell_status", index = 1, status = "idle", execution_count = 2 })
    last_start_opts.on_event({
      type = "cells_status",
      cells = { { index = 0, status = "idle" }, { index = 1, status = "busy", execution_count = 2 } },
    })
    sent_syncs()[1].cb({ ok = true })

    local nb = vim.json.decode(ipynb.buffer_to_json(bufnr))
    assert.are.same({ vim.NIL, 0 }, { nb.cells[1].execution_count, #nb.cells[1].outputs })
    assert.are.same({ 2, 1 }, { nb.cells[2].execution_count, #nb.cells[2].outputs })
    assert.is_false(session.get(bufnr).runtime:is_busy(1))
  end)

  it("syncs at once when an edit changes the number of cells", function()
    new_client = real_client.new
    local bufnr = make_buffer({ "# %%", "x = 1" }, vim.fn.tempname() .. ".ipynb")
    M.open()
    last_start_opts.on_ready()
    assert.is_true(vim.wait(1000, function()
      return #vim.tbl_filter(function(r)
        return r.cmd == "render"
      end, requests) == 1
    end))
    requests = {}

    vim.api.nvim_buf_set_lines(bufnr, 0, 0, false, { "# %%", "y = 0" })
    vim.api.nvim_exec_autocmds("TextChanged", { buffer = bufnr })
    assert.are.equal(1, #sent_syncs())
    -- an edit inside a cell still waits out the debounce
    vim.api.nvim_buf_set_lines(bufnr, 1, 2, false, { "y = 1" })
    vim.api.nvim_exec_autocmds("TextChanged", { buffer = bufnr })
    assert.are.equal(1, #sent_syncs())
  end)
end)

describe("the startup render", function()
  after_each(function()
    M.close_all()
    new_client = stub_client
  end)

  it("goes out before a run asked for as the server becomes ready", function()
    new_client = real_client.new
    M.close_all()
    requests = {}
    make_buffer({ "# %%", "x = 1" }, vim.fn.tempname() .. ".ipynb")
    M.open()
    last_start_opts.on_ready()
    vim.api.nvim_win_set_cursor(0, { 2, 0 })
    M.run_cell()
    assert.is_true(vim.wait(1000, function()
      return #sent_executes() == 1
    end))
    local order = {}
    for _, r in ipairs(requests) do
      if r.cmd == "render" or r.cmd == "execute" then
        table.insert(order, r.cmd)
      end
    end
    assert.are.same({ "render", "execute" }, order)
  end)
end)

describe("variables", function()
  local orig_notify = vim.notify
  local notified

  before_each(function()
    M.close_all()
    requests = {}
    notified = {}
    vim.notify = function(msg, level)
      table.insert(notified, { msg, level })
    end
  end)

  after_each(function()
    vim.notify = orig_notify
    M.close_all()
  end)

  it("shows the reply of a busy kernel as a warning", function()
    make_buffer({ "# %%", "x = 1" }, vim.fn.tempname() .. ".ipynb")
    M.open()
    last_start_opts.on_ready()
    M.variables()
    local request = vim.tbl_filter(function(r)
      return r.cmd == "variables"
    end, requests)[1]
    request.cb({ ok = false, error = "the kernel is busy running a cell; try again when it finishes" })
    assert.are.equal(vim.log.levels.WARN, notified[#notified][2])
  end)
end)
