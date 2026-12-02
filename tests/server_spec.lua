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
  local srv

  before_each(function()
    srv = server.new()
  end)

  after_each(function()
    srv:stop()
  end)

  it("listens on the configured port", function()
    local port = free_port()
    local ready = false
    assert.is_true(srv:start({
      server_script = script,
      port = port,
      on_ready = function()
        ready = true
      end,
    }))
    assert.is_true(vim.wait(10000, function()
      return ready
    end))
    assert.are.equal(port, srv.port)
    assert.are.equal("http://127.0.0.1:" .. port .. "/?token=" .. srv.token, srv.url)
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
    assert.is_true(srv:start(opts))
    assert.is_true(vim.wait(10000, function()
      return ready == 1
    end))
    srv:stop()
    assert.is_true(srv:start(opts))
    assert.is_true(vim.wait(10000, function()
      return ready == 2 or srv.error ~= nil
    end))
    assert.is_nil(srv.error)
    assert.are.equal(port, srv.port)
  end)

  it("reports a taken port as the startup error", function()
    local holder = vim.uv.new_tcp()
    holder:bind("127.0.0.1", 0)
    holder:listen(1, function() end)
    local port = holder:getsockname().port
    local exited = false
    assert.is_true(srv:start({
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
    assert.is_truthy(srv.error:find("port " .. port .. " is already in use", 1, true))
  end)

  it("refuses an invalid port without spawning", function()
    assert.is_false(srv:start({ server_script = script, port = 70000 }))
    assert.is_truthy(srv.error:find("invalid port", 1, true))
  end)
end)

describe("server pending replies", function()
  it("are dropped on a stop and failed when the server exits", function()
    local srv = server.new()
    local replies = {}
    local function record(decoded)
      table.insert(replies, decoded)
    end
    srv.pending[1] = record
    srv:stop()
    vim.wait(100)
    assert.are.same({}, replies)

    assert.is_true(srv:start({ server_script = script, python = vim.fn.exepath("false") }))
    srv.pending[1] = record
    assert.is_true(vim.wait(5000, function()
      return #replies > 0
    end))
    assert.are.same({ ok = false, error = "preview server exited" }, replies[1])
  end)
end)

describe("server.start with a Python that cannot run", function()
  it("returns false with the reason instead of throwing", function()
    local srv = server.new()
    local python = vim.fn.tempname()
    assert.is_false(srv:start({ server_script = script, python = python }))
    assert.is_truthy(srv.error:find("failed to start Python preview server", 1, true))
    assert.is_truthy(srv.error:find(python, 1, true))
    assert.is_false(srv.ready)
  end)
end)

describe("server stderr", function()
  it("shows every line but the kernel's routine log lines", function()
    local fake = vim.fn.tempname() .. ".py"
    vim.fn.writefile({
      "import sys, time",
      "sys.stderr.write('[IPKernelApp] WARNING | Kernel is running over TCP without encryption. All')",
      "sys.stderr.flush(); time.sleep(0.2)",
      "sys.stderr.write(' communication is sent in plain text\\n')",
      "sys.stderr.write('[IPKernelApp] ERROR | KeyboardInterrupt caught in kernel.\\n')",
      "sys.stderr.write('something broke')",
    }, fake)
    local shown = {}
    local orig_notify = vim.notify
    vim.notify = function(msg)
      table.insert(shown, msg)
    end
    local srv = server.new()
    assert.is_true(srv:start({ server_script = fake, python = vim.fn.exepath("python3") }))
    vim.wait(5000, function()
      return srv.job == nil and #shown > 0
    end)
    vim.notify = orig_notify
    assert.are.same({ "[ipynb-peek] something broke" }, shown)
  end)
end)
