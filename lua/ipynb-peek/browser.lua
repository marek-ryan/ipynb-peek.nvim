--- Minimal browser launcher: no OS window-closing hacks, no Chromium/Firefox drivers.
local M = {}

--- Pure helper: returns the command list when `preference` is a custom command
--- table, or nil otherwise. Arguments containing "{url}" get the URL substituted
--- (e.g. `{ "chromium", "--app={url}" }`); without a placeholder the URL is
--- appended (e.g. `{ "surf" }`).
function M.command(url, preference)
  if type(preference) ~= "table" or #preference == 0 then
    return nil
  end
  local cmd, substituted = {}, false
  for _, arg in ipairs(preference) do
    local replaced, n = arg:gsub("{url}", function()
      return url
    end)
    cmd[#cmd + 1] = replaced
    substituted = substituted or n > 0
  end
  if not substituted then
    cmd[#cmd + 1] = url
  end
  return cmd
end

M.app_browsers = { "brave", "chromium", "google-chrome-stable", "google-chrome" }
M.app_profile = "ipynb-peek"

local app_job = nil

--- Returns `configured` when it is executable, else the first installed
--- Chromium-family browser from `M.app_browsers`, or nil.
function M.find_app_browser(configured)
  if type(configured) == "string" and configured ~= "" then
    return vim.fn.executable(configured) == 1 and configured or nil
  end
  for _, exe in ipairs(M.app_browsers) do
    if vim.fn.executable(exe) == 1 then
      return exe
    end
  end
  return nil
end

--- Pure helper: an app window (no tabs or URL bar) on a dedicated profile, so it
--- never merges into the everyday browser session. On Wayland the window class is
--- "<browser>-127.0.0.1__-<M.app_profile>"; `--class` only applies on X11.
function M.app_command(url, exe, data_dir)
  return {
    exe,
    "--user-data-dir=" .. data_dir,
    "--profile-directory=" .. M.app_profile,
    "--class=" .. M.app_profile,
    "--no-first-run",
    "--no-default-browser-check",
    "--app=" .. url,
  }
end

function M.app_running()
  return app_job ~= nil and vim.fn.jobwait({ app_job }, 0)[1] == -1
end

local function open_app(url, app_browser)
  if M.app_running() then
    vim.notify("[ipynb-peek] preview window already open", vim.log.levels.INFO)
    return
  end
  local exe = M.find_app_browser(app_browser)
  if not exe then
    vim.notify(
      '[ipynb-peek] browser = "app" needs one of: '
        .. table.concat(app_browser and { app_browser } or M.app_browsers, ", ")
        .. "; opening the default browser instead",
      vim.log.levels.WARN
    )
    vim.ui.open(url)
    return
  end
  local data_dir = vim.fn.stdpath("state") .. "/ipynb-peek/browser"
  vim.fn.mkdir(data_dir, "p")
  local job
  -- Not detached: the window closes with :IpynbPeekClose and with Neovim.
  job = vim.fn.jobstart(M.app_command(url, exe, data_dir), {
    on_exit = function()
      if app_job == job then
        app_job = nil
      end
    end,
  })
  if job <= 0 then
    vim.notify("[ipynb-peek] failed to start " .. exe, vim.log.levels.ERROR)
    return
  end
  app_job = job
end

--- Closes the app window opened by `browser = "app"`, if it is still running.
function M.close()
  if app_job then
    pcall(vim.fn.jobstop, app_job)
    app_job = nil
  end
end

--- Opens `url` according to `preference`:
---   - `false`: headless / SSH mode (notify URL only, do not launch a browser)
---   - `"app"`: Chromium-family app window, reused while it is open
---   - `table` (e.g. `{ "surf" }`): spawn detached process with `url` substituted
---     for "{url}" or appended
---   - `"default"` or `nil`: `vim.ui.open(url)`
--- `opts.app_browser` overrides the executable for `"app"`; `opts.copy_url` also
--- copies the URL over OSC 52 when `preference` is false.
function M.open(url, preference, opts)
  opts = opts or {}
  if preference == false then
    local copied = opts.copy_url
      and pcall(function()
        require("vim.ui.clipboard.osc52").copy("+")({ url }, "v")
      end)
    vim.notify(
      "[ipynb-peek] preview available at " .. url .. (copied and " (copied)" or ""),
      vim.log.levels.INFO
    )
    return
  end
  if preference == "app" then
    open_app(url, opts.app_browser)
    return
  end
  local cmd = M.command(url, preference)
  if cmd then
    vim.fn.jobstart(cmd, { detach = true })
    return
  end
  vim.ui.open(url)
end

return M
