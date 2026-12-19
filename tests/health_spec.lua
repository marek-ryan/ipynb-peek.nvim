local plugin = require("ipynb-peek")
local health = require("ipynb-peek.health")

describe("health.check", function()
  it("reports a configured python that is missing", function()
    local errors, orig_error, orig_python = {}, vim.health.error, plugin.config.python
    vim.health.error = function(msg)
      table.insert(errors, msg)
    end
    plugin.config.python = "/nonexistent/bin/python3"
    local ok, err = pcall(health.check)
    vim.health.error = orig_error
    plugin.config.python = orig_python
    assert.is_true(ok, err)
    assert.is_truthy(errors[1]:find("/nonexistent/bin/python3", 1, true))
  end)
end)

describe("health.check sessions", function()
  local session = require("ipynb-peek.session")

  it("lists every live notebook session", function()
    local lines, orig = {}, {}
    for _, kind in ipairs({ "start", "ok", "info", "warn", "error" }) do
      orig[kind] = vim.health[kind]
      vim.health[kind] = function(msg)
        table.insert(lines, kind .. " " .. msg)
      end
    end
    local function check()
      lines = {}
      health.check()
      return lines[#lines]
    end
    local orig_per_notebook, orig_port = session.per_notebook, plugin.config.port
    session._reset()
    session.per_notebook = true

    local ok, err = pcall(function()
      assert.are.equal("info no notebook session running", check())

      local buf = vim.api.nvim_create_buf(true, false)
      vim.api.nvim_buf_set_name(buf, vim.fn.tempname() .. "/a.ipynb")
      local sess = session.begin(buf)
      sess:activate()
      sess.server = { port = 8899 }
      sess.runtime.kernel = { name = "python3", running = true }
      plugin.config.port = 8899
      check()
      assert.are.same({
        "info a.ipynb: active, port 8899, kernel python3 idle",
        "info port = 8899: more notebooks take 8900, 8901, ...",
      }, vim.list_slice(lines, #lines - 1))
      vim.api.nvim_buf_delete(buf, { force = true })
    end)

    for kind, fn in pairs(orig) do
      vim.health[kind] = fn
    end
    session._reset()
    session.per_notebook, plugin.config.port = orig_per_notebook, orig_port
    assert.is_true(ok, err)
  end)
end)
