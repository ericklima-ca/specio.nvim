local h = require("tests.lua.harness")
local highlights = require("specio.ui.highlights")

h.describe("specio.ui.highlights standardization", function()
  h.it("maps every data value type consistently across Table, Tree, and Inspectors", function()
    highlights.apply()

    h.assert.eq(highlights.for_value("string", "Alice"), "SpecioTypeString")
    h.assert.eq(highlights.for_value("string", '"Alice"'), "SpecioTypeString")
    h.assert.eq(highlights.for_value("string", ""), "SpecioTypeEmpty")
    h.assert.eq(highlights.for_value("string", '""'), "SpecioTypeEmpty")
    h.assert.eq(highlights.for_value("empty", ""), "SpecioTypeEmpty")

    h.assert.eq(highlights.for_value("integer", "1024"), "SpecioTypeNumber")
    h.assert.eq(highlights.for_value("float", "99.50"), "SpecioTypeFloat")
    h.assert.eq(highlights.for_value("boolean", "true"), "SpecioTypeBoolean")
    h.assert.eq(highlights.for_value("boolean", "false"), "SpecioTypeBoolean")
    h.assert.eq(highlights.for_value("date", "2026-12-05"), "SpecioTypeDate")
    h.assert.eq(highlights.for_value("datetime", "2026-12-05T14:00:00Z"), "SpecioTypeDate")
    h.assert.eq(highlights.for_value("null", "null"), "SpecioTypeNull")
    h.assert.eq(highlights.for_value("missing", ""), "SpecioTypeMissing")
    h.assert.eq(highlights.for_value("invalid", "err"), "SpecioTypeInvalid")

    -- Containers unify across JSON objects, arrays, and nested Table JSON cells
    h.assert.eq(highlights.for_value("object", "Object (3)"), "SpecioTypeContainer")
    h.assert.eq(highlights.for_value("array", "Array (3)"), "SpecioTypeContainer")
    h.assert.eq(highlights.for_value("json", '{"a":1}'), "SpecioTypeContainer")

    -- Verify native links remain standardized and free of hardcoded hex colors
    local str_hl = vim.api.nvim_get_hl(0, { name = "SpecioTypeString", link = true })
    h.assert.eq(str_hl.link, "String")
    local idx_hl = vim.api.nvim_get_hl(0, { name = "SpecioTreeIndex", link = true })
    h.assert.eq(idx_hl.link, "SpecioIndex")
    local hdr_hl = vim.api.nvim_get_hl(0, { name = "SpecioHeader", link = true })
    h.assert.eq(hdr_hl.link, "SpecioKey")
  end)

  h.it("keeps meaningful groups visible when a colorscheme clears their targets", function()
    local function link_of(name)
      return vim.api.nvim_get_hl(0, { name = name, link = true }).link
    end
    local saved = {}
    for _, g in ipairs({ "Title", "CursorLineNr", "Identifier", "Statement", "Function", "Special" }) do
      saved[g] = vim.api.nvim_get_hl(0, { name = g, link = true })
    end
    local specio_groups = { "SpecioTitle", "SpecioHeaderActive", "SpecioKey", "SpecioFormula" }
    local function reapply()
      for _, g in ipairs(specio_groups) do
        vim.cmd("highlight clear " .. g) -- as `:colorscheme` leaves them
      end
      highlights.apply()
    end
    local ok, err = pcall(function()
      reapply()
      h.assert.eq(link_of("SpecioHeaderActive"), "Title", "Title when the colorscheme defines it")

      -- `quiet` and `sorbet` clear Title; `lunaperche` clears Identifier and Function.
      vim.api.nvim_set_hl(0, "Title", {})
      vim.api.nvim_set_hl(0, "Identifier", {})
      vim.api.nvim_set_hl(0, "Function", {})
      vim.api.nvim_set_hl(0, "CursorLineNr", { bold = true })
      vim.api.nvim_set_hl(0, "Statement", { bold = true })
      vim.api.nvim_set_hl(0, "Special", { fg = "#00AAAA" })
      reapply()
      h.assert.eq(link_of("SpecioHeaderActive"), "CursorLineNr")
      h.assert.eq(link_of("SpecioKey"), "Statement")
      h.assert.eq(link_of("SpecioFormula"), "Special")
      h.assert.eq(vim.api.nvim_get_hl(0, { name = "SpecioTitle" }).bold, true, "plain bold as last resort")

      -- A user's own definition wins.
      vim.api.nvim_set_hl(0, "SpecioKey", { fg = "#123456" })
      highlights.apply()
      h.assert.eq(vim.api.nvim_get_hl(0, { name = "SpecioKey" }).fg, 0x123456)
    end)
    for g, hl in pairs(saved) do
      vim.api.nvim_set_hl(0, g, hl)
    end
    reapply()
    if not ok then
      error(err, 0)
    end
  end)
end)
