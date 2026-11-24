local browser = require("ipynb-peek.browser")

describe("browser.command", function()
  it("appends url to a custom browser command table without mutating input", function()
    local pref = { "surf", "-z", "1.2" }
    local cmd = browser.command("http://127.0.0.1:9999/?token=abc", pref)
    assert.are.same({ "surf", "-z", "1.2", "http://127.0.0.1:9999/?token=abc" }, cmd)
    assert.are.same({ "surf", "-z", "1.2" }, pref)
  end)

  it("substitutes {url} in place instead of appending", function()
    local url = "http://127.0.0.1:9999/?token=a%2Fb"
    local pref = { "chromium", "--app={url}", "--new-window" }
    assert.are.same(
      { "chromium", "--app=" .. url, "--new-window" },
      browser.command(url, pref)
    )
    assert.are.same({ "chromium", "--app={url}", "--new-window" }, pref)
  end)

  it("substitutes every placeholder occurrence", function()
    assert.are.same(
      { "open-with", "{x}", "u=http://h/", "http://h/" },
      browser.command("http://h/", { "open-with", "{x}", "u={url}", "{url}" })
    )
  end)

  it("returns nil for default or false preference", function()
    assert.is_nil(browser.command("http://127.0.0.1:1/", "default"))
    assert.is_nil(browser.command("http://127.0.0.1:1/", false))
    assert.is_nil(browser.command("http://127.0.0.1:1/", nil))
  end)
end)

describe("browser.open", function()
  it("notifies the URL and does not call vim.ui.open when browser = false", function()
    local notified = {}
    local opened = false
    local orig_notify = vim.notify
    local orig_open = vim.ui.open
    vim.notify = function(msg)
      table.insert(notified, msg)
    end
    vim.ui.open = function()
      opened = true
    end

    browser.open("http://127.0.0.1:1234/?token=tok", false)

    vim.notify = orig_notify
    vim.ui.open = orig_open

    assert.is_false(opened)
    assert.are.equal(1, #notified)
    assert.is_truthy(notified[1]:find("http://127.0.0.1:1234/?token=tok", 1, true))
  end)

  it("copies the URL over OSC 52 only when copy_url is set", function()
    local copied = {}
    local orig_notify = vim.notify
    local orig_osc52 = package.loaded["vim.ui.clipboard.osc52"]
    package.loaded["vim.ui.clipboard.osc52"] = {
      copy = function(reg)
        return function(lines)
          table.insert(copied, { reg, lines[1] })
        end
      end,
    }
    local notified
    vim.notify = function(msg)
      notified = msg
    end

    browser.open("http://127.0.0.1:1/?token=a", false)
    browser.open("http://127.0.0.1:1/?token=b", false, { copy_url = true })

    vim.notify = orig_notify
    package.loaded["vim.ui.clipboard.osc52"] = orig_osc52

    assert.are.same({ { "+", "http://127.0.0.1:1/?token=b" } }, copied)
    assert.is_truthy(notified:find("(copied)", 1, true))
  end)

  it("uses vim.ui.open when browser = 'default'", function()
    local opened_url = nil
    local orig_open = vim.ui.open
    vim.ui.open = function(url)
      opened_url = url
    end

    browser.open("http://127.0.0.1:1234/?token=tok", "default")
    vim.ui.open = orig_open

    assert.are.equal("http://127.0.0.1:1234/?token=tok", opened_url)
  end)
end)

describe("browser app window", function()
  local url = "http://127.0.0.1:8899/?token=tok"
  local orig = {}
  local spawned, stopped, running

  before_each(function()
    spawned, stopped, running = {}, {}, {}
    orig.jobstart, orig.jobwait, orig.jobstop = vim.fn.jobstart, vim.fn.jobwait, vim.fn.jobstop
    orig.executable, orig.notify, orig.open = vim.fn.executable, vim.notify, vim.ui.open
    vim.fn.jobstart = function(cmd)
      table.insert(spawned, cmd)
      running[#spawned] = true
      return #spawned
    end
    vim.fn.jobwait = function(ids)
      return { running[ids[1]] and -1 or 0 }
    end
    vim.fn.jobstop = function(id)
      table.insert(stopped, id)
      running[id] = false
    end
    vim.notify = function() end
  end)

  after_each(function()
    browser.close()
    vim.fn.jobstart, vim.fn.jobwait, vim.fn.jobstop = orig.jobstart, orig.jobwait, orig.jobstop
    vim.fn.executable, vim.notify, vim.ui.open = orig.executable, orig.notify, orig.open
  end)

  it("builds an --app command on a dedicated profile", function()
    assert.are.same({
      "chromium",
      "--user-data-dir=/state/browser",
      "--profile-directory=ipynb-peek",
      "--class=ipynb-peek",
      "--no-first-run",
      "--no-default-browser-check",
      "--app=" .. url,
    }, browser.app_command(url, "chromium", "/state/browser"))
  end)

  it("picks the first installed Chromium-family browser unless one is configured", function()
    vim.fn.executable = function(exe)
      return (exe == "chromium" or exe == "/opt/x/chrome") and 1 or 0
    end
    assert.are.equal("chromium", browser.find_app_browser(nil))
    assert.are.equal("/opt/x/chrome", browser.find_app_browser("/opt/x/chrome"))
    assert.is_nil(browser.find_app_browser("missing"))
  end)

  it("spawns one window, reuses it while open and closes it", function()
    vim.fn.executable = function(exe)
      return exe == "brave" and 1 or 0
    end
    browser.open(url, "app")
    assert.are.equal(1, #spawned)
    assert.are.equal("brave", spawned[1][1])
    assert.are.equal("--app=" .. url, spawned[1][#spawned[1]])
    local data_dir = vim.fn.stdpath("state") .. "/ipynb-peek/browser"
    assert.are.equal("--user-data-dir=" .. data_dir, spawned[1][2])
    assert.is_true(browser.app_running())

    browser.open(url, "app")
    assert.are.equal(1, #spawned)

    browser.close()
    assert.are.same({ 1 }, stopped)
    assert.is_false(browser.app_running())

    browser.open(url, "app")
    assert.are.equal(2, #spawned)
  end)

  it("falls back to vim.ui.open when no app browser is installed", function()
    vim.fn.executable = function()
      return 0
    end
    local opened
    vim.ui.open = function(u)
      opened = u
    end
    browser.open(url, "app")
    assert.are.equal(0, #spawned)
    assert.are.equal(url, opened)
  end)
end)
