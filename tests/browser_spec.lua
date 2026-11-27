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

  it("passes non-string arguments through as strings", function()
    assert.are.same({ "surf", "-z", "1.5", "http://h/" }, browser.command("http://h/", { "surf", "-z", 1.5 }))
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
  local spawned, job_opts, stopped, running, notified, in_use

  -- Simulates the launcher process exiting with `code`.
  local function exit_job(id, code)
    running[id] = false
    job_opts[id].on_exit(id, code, "exit")
  end

  before_each(function()
    spawned, job_opts, stopped, running, notified, in_use = {}, {}, {}, {}, {}, false
    orig.jobstart, orig.jobwait, orig.jobstop = vim.fn.jobstart, vim.fn.jobwait, vim.fn.jobstop
    orig.executable, orig.notify, orig.open = vim.fn.executable, vim.notify, vim.ui.open
    orig.profile_in_use = browser.profile_in_use
    vim.fn.jobstart = function(cmd, opts)
      table.insert(spawned, cmd)
      job_opts[#spawned] = opts
      running[#spawned] = true
      return #spawned
    end
    vim.fn.jobwait = function(ids)
      return { running[ids[1]] and -1 or 0 }
    end
    vim.fn.jobstop = function(id)
      table.insert(stopped, id)
      exit_job(id, 143)
    end
    vim.fn.executable = function(exe)
      return exe == "brave" and 1 or 0
    end
    vim.notify = function(msg, level)
      table.insert(notified, { msg = msg, level = level })
    end
    browser.profile_in_use = function()
      return in_use
    end
  end)

  after_each(function()
    browser.close()
    vim.fn.jobstart, vim.fn.jobwait, vim.fn.jobstop = orig.jobstart, orig.jobwait, orig.jobstop
    vim.fn.executable, vim.notify, vim.ui.open = orig.executable, orig.notify, orig.open
    browser.profile_in_use = orig.profile_in_use
  end)

  local function errors()
    return vim.tbl_filter(function(n)
      return n.level == vim.log.levels.ERROR
    end, notified)
  end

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

  it("gives every notebook slot its own window on its own profile dir", function()
    local other = "http://127.0.0.1:8900/?token=tok2"
    local base = vim.fn.stdpath("state") .. "/ipynb-peek/browser"
    assert.are.equal(base, browser.profile_dir())
    assert.are.equal(base, browser.profile_dir(1))
    assert.are.equal(base .. "-3", browser.profile_dir(3))

    browser.open(url, "app", nil, 1)
    browser.open(other, "app", nil, 2)
    assert.are.equal(2, #spawned)
    assert.are.equal("--user-data-dir=" .. base, spawned[1][2])
    assert.are.equal("--user-data-dir=" .. base .. "-2", spawned[2][2])
    assert.are.same({ spawned[1][3], spawned[1][4] }, { spawned[2][3], spawned[2][4] })
    assert.are.equal("--app=" .. other, spawned[2][#spawned[2]])
    assert.is_true(browser.app_running(1))
    assert.is_true(browser.app_running(2))

    browser.open(other, "app", nil, 2)
    assert.are.equal(2, #spawned)
    assert.is_truthy(notified[#notified].msg:find("already open", 1, true))

    browser.close(1)
    assert.are.same({ 1 }, stopped)
    assert.is_false(browser.app_running(1))
    assert.is_true(browser.app_running(2))
    assert.are.equal(0, #errors())

    browser.open(url, "app", nil, 1)
    assert.are.equal(3, #spawned)
    browser.close()
    assert.are.same({ 1, 2, 3 }, vim.fn.sort(stopped))
  end)

  it("checks the handoff to another Neovim and the fallback per slot", function()
    in_use = true
    browser.open(url, "app", nil, 1)
    exit_job(1, 0)
    browser.open(url, "app", nil, 2)
    assert.are.equal(2, #spawned)
    browser.open(url, "app", nil, 1)
    assert.are.equal(2, #spawned)
    assert.is_truthy(notified[#notified].msg:find("another Neovim's browser", 1, true))

    vim.fn.executable = function()
      return 0
    end
    local opened = {}
    vim.ui.open = function(u)
      table.insert(opened, u)
    end
    browser.close()
    browser.open(url, "app", nil, 1)
    browser.open(url, "app", nil, 2)
    browser.open(url, "app", nil, 1)
    assert.are.same({ url, url }, opened)
    browser.close(1)
    browser.open(url, "app", nil, 1)
    browser.open(url, "app", nil, 2)
    assert.are.same({ url, url, url }, opened)
  end)

  it("reports a browser that exits with an error, with the URL", function()
    browser.open(url, "app")
    job_opts[1].on_stderr(1, { "[1:2:ERROR:ozone_platform_x11.cc(250)] Missing X server or $DISPLAY", "" })
    exit_job(1, 1)
    local errs = errors()
    assert.are.equal(1, #errs)
    assert.is_truthy(errs[1].msg:find("brave exited (code 1)", 1, true))
    assert.is_truthy(errs[1].msg:find("Missing X server", 1, true))
    assert.is_truthy(errs[1].msg:find("preview at " .. url, 1, true))
    assert.is_false(browser.app_running())
  end)

  it("stays quiet when the window is closed or stopped", function()
    browser.open(url, "app")
    exit_job(1, 0)
    browser.open(url, "app")
    browser.close()
    assert.are.same({ 2 }, stopped)
    assert.are.equal(0, #errors())
  end)

  it("does not relaunch into a browser another Neovim owns", function()
    in_use = true
    browser.open(url, "app")
    exit_job(1, 0)
    browser.open(url, "app")
    assert.are.equal(1, #spawned)
    assert.is_truthy(notified[#notified].msg:find("another Neovim's browser", 1, true))

    in_use = false
    browser.open(url, "app")
    assert.are.equal(2, #spawned)
  end)

  it("falls back to vim.ui.open once when no app browser is installed", function()
    vim.fn.executable = function()
      return 0
    end
    local opened = {}
    vim.ui.open = function(u)
      table.insert(opened, u)
    end
    browser.open(url, "app")
    browser.open(url, "app")
    assert.are.equal(0, #spawned)
    assert.are.same({ url }, opened)
    local warns = vim.tbl_filter(function(n)
      return n.level == vim.log.levels.WARN
    end, notified)
    assert.are.equal(1, #warns)
    assert.is_truthy(warns[1].msg:find("needs one of: brave", 1, true))

    browser.close()
    browser.open(url, "app", { app_browser = "/opt/missing/chrome" })
    assert.are.equal(2, #opened)
    assert.is_truthy(notified[#notified].msg:find("app_browser /opt/missing/chrome is not executable", 1, true))
  end)
end)

describe("browser.profile_in_use", function()
  local dir

  before_each(function()
    dir = vim.fn.tempname()
    vim.fn.mkdir(dir, "p")
  end)

  after_each(function()
    vim.fn.delete(dir, "rf")
  end)

  local function lock(target)
    assert(vim.uv.fs_symlink(target, dir .. "/SingletonLock"))
  end

  it("is false without a lock", function()
    assert.is_false(browser.profile_in_use(dir))
  end)

  it("is true while the locking process on this host is alive", function()
    lock(vim.uv.os_gethostname() .. "-" .. vim.fn.getpid())
    assert.is_true(browser.profile_in_use(dir))
  end)

  it("ignores stale and foreign-host locks", function()
    local job = vim.fn.jobstart({ "true" })
    local dead = vim.fn.jobpid(job)
    vim.fn.jobwait({ job }, 2000)
    lock(vim.uv.os_gethostname() .. "-" .. dead)
    assert.is_false(browser.profile_in_use(dir))
    vim.fn.delete(dir .. "/SingletonLock")
    lock("some-other-host-" .. vim.fn.getpid())
    assert.is_false(browser.profile_in_use(dir))
  end)
end)
