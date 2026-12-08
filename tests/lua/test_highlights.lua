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
end)
