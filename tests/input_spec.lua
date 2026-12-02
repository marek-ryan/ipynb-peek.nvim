local last_start_opts = nil
local requests = {}

local server_stub = {
  port = 1,
  ready = true,
  url = "http://127.0.0.1:1/?token=t",
  start = function(self, opts)
    last_start_opts = opts
    self.opts = opts
    return true
  end,
  stop = function() end,
  send = function(_, cmd, fields, cb)
    table.insert(requests, { cmd = cmd, fields = fields, cb = cb })
  end,
}
server_stub.new = function()
  return setmetatable({}, { __index = server_stub })
end
package.loaded["ipynb-peek.server"] = server_stub
package.loaded["ipynb-peek.browser"] = { open = function() end, close = function() end }
local client_stub = {
  request = function(_, cmd, fields, cb)
    table.insert(requests, { cmd = cmd, fields = fields, cb = cb })
  end,
  debounce = function(_, _, _, callback)
    callback()
  end,
  throttle = function(_, _, _, callback)
    callback()
  end,
  debounced_request = function() end,
  cancel_key = function() end,
  cancel_all = function() end,
}
client_stub.new = function(srv)
  return setmetatable({ server = srv }, { __index = client_stub })
end
package.loaded["ipynb-peek.client"] = client_stub

local M = require("ipynb-peek")

local function answers()
  local sent = {}
  for _, req in ipairs(requests) do
    if req.cmd == "input" then
      table.insert(sent, req.fields)
    end
  end
  return sent
end

describe("kernel input requests", function()
  local orig_input, orig_secret
  local prompts

  before_each(function()
    M.close_all()
    requests = {}
    prompts = {}
    orig_input, orig_secret = vim.ui.input, vim.fn.inputsecret
    vim.ui.input = function(opts, on_confirm)
      table.insert(prompts, { prompt = opts.prompt, answer = on_confirm })
    end
    local bufnr = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_lines(bufnr, 0, -1, false, { "# %%", "name = input('name? ')" })
    vim.api.nvim_buf_set_name(bufnr, vim.fn.tempname() .. ".ipynb")
    vim.api.nvim_set_current_buf(bufnr)
    M.open()
    last_start_opts.on_ready()
  end)

  after_each(function()
    vim.ui.input, vim.fn.inputsecret = orig_input, orig_secret
    M.close_all()
  end)

  it("asks in Neovim and sends the answer for that request", function()
    last_start_opts.on_event({ type = "input_request", request = "r1", prompt = "name? ", password = false })
    assert.are.equal(1, #prompts)
    assert.are.equal("name? ", prompts[1].prompt)
    prompts[1].answer("Ada")
    assert.are.same({ { value = "Ada", request = "r1" } }, answers())
  end)

  it("answers an empty string when the prompt is canceled", function()
    last_start_opts.on_event({ type = "input_request", request = "r1", prompt = "name? ", password = false })
    prompts[1].answer(nil)
    assert.are.same({ { value = "", request = "r1" } }, answers())
  end)

  it("reads a password with a hidden prompt", function()
    local asked
    vim.fn.inputsecret = function(prompt)
      asked = prompt
      return "hunter2"
    end
    last_start_opts.on_event({ type = "input_request", request = "r1", prompt = "pw? ", password = true })
    assert.are.equal("pw? ", asked)
    assert.are.equal(0, #prompts)
    assert.are.same({ { value = "hunter2", request = "r1" } }, answers())
  end)

  it("drops its answer once the preview answered, then asks the next request", function()
    last_start_opts.on_event({ type = "input_request", request = "r1", prompt = "name? ", password = false })
    last_start_opts.on_event({ type = "input_done", request = "r1" })
    last_start_opts.on_event({ type = "input_request", request = "r2", prompt = "age? ", password = false })
    assert.are.equal(1, #prompts)
    prompts[1].answer("too late")
    assert.are.same({}, answers())
    assert.are.equal(2, #prompts)
    assert.are.equal("age? ", prompts[2].prompt)
    prompts[2].answer("36")
    assert.are.same({ { value = "36", request = "r2" } }, answers())
  end)

  it("says so when an answer comes after the request was answered elsewhere", function()
    local orig_notify, notified = vim.notify, {}
    vim.notify = function(msg)
      table.insert(notified, msg)
    end
    last_start_opts.on_event({ type = "input_request", request = "r1", prompt = "name? ", password = false })
    last_start_opts.on_event({ type = "input_done", request = "r1" })
    prompts[1].answer("late")
    vim.notify = orig_notify
    assert.are.same({}, answers())
    assert.are.equal(1, #notified)
    assert.is_truthy(notified[1]:find("answered elsewhere", 1, true))
  end)
end)
