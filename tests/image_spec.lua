local image = require("ipynb-peek.image")

describe("image.fit", function()
  it("keeps the aspect ratio and never scales up", function()
    assert.are.same({ 64, 24 }, { image.fit(640, 480, 10, 20, 100, 30) })
    assert.are.same({ 10, 3 }, { image.fit(100, 50, 10, 20, 80, 20) })
  end)

  it("shrinks to the narrower of the width and the row cap", function()
    -- row cap: 480 px into 10 rows of 20 px
    assert.are.same({ 27, 10 }, { image.fit(640, 480, 10, 20, 78, 10) })
    -- width: 1000 px into 40 columns of 10 px
    assert.are.same({ 40, 10 }, { image.fit(1000, 500, 10, 20, 40, 50) })
  end)

  it("takes at least one cell and at most the placeholder grid", function()
    assert.are.same({ 1, 1 }, { image.fit(2, 2, 10, 20, 80, 20) })
    assert.are.same({ 297, 149 }, { image.fit(20000, 20000, 10, 20, 1000, 1000) })
  end)
end)

describe("image.backend", function()
  it("is nil without a terminal to draw on", function()
    assert.are.same({}, vim.api.nvim_list_uis())
    assert.is_nil(image.backend())
  end)
end)
