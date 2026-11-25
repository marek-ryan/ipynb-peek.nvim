--- Cell outputs drawn under their code cells as virtual lines: text, markdown,
--- errors, and one-line stand-ins for images and HTML. The outputs come from
--- the notebook state ipynb.lua keeps; buffer text and the saved file are
--- untouched.
local cells = require("ipynb-peek.cells")
local uv = vim.uv or vim.loop

local M = {}

local ns = vim.api.nvim_create_namespace("ipynb-peek-output")
local GUTTER = "│ "
local GUTTER_WIDTH = 2
local MIN_WIDTH = 20
local FALLBACK_WIDTH = 80
local REDRAW_DELAY_MS = 40
local UTF8_CHAR = "[%z\1-\127\194-\244][\128-\191]*"
local IMAGE_ORDER = { "image/png", "image/jpeg", "image/gif", "image/webp", "image/svg+xml" }

local HL = {
  text = "IpynbPeekOutput",
  gutter = "IpynbPeekOutputGutter",
  stderr = "IpynbPeekOutputStderr",
  error = "IpynbPeekOutputError",
  heading = "IpynbPeekOutputHeading",
  code = "IpynbPeekOutputCode",
  placeholder = "IpynbPeekOutputPlaceholder",
  more = "IpynbPeekOutputMore",
}

local HL_LINKS = {
  [HL.text] = "Normal",
  [HL.gutter] = "NonText",
  [HL.stderr] = "DiagnosticWarn",
  [HL.error] = "DiagnosticError",
  [HL.heading] = "Title",
  [HL.code] = "Special",
  [HL.placeholder] = "Comment",
  [HL.more] = "Comment",
}

local opts = { enable = false, max_lines = 12 }
local open_hint = ":IpynbPeekOutputOpen"
local buffers = {}
local next_id = 0
local group = nil

