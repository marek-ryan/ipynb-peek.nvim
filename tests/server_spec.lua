local server = require("ipynb-peek.server")

local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
local script = root .. "/python/server.py"

local function free_port()
  local tcp = vim.uv.new_tcp()
  tcp:bind("127.0.0.1", 0)
  local port = tcp:getsockname().port
  tcp:close()
  return port
end

describe("server.command", function()
  it("omits --port for a random port", function()
    assert.are.same({ "python3", "-u", "/s.py" }, server.command("python3", "/s.py", nil))
    assert.are.same({ "python3", "-u", "/s.py" }, server.command("python3", "/s.py", 0))
  end)

  it("passes a fixed port", function()
    assert.are.same(
      { "py", "-u", "/s.py", "--port", "8899" },
      server.command("py", "/s.py", 8899)
    )
  end)

  it("rejects ports outside 1-65535 and non-integers", function()
    for _, bad in ipairs({ -1, 65536, 80.5, "8899" }) do
      local cmd, err = server.command("py", "/s.py", bad)
      assert.is_nil(cmd)
      assert.is_truthy(err:find("invalid port", 1, true))
    end
  end)
end)

describe("server.start with a fixed port", function()
  after_each(function()
    server.stop()
  end)

  it("listens on the configured port", function()
    local port = free_port()
    local ready = false
    assert.is_true(server.start({
      server_script = script,
      port = port,
      on_ready = function()
        ready = true
      end,
    }))
    assert.is_true(vim.wait(10000, function()
      return ready
    end))
    assert.are.equal(port, server.port)
    assert.are.equal("http://127.0.0.1:" .. port .. "/?token=" .. server.token, server.url)
  end)

  it("reopens on the same port right after a stop", function()
    local port = free_port()
    local ready = 0
    local opts = {
      server_script = script,
      port = port,
      on_ready = function()
        ready = ready + 1
      end,
    }
    assert.is_true(server.start(opts))
    assert.is_true(vim.wait(10000, function()
      return ready == 1
    end))
    server.stop()
    assert.is_true(server.start(opts))
    assert.is_true(vim.wait(10000, function()
      return ready == 2 or server.error ~= nil
    end))
    assert.is_nil(server.error)
    assert.are.equal(port, server.port)
  end)

  it("reports a taken port as the startup error", function()
    local holder = vim.uv.new_tcp()
    holder:bind("127.0.0.1", 0)
    holder:listen(1, function() end)
    local port = holder:getsockname().port
    local exited = false
    assert.is_true(server.start({
      server_script = script,
      port = port,
      on_exit = function()
        exited = true
      end,
    }))
    local ok = vim.wait(10000, function()
      return exited
    end)
    holder:close()
    assert.is_true(ok)
    assert.is_truthy(server.error:find("port " .. port .. " is already in use", 1, true))
  end)

  it("refuses an invalid port without spawning", function()
    assert.is_false(server.start({ server_script = script, port = 70000 }))
    assert.is_truthy(server.error:find("invalid port", 1, true))
  end)
end)

describe("server.start with a Python that cannot run", function()
  it("returns false with the reason instead of throwing", function()
    local python = vim.fn.tempname()
    assert.is_false(server.start({ server_script = script, python = python }))
    assert.is_truthy(server.error:find("failed to start Python preview server", 1, true))
    assert.is_truthy(server.error:find(python, 1, true))
    assert.is_false(server.ready)
  end)
end)
