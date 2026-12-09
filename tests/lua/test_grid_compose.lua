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

h.describe("specio.ui.grid.borders horizontal runs", function()
  local thin = { style = "thin", color = "#000000" }
  local double = { style = "double" }
  local function runs(upper, lower, n)
    return borders.horizontal_runs(n, function(i)
      return upper[i]
    end, function(i)
      return lower[i]
    end, function(i)
      return { s = (i - 1) * 5, e = (i - 1) * 5 + 4 }
    end)
  end

  h.it("takes the upper cell's bottom, else the lower cell's top, the heavier on conflict", function()
    local out = runs({ { border_bottom = thin } }, { { border_top = double } }, 1)
    h.assert.eq(out, { { s = 0, e = 4, edge = double } })
    out = runs({ {} }, { { border_top = thin } }, 1)
    h.assert.eq(out[1].edge, thin)
    h.assert.eq(runs({ {} }, { {} }, 1), {})
  end)

  h.it("joins neighbours with the same border into one run across boundaries", function()
    local b = { border_bottom = thin }
    local out = runs({ b, b, {}, b }, {}, 4)
    h.assert.eq(#out, 2)
    h.assert.eq({ out[1].s, out[1].e }, { 0, 9 })
    h.assert.eq({ out[2].s, out[2].e }, { 15, 19 })
    local mixed = runs({ b, { border_bottom = double } }, {}, 2)
    h.assert.eq(#mixed, 2, "different styles stay apart")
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

  h.it("merges gridline marks across blank cells but not across text", function()
    local blank = { text = "", kind = "blank", blank = true }
    local row = compose.row(spec({
      { index = 0, size = 3 },
      { index = 1, size = 3 },
      { index = 2, size = 3 },
      { index = 3, size = 3 },
    }, { [0] = blank, [1] = blank, [2] = cellv("x"), [3] = blank }))
    h.assert.eq(row.lines[1], " 12 │   │   │x  │   │")
    local grid = marks_with(row, "SpecioGridLine")
    h.assert.eq(#grid, 2, "edges 0-2 merge across A and B; edges 3-4 merge across D")
    h.assert.eq(row.lines[1]:sub(grid[1].s + 1, grid[1].e), "│   │   │")
    h.assert.eq(row.lines[1]:sub(grid[2].s + 1, grid[2].e), "│   │")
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

  local function blank()
    return { text = "", kind = "blank", blank = true }
  end
  local function cols_of(n, size)
    local out = {}
    for i = 0, n - 1 do
      out[#out + 1] = { index = i, size = size or 4 }
    end
    return out
  end
  local function over(cols, cells, extra)
    return compose.row(spec(cols, cells, vim.tbl_extend("force", {
      gridlines = false,
      overflow = true,
    }, extra or {})))
  end

  h.it("overflows left-aligned text into known-blank neighbours only", function()
    local row = over(cols_of(4), { [0] = cellv("abcdefghij"), [1] = blank(), [2] = blank(), [3] = blank() })
    h.assert.eq(row.lines[1], " 12  abcdefghij          ")
    h.assert.eq(row.spans[0], { s = 5, e = 19 }, "the owner's span covers the whole run")
    h.assert.eq(row.rects[1], { s = 10, e = 14 }, "a covered cell keeps its own rect")

    local stop = over(cols_of(3), { [0] = cellv("abcdefghij"), [1] = cellv("x"), [2] = blank() })
    h.assert.eq(stop.lines[1], " 12  abc… x         ", "an occupied cell stops it")
    local empty = { text = "", kind = "empty" }
    local by_empty = over(cols_of(2), { [0] = cellv("abcdefghij"), [1] = empty })
    h.assert.eq(by_empty.lines[1], " 12  abc…      ", "an explicit empty string stops it")
    local by_loading = over(cols_of(2), { [0] = cellv("abcdefghij") })
    h.assert.eq(by_loading.lines[1], " 12  abc… …    ", "an unloaded cell stops it")
  end)

  h.it("overflows right-aligned text to the left, keeping its end", function()
    local right = { halign = "right" }
    local row = over(cols_of(3), { [0] = blank(), [1] = blank(), [2] = cellv("abcdefghij", { style = right }) })
    h.assert.eq(row.lines[1], " 12      abcdefghij ")
    local clipped = over(cols_of(2), { [0] = blank(), [1] = cellv("abcdefghijklmno", { style = right }) })
    h.assert.eq(clipped.lines[1], " 12  …hijklmno ")
    h.assert.eq(#marks_with(clipped, "SpecioCellTruncated"), 1)
  end)

  h.it("spreads centered text evenly around its own cell", function()
    local center = { halign = "center" }
    local row = over(cols_of(5), {
      [0] = blank(),
      [1] = blank(),
      [2] = cellv("abcdefghijk", { style = center }),
      [3] = blank(),
      [4] = blank(),
    })
    -- 11 cells need 7 more than C has: 4 each side, so the run is B..D and A stays apart.
    h.assert.eq(row.lines[1], " 12         abcdefghijk       ")
    h.assert.eq(row.spans[2], { s = 10, e = 24 })
  end)

  h.it("never overflows numbers; shows ### when they do not fit in source view", function()
    local num = cellv("1234567.5", { kind = "float", numeric = true })
    local row = over(cols_of(2), { [0] = num, [1] = blank() }, { hash_numbers = true })
    h.assert.eq(row.lines[1], " 12  ####      ")
    local plain = over(cols_of(2), { [0] = num, [1] = blank() })
    h.assert.eq(plain.lines[1], " 12  123…      ")
  end)

  h.it("fits General numbers like Excel before falling back to ###", function()
    h.assert.eq(compose.general_fit("1234.5", 10), "1234.5")
    h.assert.eq(compose.general_fit("1234567890.125", 20), "1234567890", "11 characters at most")
    h.assert.eq(compose.general_fit("1234.5678", 6), "1234.6")
    h.assert.eq(compose.general_fit("1234567890.125", 8), "1.23E+09")
    h.assert.eq(compose.general_fit("0.000012345", 8), "1.23E-05")
    h.assert.eq(compose.general_fit("-1234.5", 5), "-1235")
    h.assert.eq(compose.general_fit("1234,5678", 6), "1234,6", "keeps a comma decimal mark")
    h.assert.eq(compose.general_fit("123456789", 4), nil)
    local num = cellv("123456789", { kind = "integer", numeric = true, general = true })
    local row = over(cols_of(1), { [0] = num }, { hash_numbers = true })
    h.assert.eq(row.lines[1], " 12  #### ")
    local fits = over(cols_of(1, 9), { [0] = num }, { hash_numbers = true })
    h.assert.eq(fits.lines[1], " 12  123456789 ")
  end)

  h.it("does not overflow wrapped, shrunk, filled or justified text", function()
    for _, st in ipairs({ { wrap = true }, { shrink = true }, { halign = "justify" } }) do
      local row = over(cols_of(2), { [0] = cellv("abcdefghij", { style = st }), [1] = blank() })
      h.assert.eq(row.spans[0], row.rects[0], vim.inspect(st))
    end
    local fill = over(cols_of(2), { [0] = cellv("-=", { style = { halign = "fill" } }), [1] = blank() })
    h.assert.eq(fill.lines[1], " 12  -=-=      ", "fill repeats the text across its own cell")
  end)

  h.it("centers across a center_continuous run", function()
    local cc = { halign = "center_continuous" }
    local row = over(cols_of(3), {
      [0] = cellv("ab", { style = cc }),
      [1] = { text = "", kind = "blank", blank = true, style = cc },
      [2] = { text = "", kind = "blank", blank = true, style = cc },
    })
    h.assert.eq(row.lines[1], " 12        ab       ")
  end)

  h.it("crosses hidden columns only when they are known blank, and crosses a frozen edge only while unscrolled", function()
    local cols = { { index = 0, size = 4 }, { index = 2, size = 4 } }
    local cells = { [0] = cellv("abcdefgh"), [2] = blank() }
    h.assert.eq(over(cols, cells).lines[1], " 12  abc…      ", "no vouching, no crossing")
    local ok = over(cols, cells, {
      between_blank = function(lo, hi)
        return lo == 0 and hi == 2
      end,
    })
    h.assert.eq(ok.lines[1], " 12  abcdefgh  ")
    local frozen = over(cols_of(2), { [0] = cellv("abcdefgh"), [1] = blank() }, { frozen_cols = 1 })
    h.assert.eq(frozen.lines[1], " 12  abc…      ", "scrolled past the freeze stops overflow")
    local unscrolled = over(cols_of(2), { [0] = cellv("abcdefgh"), [1] = blank() }, {
      frozen_cols = 1,
      frozen_contiguous = true,
    })
    h.assert.eq(unscrolled.lines[1], " 12  abcdefgh  ", "contiguous frozen edge lets overflow through")
    local hidden_at_seam = over(cols, cells, {
      frozen_cols = 1,
      frozen_contiguous = true,
      between_blank = function()
        return false
      end,
    })
    h.assert.eq(hidden_at_seam.lines[1], " 12  abc…      ", "non-blank hidden col at seam still blocks")
  end)

  h.it("measures wide characters in display cells when overflowing", function()
    local row = over(cols_of(3), { [0] = cellv("数据分析报告"), [1] = blank(), [2] = blank() })
    h.assert.eq(row.lines[1], " 12  数据分析报告   ")
    h.assert.eq(vim.api.nvim_strwidth(row.lines[1]), 5 + 4 * 3 + 2 + 1)
  end)

  h.it("measures overflow width independent of curwin wrap/linebreak (e.g. Inspector split)", function()
    vim.cmd("botright 30vsplit")
    local split_win = vim.api.nvim_get_current_win()
    vim.wo[split_win].wrap = true
    vim.wo[split_win].linebreak = true
    local saved_amb = vim.o.ambiwidth
    local ok, err = pcall(function()
      local long_pt = "Resumo: projeção trimestral de orçamento operacional (unidade São Paulo); revisão técnica com fórmulas."
      local cols = { { index = 0, size = 13 }, { index = 1, size = 15 }, { index = 2, size = 38 }, { index = 3, size = 12 } }
      for _, amb in ipairs({ "single", "double" }) do
        vim.o.ambiwidth = amb
        local row = over(cols, { [0] = cellv(long_pt), [1] = blank(), [2] = blank(), [3] = blank() }, {
          frozen_cols = 2,
          frozen_contiguous = true,
          chrome_after = 2,
          chrome_glyph = "┃",
        })
        h.assert.eq(vim.api.nvim_strwidth(row.lines[1]), 5 + 13 + 1 + 15 + 1 + 38 + 1 + 12 + 1, amb)
        h.assert.truthy(row.rects[3] and row.rects[3].e > row.rects[3].s, amb)
      end
      -- Combining marks stay attached to their base without drifting column byte rects.
      vim.o.ambiwidth = "single"
      local comb = over(cols_of(2), { [0] = cellv("e\204\129abcdef"), [1] = blank() })
      h.assert.eq(vim.api.nvim_strwidth(comb.lines[1]), 5 + 4 + 1 + 4 + 1)
      h.assert.eq(comb.rects[1].e - comb.rects[1].s, 4)
    end)
    vim.o.ambiwidth = saved_amb
    vim.api.nvim_win_close(split_win, true)
    assert(ok, err)
  end)

  h.it("composes tall rows: wrapped cells on top, others at the bottom", function()
    local wrapped = cellv("aa bb cc", { style = { wrap = true, valign = "top" } })
    local plain = cellv("x")
    local row = over({ { index = 0, size = 3 }, { index = 1, size = 3 } }, {
      [0] = wrapped,
      [1] = plain,
    }, { height = 3 })
    h.assert.eq(row.lines, { " 12  aa      ", "     bb      ", "     cc  x   " })
    h.assert.eq(#row.line_rects, 3)
    h.assert.eq(row.line_rects[3][1], { s = 9, e = 12 })
    -- Excel's default vertical alignment is bottom; center sits in the middle.
    local mid = over(cols_of(1), { [0] = cellv("y", { style = { valign = "center" } }) }, { height = 3 })
    h.assert.eq(mid.lines, { " 12       ", "     y    ", "          " })
  end)

  h.it("cuts wrapped text that does not fit its row and marks the cut", function()
    local wrapped = cellv("aa bb cc dd", { style = { wrap = true, valign = "top" } })
    local row = over({ { index = 0, size = 3 } }, { [0] = wrapped }, { height = 2 })
    h.assert.eq(row.lines, { " 12  aa  ", "     bb… " })
    h.assert.eq(#marks_with(row, "SpecioCellTruncated"), 1)
    local one = over({ { index = 0, size = 3 } }, { [0] = wrapped })
    h.assert.eq(one.lines, { " 12  aa… " }, "a one-line row shows the first wrapped line")
  end)

  h.it("overflows on the owner's text line only", function()
    local row = over(cols_of(2), { [0] = cellv("abcdefg"), [1] = blank() }, { height = 2 })
    h.assert.eq(row.lines, { " 12            ", "     abcdefg   " })
  end)

  h.it("does not wrap in compact view, where text may overflow instead", function()
    local wrapped = cellv("aa bb cc", { style = { wrap = true } })
    local row = over(cols_of(2), { [0] = wrapped, [1] = blank() }, { wrap = false })
    h.assert.eq(row.lines, { " 12  aa bb cc  " })
  end)

  h.it("draws the frozen separator and left-scroll indicator in the header without moving column marks", function()
    local letters = function(c)
      return string.char(65 + c)
    end
    local cols = { { index = 0, size = 3 }, { index = 5, size = 3 } }
    local line, marks = compose.header(cols, "  ", letters, nil, { chrome_after = 1, chrome_glyph = "┃" })
    h.assert.eq(line, "    A ┃ F  ")
    h.assert.eq(#marks, 3)
    h.assert.eq(marks[2].s, 9, "the second column mark still starts at F")
    h.assert.eq(marks[3].hl, "SpecioFrozenSeparator")

    -- With frozen columns and left scroll: `◀` sits at the start of the first scrolling header.
    local scrolled, smarks = compose.header(cols, "  ", letters, nil, {
      chrome_after = 1,
      chrome_glyph = "┃",
      more_left = "◀",
    })
    h.assert.eq(scrolled, "    A ┃◀F  ")
    h.assert.eq(vim.fn.strdisplaywidth(scrolled), vim.fn.strdisplaywidth(line), "alignment unchanged")
    h.assert.eq(smarks[1].hl, "SpecioHeader")
    h.assert.eq(smarks[2].hl, "SpecioHeader")
    h.assert.eq(smarks[2].s, 9, "column 2 mark still spans the whole header")
    h.assert.eq(smarks[3].hl, "SpecioFrozenSeparator")
    h.assert.eq(smarks[4].hl, "SpecioStatus")
    h.assert.eq(smarks[4].s, 9)

    -- Without frozen columns: `◀` sits in the leading edge before column 1.
    local plain, pmarks = compose.header({ { index = 3, size = 3 } }, "  ", letters, nil, { more_left = "<" })
    h.assert.eq(plain, "  < D  ")
    h.assert.eq(pmarks[1].s, 3, "column 1 mark starts after `<`")
    h.assert.eq(pmarks[2].hl, "SpecioStatus")

    -- Too narrow to fit both indicator and column letter: keep the letter intact.
    local tight = compose.header({ { index = 0, size = 3 }, { index = 5, size = 1 } }, "  ", letters, nil, {
      chrome_after = 1,
      chrome_glyph = "┃",
      more_left = "◀",
    })
    h.assert.eq(tight, "    A ┃F ")
  end)

  h.it("slices display text by cells, keeping wide characters whole", function()
    h.assert.eq(compose.slice_display("abcdef", 2, 3), "cde")
    h.assert.eq(compose.slice_display("ab", 1, 4), "b   ")
    h.assert.eq(compose.slice_display("数据x", 1, 3), " 据", "a cut wide character becomes a space")
    h.assert.eq(compose.slice_display("数据x", 0, 3), "数 ")
  end)

  h.it("paints a merged region as one run with no inner boundaries", function()
    local text = "  Title   "
    local function merge(c)
      if c <= 2 then
        return {
          id = "A1:C1",
          x = c * 4,
          slice = function(x, w)
            return compose.slice_display(text, x, w)
          end,
        }
      end
    end
    local cells = { [0] = cellv("Title", { merged = true }), [1] = cellv("", { merged = true }) }
    cells[2] = cellv("", { merged = true })
    cells[3] = cellv("x")
    local row = compose.row(spec(cols_of(4, 3), cells, { merge = merge }))
    h.assert.eq(row.lines[1], " 12 │  Title    │x  │")
    h.assert.eq(row.rects[1], { s = 11, e = 14 }, "covered cells keep their own rects")

    -- Scrolled so only B and C show: their part of the same text.
    local part = compose.row(spec({ { index = 1, size = 3 }, { index = 2, size = 3 } }, cells, { merge = merge }))
    h.assert.eq(part.lines[1], " 12 │tle    │")

    -- A frozen edge splits the run; the separator takes the boundary's cell.
    local split = compose.row(spec(cols_of(3, 3), cells, {
      merge = merge,
      frozen_cols = 1,
      chrome_after = 1,
      chrome_glyph = "┃",
    }))
    h.assert.eq(split.lines[1], " 12 │  T┃tle    │")
  end)

  h.it("gives a merged region's edges the region's fill, hiding gridlines there", function()
    local fill = { bg = "#FCE4D6" }
    local cells = { [0] = blank(), [1] = cellv("", { merged = true }) }
    local row = compose.row(spec(cols_of(2, 3), cells, {
      merge = function(c)
        if c == 1 then
          return {
            id = "B1:B2",
            x = 0,
            style = fill,
            slice = function(_, w)
              return string.rep(" ", w)
            end,
          }
        end
      end,
    }))
    h.assert.eq(row.lines[1], " 12 │        ", "no gridline on either side of the filled region")
  end)
end)