local function join(value)
  if type(value) == "string" then
    return value
  end
  local parts = {}
  for _, item in ipairs(type(value) == "table" and value or {}) do
    if type(item) == "string" then
      parts[#parts + 1] = item
    end
  end
  return table.concat(parts)
end

local function strip_ansi(text)
  if not text:find("\27", 1, true) then
    return text
  end
  return (
    text
      :gsub("\27%][^\7\27]*\7", "")
      :gsub("\27%][^\7\27]*\27\\", "")
      :gsub("\27%[[0-?]*[ -/]*[@-~]", "")
      :gsub("\27[@-_]?", "")
  )
end

--- Replays carriage returns, backspaces and tabs on one line the way a
--- terminal would, so a progress bar shows only its last state.
local function settle(line)
  if line:find("[\r\b\t]") then
    local screen, col, last = {}, 0, 0
    for ch in line:gmatch(UTF8_CHAR) do
      if ch == "\r" then
        col = 0
      elseif ch == "\b" then
        col = math.max(0, col - 1)
      elseif ch == "\t" then
        col = col + 8 - col % 8
      else
        col = col + 1
        screen[col] = ch
      end
      last = math.max(last, col)
    end
    for i = 1, last do
      screen[i] = screen[i] or " "
    end
    line = table.concat(screen, "", 1, last)
  end
  if line:find("[%z\1-\31\127]") then
    line = line:gsub("[%z\1-\31\127]", "")
  end
  return (line:gsub("%s+$", ""))
end

local function add_text(out, text, hl)
  if text == "" then
    return
  end
  text = strip_ansi(text)
  local plain = not text:find("[%z\1-\9\11-\31\127]")
  if text:sub(-1) == "\n" then
    text = text:sub(1, -2)
  end
  for line in (text .. "\n"):gmatch("(.-)\n") do
    if not plain then
      line = settle(line)
    elseif line:find("%s$") then
      line = line:gsub("%s+$", "")
    end
    out[#out + 1] = { line, hl }
  end
end

--- Markdown as text, with heading lines and fenced code picked out.
local function add_markdown(out, text)
  local first = #out + 1
  add_text(out, text, HL.text)
  local fence = nil
  for i = first, #out do
    local line = out[i][1]
    local mark = line:match("^ ? ? ?(```+)") or line:match("^ ? ? ?(~~~+)")
    if fence then
      out[i][2] = HL.code
      if mark and mark:sub(1, 1) == fence:sub(1, 1) and #mark >= #fence and not line:find("[^`~ ]") then
        fence = nil
      end
    elseif mark then
      fence = mark
      out[i][2] = HL.code
    else
      local hashes = line:match("^ ? ? ?(#+) ") or line:match("^ ? ? ?(#+)$")
      if hashes and #hashes <= 6 then
        out[i][2] = HL.heading
      end
    end
  end
end

local function head(value, n)
  if type(value) == "table" then
    local parts, len = {}, 0
    for _, item in ipairs(value) do
      if len >= n or type(item) ~= "string" then
        break
      end
      parts[#parts + 1] = item
      len = len + #item
    end
    value = table.concat(parts)
  end
  return type(value) == "string" and value:sub(1, n) or ""
end

--- Pixel size from a base64 PNG, decoding only the signature and IHDR chunk.
local function png_size(data)
  local b64 = head(data, 64):gsub("%s", ""):sub(1, 32)
  if #b64 < 32 then
    return nil
  end
  local ok, bytes = pcall(vim.base64.decode, b64)
  if not ok or #bytes < 24 or bytes:sub(1, 8) ~= "\137PNG\r\n\26\n" or bytes:sub(13, 16) ~= "IHDR" then
    return nil
  end
  local function u32(at)
    local a, b, c, d = bytes:byte(at, at + 3)
    return ((a * 256 + b) * 256 + c) * 256 + d
  end
  return u32(17), u32(21)
end

--- Lines that stand in for an image output, as { text, hl_group } pairs. An
--- inline image backend replaces this function.
function M.image_lines(mime, data)
  local label = mime
  if mime == "image/png" then
    local width, height = png_size(data)
    if width then
      label = string.format("%s %dx%d", mime, width, height)
    end
  end
  return { { "[" .. label .. ": open the preview]", HL.placeholder } }
end

-- IPython's HTML, Javascript and similar objects carry only Python's default
-- repr as text/plain, which says less than the placeholder for their type.
local function is_default_repr(value)
  local text = join(value)
  return text:match("^<[%w_.]+ object>$") ~= nil or text:match("^<[%w_.]+ object at 0x%x+>$") ~= nil
end

local function pick(data)
  if data["text/markdown"] ~= nil then
    return "text/markdown"
  end
  for _, mime in ipairs(IMAGE_ORDER) do
    if data[mime] ~= nil then
      return mime
    end
  end
  local mimes = vim.tbl_keys(data)
  table.sort(mimes)
  for _, mime in ipairs(mimes) do
    if vim.startswith(mime, "image/") then
      return mime
    end
  end
  local plain = data["text/plain"]
  if plain ~= nil and (#mimes == 1 or not is_default_repr(plain)) then
    return "text/plain"
  end
  if data["text/html"] ~= nil then
    return "text/html"
  end
  for _, mime in ipairs(mimes) do
    if mime ~= "text/plain" then
      return mime
    end
  end
end

--- nbformat outputs as display parts, one per output with something to show:
--- { lines = { { text, hl_group }, ... }, kind = "error" | "markdown" | nil }.
function M.format_outputs(outputs)
  local parts = {}
  for _, output in ipairs(type(outputs) == "table" and outputs or {}) do
    local lines, kind = {}, nil
    local otype = type(output) == "table" and output.output_type or nil
    if otype == "stream" then
      add_text(lines, join(output.text), output.name == "stderr" and HL.stderr or HL.text)
    elseif otype == "error" then
      kind = "error"
      local ename, evalue = join(output.ename), join(output.evalue)
      add_text(lines, evalue ~= "" and ename .. ": " .. evalue or ename, HL.error)
      local traceback = output.traceback
      if type(traceback) == "table" then
        local frames = {}
        for _, frame in ipairs(traceback) do
          frames[#frames + 1] = join(frame)
        end
        traceback = table.concat(frames, "\n")
      end
      add_text(lines, join(traceback), HL.error)
    elseif (otype == "execute_result" or otype == "display_data") and type(output.data) == "table" then
      local mime = pick(output.data)
      if mime == "text/markdown" then
        kind = "markdown"
        add_markdown(lines, join(output.data[mime]))
      elseif mime and vim.startswith(mime, "image/") then
        vim.list_extend(lines, M.image_lines(mime, output.data[mime]))
      elseif mime == "text/plain" then
        add_text(lines, join(output.data[mime]), HL.text)
      elseif mime then
        local label = mime == "text/html" and "html" or mime
        lines[1] = { "[" .. label .. " output: open the preview]", HL.placeholder }
      end
    end
    if #lines > 0 then
      parts[#parts + 1] = { lines = lines, kind = kind }
    end
  end
  return parts
end

local function strwidth(text)
  return text:find("[\128-\255]") and vim.api.nvim_strwidth(text) or #text
end

--- Splits {text} into rows of at most {width} cells, breaking at the last
--- space that fits and inside words only when one is longer than a row.
function M.wrap(text, width)
  if strwidth(text) <= width then
    return { text }
  end
  local chars, widths = {}, {}
  local ascii = not text:find("[\128-\255]")
  for ch in text:gmatch(UTF8_CHAR) do
    chars[#chars + 1] = ch
    widths[#widths + 1] = ascii and 1 or vim.api.nvim_strwidth(ch)
  end
  local rows, first, n = {}, 1, #chars
  while first <= n do
    local used, last, space, seen_text = 0, first - 1, nil, false
    while last < n and used + widths[last + 1] <= width do
      last = last + 1
      used = used + widths[last]
      if chars[last] ~= " " then
        seen_text = true
      elseif seen_text then
        space = last
      end
    end
    local stop = last
    if last < first then
      stop = first
    elseif last < n and chars[last + 1] ~= " " and space then
      stop = space - 1
    end
    rows[#rows + 1] = (table.concat(chars, "", first, stop):gsub("%s+$", ""))
    first = stop + 1
    while first <= n and chars[first] == " " do
      first = first + 1
    end
  end
  return rows
end

local function chunks(row)
  if row[1] == "" then
    return { { GUTTER, HL.gutter } }
  end
  return { { GUTTER, HL.gutter }, { row[1], row[2] } }
end

--- virt_lines for {parts} wrapped to {width}. Past {max_lines} rows the block
--- keeps the first rows, or an error's last ones (where the error itself is),
--- and ends in a "... N more lines" row that names {hint}.
function M.virt_lines(parts, width, max_lines, hint)
  local wrapped, total, error_total = {}, 0, 0
  for i, part in ipairs(parts) do
    local rows = {}
    for _, line in ipairs(part.lines) do
      for _, text in ipairs(M.wrap(line[1], width)) do
        rows[#rows + 1] = { text, line[2] }
      end
    end
    wrapped[i] = rows
    total = total + #rows
    if part.kind == "error" then
      error_total = error_total + #rows
    end
  end
  if total == 0 then
    return nil
  end

  local take = {}
  if total <= max_lines then
    for i, rows in ipairs(wrapped) do
      take[i] = #rows
    end
  else
    local budget = max_lines - 1
    local other_total = total - error_total
    local other_left = math.min(other_total, math.max(budget - error_total, math.floor(budget / 2)))
    local error_left = math.min(error_total, budget - other_left)
    for i, part in ipairs(parts) do
      if part.kind ~= "error" then
        take[i] = math.min(#wrapped[i], other_left)
        other_left = other_left - take[i]
      end
    end
    for i = #parts, 1, -1 do
      if parts[i].kind == "error" then
        take[i] = math.min(#wrapped[i], error_left)
        error_left = error_left - take[i]
      end
    end
  end

  local virt = {}
  for i, rows in ipairs(wrapped) do
    local from = parts[i].kind == "error" and #rows - take[i] + 1 or 1
    for r = from, from + take[i] - 1 do
      virt[#virt + 1] = chunks(rows[r])
    end
  end
  local hidden = total - #virt
  if hidden > 0 then
    local more = string.format("... %d more %s: %s", hidden, hidden == 1 and "line" or "lines", hint)
    virt[#virt + 1] = { { GUTTER, HL.gutter }, { more, HL.more } }
  end
  return virt
end

local function line_cap()
  local n = tonumber(opts.max_lines) or 12
  return math.max(1, math.floor(n))
end

local function set_highlights()
  for name, link in pairs(HL_LINKS) do
    vim.api.nvim_set_hl(0, name, { link = link, default = true })
  end
end

--- Text width of the current window if it shows {bufnr}, else of the first
--- window that does; virtual lines are shared by every window on the buffer.
local function text_width(bufnr, fallback)
  local win = vim.api.nvim_get_current_win()
  if vim.api.nvim_win_get_buf(win) ~= bufnr then
    win = vim.fn.bufwinid(bufnr)
  end
  if win == -1 then
    return fallback or FALLBACK_WIDTH
  end
  local info = vim.fn.getwininfo(win)[1]
  return math.max(MIN_WIDTH, info.width - info.textoff - GUTTER_WIDTH)
end

local function new_entry(nb_cell, id)
  if not id then
    next_id = next_id + 1
    id = next_id
  end
  return {
    id = id,
    cell_type = nb_cell.cell_type or "code",
    source = join(nb_cell.source),
    parts = M.format_outputs(nb_cell.outputs),
  }
end

--- Parsed cells of {bufnr} and, for each, the entry of {list} that a save
--- would take its outputs from.
local function match(bufnr, list)
  local parsed, lines = cells.snapshot(bufnr)
  local sources = {}
  for i, cell in ipairs(parsed) do
    sources[i] = cells.display_source_from_lines(lines, cell)
  end
  return parsed, lines, require("ipynb-peek.ipynb").match_cells(parsed, sources, list), sources
end

--- End of the cell's last non-blank line, or of its marker when the body is
--- blank. The mark keeps left gravity there, so typing at the end of the cell
--- leaves it in place until the redraw.
local function anchor(lines, cell)
  for row = cell.end_line, cell.start_line + 1, -1 do
    if lines[row]:find("%S") then
      return row - 1, #lines[row]
    end
  end
  return cell.start_line - 1, #lines[cell.start_line]
end

local function draw(bufnr)
  local state = buffers[bufnr]
  if not (state and state.cells and vim.api.nvim_buf_is_loaded(bufnr)) then
    return
  end
  local width = text_width(bufnr, state.width)
  state.width = width
  local parsed, lines, matched = match(bufnr, state.cells)
  local live = {}
  for i, cell in ipairs(parsed) do
    local entry = matched[i]
    if entry and cell.cell_type == "code" and #entry.parts > 0 then
      if entry.width ~= width then
        entry.virt = M.virt_lines(entry.parts, width, line_cap(), open_hint)
        entry.width = width
        entry.dirty = true
      end
      local row, col = anchor(lines, cell)
      local at = vim.api.nvim_buf_get_extmark_by_id(bufnr, ns, entry.id, {})
      if entry.dirty or at[1] ~= row or at[2] ~= col then
        vim.api.nvim_buf_set_extmark(bufnr, ns, row, col, {
          id = entry.id,
          virt_lines = entry.virt,
          right_gravity = false,
        })
        entry.dirty = false
      end
      live[entry.id] = true
    end
  end
  for _, mark in ipairs(vim.api.nvim_buf_get_extmarks(bufnr, ns, 0, -1, {})) do
    if not live[mark[1]] then
      vim.api.nvim_buf_del_extmark(bufnr, ns, mark[1])
    end
  end
end

local function schedule(bufnr)
  local state = buffers[bufnr]
  if not (state and state.cells) then
    return
  end
  state.timer = state.timer or uv.new_timer()
  state.timer:stop()
  state.timer:start(
    REDRAW_DELAY_MS,
    0,
    vim.schedule_wrap(function()
      draw(bufnr)
    end)
  )
end

local function stop_timer(state)
  if state.timer and not state.timer:is_closing() then
    state.timer:stop()
    state.timer:close()
  end
  state.timer = nil
end

local function init()
  if group then
    return
  end
  group = vim.api.nvim_create_augroup("IpynbPeekOutput", { clear = true })
  set_highlights()
  vim.api.nvim_create_autocmd("ColorScheme", { group = group, callback = set_highlights })
  vim.api.nvim_create_autocmd("WinResized", {
    group = group,
    callback = function()
      for _, win in ipairs(vim.v.event.windows or {}) do
        if vim.api.nvim_win_is_valid(win) then
          schedule(vim.api.nvim_win_get_buf(win))
        end
      end
    end,
  })
  vim.api.nvim_create_autocmd("VimResized", {
    group = group,
    callback = function()
      for bufnr in pairs(buffers) do
        schedule(bufnr)
      end
    end,
  })
  vim.api.nvim_create_autocmd("BufWipeout", {
    group = group,
    callback = function(args)
      local state = buffers[args.buf]
      if state then
        stop_timer(state)
        buffers[args.buf] = nil
      end
    end,
  })
end

local function enable(bufnr, nb_cells)
  init()
  local state = buffers[bufnr] or {}
  buffers[bufnr] = state
  state.enabled = true
  state.cells = {}
  for i, nb_cell in ipairs(type(nb_cells) == "table" and nb_cells or {}) do
    state.cells[i] = new_entry(nb_cell)
  end
  vim.api.nvim_buf_clear_namespace(bufnr, ns, 0, -1)
  vim.api.nvim_clear_autocmds({ group = group, buffer = bufnr })
  vim.api.nvim_create_autocmd({ "TextChanged", "TextChangedI" }, {
    group = group,
    buffer = bufnr,
    callback = function()
      schedule(bufnr)
    end,
  })
  vim.api.nvim_create_autocmd("BufWinEnter", {
    group = group,
    buffer = bufnr,
    callback = function()
      draw(bufnr)
    end,
  })
  draw(bufnr)
end

local function disable(bufnr)
  local state = buffers[bufnr] or {}
  buffers[bufnr] = state
  stop_timer(state)
  state.enabled = false
  state.cells = nil
  if vim.api.nvim_buf_is_valid(bufnr) then
    vim.api.nvim_buf_clear_namespace(bufnr, ns, 0, -1)
    if group then
      vim.api.nvim_clear_autocmds({ group = group, buffer = bufnr })
    end
  end
end

local function notebook_cells(bufnr)
  if not vim.api.nvim_buf_is_loaded(bufnr) or not vim.api.nvim_buf_get_name(bufnr):match("%.ipynb$") then
    return nil
  end
  local state = vim.b[bufnr].ipynb_state
  return type(state) == "table" and type(state.cells) == "table" and state.cells or nil
end

function M.is_enabled(bufnr)
  return buffers[bufnr] ~= nil and buffers[bufnr].cells ~= nil
end

--- Called when {bufnr} is read, with the cells of its fresh notebook state.
function M.attach(bufnr, nb_cells)
  local state = buffers[bufnr]
  local on = opts.enable
  if state and state.enabled ~= nil then
    on = state.enabled
  end
  if on then
    enable(bufnr, nb_cells)
  end
end

--- Called when the notebook cell at 1-based {pos} got new outputs.
function M.update(bufnr, pos, nb_cell)
  local state = buffers[bufnr]
  if not (state and state.cells) then
    return
  end
  local old = state.cells[pos]
  state.cells[pos] = new_entry(nb_cell, old and old.id)
  draw(bufnr)
end

--- Called after a save, which renumbers the notebook cells in buffer order.
function M.resync(bufnr)
  local state = buffers[bufnr]
  if not (state and state.cells) then
    return
  end
  local parsed, _, matched, sources = match(bufnr, state.cells)
  local list = {}
  for i, cell in ipairs(parsed) do
    local entry = matched[i] or new_entry({ cell_type = cell.cell_type })
    entry.cell_type = cell.cell_type
    entry.source = sources[i]
    list[i] = entry
  end
  state.cells = list
end

--- Turns the output block of {bufnr} "on", "off" or, with "toggle" or nil,
--- the other way.
function M.set(bufnr, mode)
  if mode == nil or mode == "" or mode == "toggle" then
    mode = M.is_enabled(bufnr) and "off" or "on"
  end
  if mode == "off" then
    disable(bufnr)
    return
  end
  if mode ~= "on" then
    vim.notify("[ipynb-peek] output must be on, off or toggle", vim.log.levels.ERROR)
    return
  end
  if M.is_enabled(bufnr) then
    return
  end
  local nb_cells = notebook_cells(bufnr)
  if not nb_cells then
    vim.notify("[ipynb-peek] the current buffer is not an .ipynb notebook", vim.log.levels.WARN)
    return
  end
  enable(bufnr, nb_cells)
end

--- Opens the full output of the code cell at {row} in a scratch split.
function M.open(bufnr, row)
  local list = M.is_enabled(bufnr) and buffers[bufnr].cells or notebook_cells(bufnr)
  if not list then
    vim.notify("[ipynb-peek] the current buffer is not an .ipynb notebook", vim.log.levels.WARN)
    return
  end
  local parsed, _, matched = match(bufnr, list)
  local index, cell = cells.cell_index_at(parsed, row)
  if not cell or cell.cell_type ~= "code" then
    vim.notify("[ipynb-peek] cursor is not inside a code cell", vim.log.levels.WARN)
    return
  end
  local entry = matched[index + 1]
  local parts = entry and (entry.parts or M.format_outputs(entry.outputs)) or {}
  if #parts == 0 then
    vim.notify("[ipynb-peek] cell " .. (index + 1) .. " has no output", vim.log.levels.INFO)
    return
  end
  local text, is_markdown = {}, true
  for _, part in ipairs(parts) do
    is_markdown = is_markdown and part.kind == "markdown"
    for _, line in ipairs(part.lines) do
      text[#text + 1] = line[1]
    end
  end

  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, text)
  vim.bo[buf].modifiable = false
  vim.bo[buf].bufhidden = "wipe"
  pcall(vim.api.nvim_buf_set_name, buf, string.format("ipynb-peek://cell-%d-output", index + 1))
  if is_markdown then
    vim.bo[buf].filetype = "markdown"
  end
  local height = math.max(3, math.min(#text, math.floor(vim.o.lines / 2)))
  vim.api.nvim_open_win(buf, true, { split = "below", win = 0, height = height })
  vim.keymap.set("n", "q", "<cmd>close<cr>", { buffer = buf, nowait = true, desc = "Close output" })
  return buf
end

--- {open_key} is the mapping named in the "... more lines" row.
function M.setup(user_opts, open_key)
  opts = vim.tbl_extend("force", opts, user_opts or {})
  open_hint = open_key or ":IpynbPeekOutputOpen"
  for bufnr, state in pairs(buffers) do
    for _, entry in ipairs(state.cells or {}) do
      entry.width = nil
    end
    draw(bufnr)
  end
  if opts.enable then
    for _, bufnr in ipairs(vim.api.nvim_list_bufs()) do
      local nb_cells = buffers[bufnr] == nil and notebook_cells(bufnr)
      if nb_cells then
        enable(bufnr, nb_cells)
      end
    end
  end
end

return M
