--- Run by a child nvim for specs that need the autocmds typing fires: opens a
--- notebook through the plugin and types one key per idle cycle, since keys
--- queued together, as feedkeys() queues them, merge or skip CursorMoved(I)
--- and TextChanged(I). A key is a string for nvim_input() or { lua = chunk },
--- run in its place for a change typing does not make. Job and result are
--- JSON files; see typing() in tests/cells_spec.lua.
---
--- An error or a run past its deadline ends the child with a non-zero code and
--- the reason on stderr, so the spec fails at once instead of waiting on it.
local TICK = 150

local function fail(err)
  io.stderr:write(tostring(err) .. "\n")
  vim.cmd("cquit")
end

local function run()
  local job = vim.json.decode(table.concat(vim.fn.readfile(vim.env.IPYNB_PEEK_TYPING_JOB), "\n"))

  -- fast callback: still ends a child stuck where scheduled callbacks wait
  vim.uv.new_timer():start((#job.keys + 1) * TICK + 4000, 0, function()
    io.stderr:write("typing run passed its deadline\n")
    os.exit(2)
  end)

  local ipynb = require("ipynb-peek.ipynb")
  vim.cmd("runtime plugin/ipynb-peek.lua")
  require("ipynb-peek").setup({})

  local path = vim.fn.tempname() .. ".ipynb"
  local notebook = ipynb.encode_notebook(ipynb.from_lines(job.lines, {}))
  vim.fn.writefile(vim.split(notebook, "\n", { plain = true }), path, "b")
  vim.cmd.edit(vim.fn.fnameescape(path))
  local bufnr = vim.api.nvim_get_current_buf()
  vim.bo[bufnr].comments = "b:#,fb:-"
  vim.bo[bufnr].formatoptions = job.formatoptions
  vim.api.nvim_win_set_cursor(0, job.cursor)

  local fired = {}
  local watched = { "CursorMoved", "CursorMovedI", "TextChanged", "TextChangedI", "InsertEnter" }
  vim.api.nvim_create_autocmd(watched, {
    buffer = bufnr,
    callback = function(args)
      fired[#fired + 1] = args.event
    end,
  })

  local function snapshot()
    local undo = vim.fn.undotree(bufnr)
    local state = {
      lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false),
      cursor = vim.api.nvim_win_get_cursor(0),
      mode = vim.api.nvim_get_mode().mode,
      events = fired,
      undo = { cur = undo.seq_cur, last = undo.seq_last },
    }
    fired = {}
    return state
  end

  local result = { after = {} }
  local typed = 0

  local function step(timer)
    if typed == 0 then
      result.before = snapshot()
    else
      result.after[typed] = snapshot()
    end
    typed = typed + 1
    local key = job.keys[typed]
    if type(key) == "table" then
      assert(load(key.lua))()
      return
    elseif key then
      vim.api.nvim_input(key)
      return
    end
    timer:stop()
    timer:close()
    vim.fn.writefile({ vim.json.encode(result) }, job.result)
    vim.fn.delete(path)
    vim.cmd("qa!")
  end

  local timer = vim.uv.new_timer()
  timer:start(
    TICK,
    TICK,
    vim.schedule_wrap(function()
      local ok, err = xpcall(step, debug.traceback, timer)
      if not ok then
        fail(err)
      end
    end)
  )
end

local ok, err = xpcall(run, debug.traceback)
if not ok then
  fail(err)
end
