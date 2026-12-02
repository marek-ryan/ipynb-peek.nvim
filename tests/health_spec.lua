local plugin = require("ipynb-peek")
local health = require("ipynb-peek.health")

describe("health.check", function()
  local reports, saved, saved_python

  before_each(function()
    reports = {}
    saved = {}
    for _, level in ipairs({ "start", "ok", "info", "warn", "error" }) do
      saved[level] = vim.health[level]
      vim.health[level] = function(msg)
        table.insert(reports, { level = level, msg = msg })
      end
    end
    saved_python = plugin.config.python
  end)

  after_each(function()
    for level, fn in pairs(saved) do
      vim.health[level] = fn
    end
    plugin.config.python = saved_python
  end)

  it("reports a configured python that is missing and runs the other checks", function()
    plugin.config.python = "/nonexistent/bin/python3"
    local ok, err = pcall(health.check)
    assert.is_true(ok, err)
    local error_at
    for i, report in ipairs(reports) do
      if report.level == "error" and report.msg:find("/nonexistent/bin/python3", 1, true) then
        error_at = i
      end
    end
    assert.is_not_nil(error_at)
    assert.is_true(#reports > error_at)
  end)
end)
