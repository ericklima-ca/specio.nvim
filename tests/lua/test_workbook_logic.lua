local h = require("tests.lua.harness")
local wb_mod = require("specio.views.workbook")

h.describe("specio.views.workbook pure helpers", function()
  h.it("converts Excel column indices and parses cell references", function()
    h.assert.eq(wb_mod.col_letters(0), "A")
    h.assert.eq(wb_mod.col_letters(2), "C")
    h.assert.eq(wb_mod.col_letters(25), "Z")
    h.assert.eq(wb_mod.col_letters(26), "AA")
    h.assert.eq(wb_mod.col_letters(701), "ZZ")

    local r1, c1 = wb_mod.parse_cell_ref("D5")
    h.assert.eq(r1, 4)
    h.assert.eq(c1, 3)

    local r2, c2 = wb_mod.parse_cell_ref("$AA$12")
    h.assert.eq(r2, 11)
    h.assert.eq(c2, 26)

    local bad_r, bad_c = wb_mod.parse_cell_ref("invalid")
    h.assert.eq(bad_r, nil)
    h.assert.eq(bad_c, nil)
  end)

  h.it("parses workbook search prefixes (re:, cs:, nofx:)", function()
    local p1 = wb_mod.parse_search_input("SUM(")
    h.assert.eq(p1.query, "SUM(")
    h.assert.eq(p1.mode, "plain")
    h.assert.eq(p1.include_formulas, true)

    local p2 = wb_mod.parse_search_input("re:cs:nofx:^Laptop")
    h.assert.eq(p2.query, "^Laptop")
    h.assert.eq(p2.mode, "regex")
    h.assert.eq(p2.case_sensitive, true)
    h.assert.eq(p2.include_formulas, false)
  end)

  h.it("keeps the active worksheet tab in view and marks hidden sheets", function()
    local g = { more_left = "◀", more_right = "▶" }
    local function meta(active, n, hidden)
      local sheets = {}
      for i = 1, n do
        sheets[i] = { name = "Sheet" .. i, visibility = hidden and hidden[i] or nil }
      end
      return { sheets = sheets, active_sheet_index = active }
    end

    -- Everything fits: the bar is unchanged.
    local line, marks = wb_mod.tab_bar(meta(0, 2), 80, g)
    h.assert.eq(line, " [ Sheet1 ]   Sheet2 ")
    h.assert.eq(marks, { { 1, 11, "SpecioSheetActive" }, { 13, 21, "SpecioSheetInactive" } })

    -- The last of many sheets is active: the bar scrolls to it and marks the cut on the left.
    line = wb_mod.tab_bar(meta(9, 10), 40, g)
    h.assert.truthy(line:find("[ Sheet10 ]", 1, true), "the active tab is in view")
    h.assert.truthy(vim.startswith(line, " ◀ "), line)
    h.assert.truthy(vim.fn.strdisplaywidth(line) <= 40, line)
    -- In the middle: cut on both sides.
    line = wb_mod.tab_bar(meta(4, 10), 30, g)
    h.assert.truthy(line:find("[ Sheet5 ]", 1, true) and line:find("◀", 1, true) and line:find("▶", 1, true), line)
    h.assert.truthy(vim.fn.strdisplaywidth(line) <= 30, line)

    -- Hidden and very hidden sheets stay listed, dimmed and marked.
    line, marks = wb_mod.tab_bar(meta(0, 3, { nil, "hidden", "very_hidden" }), 80, g)
    h.assert.eq(line, " [ Sheet1 ]   Sheet2 (hidden)    Sheet3 (hidden) ")
    h.assert.eq(marks[2][3], "SpecioSheetHidden")
    h.assert.eq(marks[3][3], "SpecioSheetHidden")
    -- The active sheet keeps its mark even when hidden.
    line, marks = wb_mod.tab_bar(meta(1, 2, { nil, "hidden" }), 80, g)
    h.assert.eq(marks[2][3], "SpecioSheetActive")
    h.assert.truthy(line:find("[ Sheet2 (hidden) ]", 1, true))
  end)
end)
