-- Pure tests for the spreadsheet grid compositor and border resolution (ADR-009).
local h = require("tests.lua.harness")
local borders = require("specio.ui.grid.borders")
local compose = require("specio.ui.grid.compose")

local function cellv(textv, extra)
  local v = { text = textv, kind = "string" }
  for k, val in pairs(extra or {}) do
    v[k] = val
  end
  return v
end

local function spec(cols, cells, extra)
  local s = {
    cols = cols,
    cell = function(c)
      return cells[c]
    end,
    gutter = " 12 ",
    gutter_hl = "SpecioRowNumber",
    gridlines = true,
    unicode = true,
    ellipsis = "…",
    loading_text = "…",
  }
  for k, v in pairs(extra or {}) do
    s[k] = v
  end
  return s
end

local function marks_with(row, hl)
  local out = {}
  for _, m in ipairs(row.marks) do
    if m.hl == hl then
      out[#out + 1] = m
    end
  end
  return out
end

h.describe("specio.ui.grid.borders", function()
  h.it("resolves shared edges by weight, keeping the first on ties", function()
    local thin = { style = "thin" }
    local double = { style = "double" }
    h.assert.eq(borders.resolve(thin, double), double)
    h.assert.eq(borders.resolve(double, thin), double)
    h.assert.eq(borders.resolve(thin, { style = "hair" }), thin)
    h.assert.eq(borders.resolve(nil, thin), thin)
    h.assert.eq(borders.resolve(nil, nil), nil)
  end)

  h.it("maps styles to glyphs and underline attributes, with ASCII fallbacks", function()
    h.assert.eq(borders.vertical_glyph("thin", true), "│")
    h.assert.eq(borders.vertical_glyph("thick", true), "┃")
    h.assert.eq(borders.vertical_glyph("double", true), "║")
    h.assert.eq(borders.vertical_glyph("dashed", true), "┆")
    h.assert.eq(borders.vertical_glyph("dotted", true), "┊")
    h.assert.eq(borders.vertical_glyph("double", false), "|")
    h.assert.eq(borders.vertical_glyph("dotted", false), ":")
    h.assert.eq(borders.underline_attr("double"), "underdouble")
    h.assert.eq(borders.underline_attr("medium_dashed"), "underdashed")
    h.assert.eq(borders.underline_attr("thin"), "underline")
  end)

  h.it("picks chrome, border, shared fill, gridline, then space", function()
    local filled = { bg = "#FFFF00" }
    local bordered = { border_right = { style = "medium" } }
    local function v(e)
      return borders.vertical(vim.tbl_extend("force", { gridlines = true, unicode = true }, e))
    end
    h.assert.eq(v({ chrome = "┃", left = bordered }).kind, "chrome")
    h.assert.eq(v({ left = bordered }).glyph, "┃")
    h.assert.eq(v({ left = filled, right = filled }).kind, "fill")
    h.assert.eq(v({ left = filled, right = {} }).kind, "space", "a fill hides its gridline")
    h.assert.eq(v({ left = {}, right = {} }).kind, "grid")
    h.assert.eq(v({ gridlines = false }).kind, "space")
  end)
end)

h.describe("specio.ui.grid.compose", function()
  h.it("lays out gutter, edges and cells with byte rects for overlays", function()
    local row = compose.row(spec({ { index = 0, size = 5 }, { index = 2, size = 3 } }, {
      [0] = cellv("abc"),
      [2] = cellv("42", { kind = "integer", numeric = true }),
    }))
    h.assert.eq(row.lines[1], " 12 │abc  │ 42│")
    h.assert.eq(row.rects[0], { s = 4 + #"│", e = 4 + #"│" + 5 })
    local line = row.lines[1]
    h.assert.eq(line:sub(row.rects[2].s + 1, row.rects[2].e), " 42")
    h.assert.eq(#marks_with(row, "SpecioGridLine"), 3)
  end)

  h.it("draws no gridlines when the sheet turns them off", function()
    local row =
      compose.row(spec({ { index = 0, size = 4 } }, { [0] = cellv("x") }, { gridlines = false }))
    h.assert.eq(row.lines[1], " 12  x    ")
    h.assert.eq(#marks_with(row, "SpecioGridLine"), 0)
  end)

  h.it("draws explicit borders on the shared edge and applies source alignment", function()
    local row = compose.row(spec({ { index = 0, size = 4 }, { index = 1, size = 4 } }, {
      [0] = cellv("a", { style = { border_right = { style = "double" }, halign = "right" } }),
      [1] = cellv("b", {
        style = { border_left = { style = "thin" }, halign = "center", indent = 0 },
      }),
    }, { gridlines = false }))
    h.assert.eq(row.lines[1], " 12     a║ b   ")
    h.assert.eq(#marks_with(row, "SpecioGridBorder"), 1)
  end)

  h.it("clips long text with a truncation mark and shows loading cells", function()
    local row = compose.row(spec({ { index = 0, size = 4 }, { index = 1, size = 3 } }, {
      [0] = cellv("abcdefgh"),
    }, { unicode = false, ellipsis = "..", loading_text = ".." }))
    h.assert.eq(row.lines[1], " 12 |ab..|.. |")
    h.assert.eq(#marks_with(row, "SpecioCellTruncated"), 1)
    h.assert.eq(#marks_with(row, "SpecioLoading"), 1)
  end)

  h.it("aligns numbers right and booleans and errors center under General", function()
    h.assert.eq(compose.align_of(cellv("1", { numeric = true })), "right")
    h.assert.eq(compose.align_of(cellv("true", { kind = "boolean" })), "center")
    h.assert.eq(compose.align_of(cellv("#DIV/0!", { kind = "invalid" })), "center")
    local left = cellv("1", { numeric = true, style = { halign = "left" } })
    h.assert.eq(compose.align_of(left), "left")
  end)

  h.it("centers column letters over cells and marks the active column", function()
    local cols = { { index = 0, size = 5 }, { index = 1, size = 1 } }
    local line, marks = compose.header(cols, "    ", function(c)
      return ({ [0] = "A", [1] = "B" })[c]
    end, 1)
    h.assert.eq(line, "       A   B ")
    h.assert.eq(marks[2].hl, "SpecioColumnHeaderActive")
    h.assert.eq(marks[1].hl, "SpecioHeader")
  end)
end)
