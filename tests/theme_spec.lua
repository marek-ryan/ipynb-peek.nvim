local theme = require("ipynb-peek.theme")

describe("theme palette", function()
  local saved_bg

  before_each(function()
    saved_bg = vim.o.background
    vim.o.background = "dark"
    vim.cmd("highlight clear")
    vim.api.nvim_set_hl(0, "Normal", { fg = "#abb2bf", bg = "#1e2127" })
    vim.api.nvim_set_hl(0, "NormalFloat", {})
    vim.api.nvim_set_hl(0, "Pmenu", { bg = "#171a1e" })
    vim.api.nvim_set_hl(0, "Comment", { fg = "#974400", italic = true })
    vim.api.nvim_set_hl(0, "Keyword", { fg = "#c678dd", bold = true })
    vim.api.nvim_set_hl(0, "@keyword.import", { link = "Keyword" })
    vim.api.nvim_set_hl(0, "@string", { fg = "#98c379" })
    vim.api.nvim_set_hl(0, "String", { fg = "#00ff00" })
  end)

  after_each(function()
    vim.o.background = saved_bg
  end)

  it("takes the first group that sets a color, links resolved", function()
    local palette = theme.collect()
    assert.are.equal("dark", palette.mode)
    assert.are.equal("#abb2bf", palette.colors.fg)
    assert.are.equal("#1e2127", palette.colors.bg)
    assert.are.equal("#171a1e", palette.colors.surface)
    assert.are.equal("#98c379", palette.colors.s)
    assert.are.equal("#c678dd", palette.colors.kn)
    assert.are.equal("#974400", palette.colors.c)
    assert.is_true(vim.tbl_contains(palette.italic, "c"))
    assert.is_true(vim.tbl_contains(palette.bold, "k"))
  end)

  it("prefers the language capture for code tokens", function()
    vim.api.nvim_set_hl(0, "@punctuation.bracket", { fg = "#111111" })
    vim.api.nvim_set_hl(0, "@punctuation.bracket.python", { fg = "#d19a66" })
    assert.are.equal("#d19a66", theme.collect(nil, "python").colors.pb)
    assert.are.equal("#111111", theme.collect(nil, "lua").colors.pb)
    assert.are.equal("#111111", theme.collect().colors.pb)
  end)

  it("fills a transparent Normal from the bg override, on a light background", function()
    -- 'background' resets the built-in groups, so it goes first
    vim.o.background = "light"
    vim.api.nvim_set_hl(0, "Normal", { fg = "#383a42" })
    local palette = theme.collect({ bg = "#fafafa" })
    assert.are.equal("light", palette.mode)
    assert.are.equal("#fafafa", palette.colors.bg)
    assert.are.equal("#383a42", palette.colors.fg)
  end)

  it("keeps the colorscheme's own bg over the bg override", function()
    local palette = theme.collect({ bg = "#000000", fg = "#ffffff" })
    assert.are.equal("#1e2127", palette.colors.bg)
    assert.are.equal("#ffffff", palette.colors.fg)
  end)

  it("applies a per-background table only on that background", function()
    local overrides = { k = "#111111", dark = { k = "#222222" }, light = { k = "#333333", s = "#444444" } }
    local palette = theme.collect(overrides)
    assert.are.equal("#222222", palette.colors.k)
    assert.are.equal("#98c379", palette.colors.s)
    assert.is_nil(palette.colors.dark)
    vim.o.background = "light"
    assert.are.equal("#333333", theme.collect(overrides).colors.k)
  end)

  it("tags the constructor, parameter and keyword captures", function()
    vim.api.nvim_set_hl(0, "@constructor", { fg = "#e5c07b" })
    vim.api.nvim_set_hl(0, "@variable.parameter", { fg = "#ac3a3a" })
    vim.api.nvim_set_hl(0, "@keyword.function", { fg = "#e06c75" })
    local colors = theme.collect(nil, "python").colors
    assert.are.equal("#e5c07b", colors.ct)
    assert.are.equal("#ac3a3a", colors.pa)
    assert.are.equal("#e06c75", colors.kfn)
  end)

  it("rejects theme_colors that are not #rrggbb and names them", function()
    local clean, bad = theme.clean({ bg = "#1e2127", fg = "#abc", k = "red", [1] = "#ffffff", dark = { s = 5, c = "#5c6370" } })
    assert.are.same({ bg = "#1e2127", dark = { c = "#5c6370" } }, clean)
    assert.are.same({ "1", "dark.s", "fg", "k" }, bad)
    assert.are.same({ {}, { "theme_colors" } }, { theme.clean("#1e2127") })
    assert.are.same({ {}, { "dark" } }, { theme.clean({ dark = "#000000" }) })
    assert.are.equal("#1e2127", theme.collect({ dark = "#000000" }).colors.bg)
    assert.are.same({ {}, {} }, { theme.clean(nil) })
  end)
end)
