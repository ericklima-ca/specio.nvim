-- Workbook view in source layouts (ADR-008): the sheet addressed from A1 with source widths,
-- gridline flag, hidden columns and the author's scroll position, over the generated fixture
-- tests/fixtures/xlsx/presentation.xlsx (scripts/generate_presentation_fixtures.py).

local h = require("tests.lua.harness")
local client_mod = require("specio.core.client")
local config = require("specio.config")
local specio = require("specio")
local workbook = require("specio.views.workbook")

local FIXTURE = vim.fn.fnamemodify("tests/fixtures/xlsx/presentation.xlsx", ":p")
local NS = "specio_workbook_view"

local function wait_cb(fn, timeout_ms)
  local done, out_err, out_res = false, nil, nil
  fn(function(err, res)
    out_err, out_res, done = err, res, true
  end)
  h.assert.truthy(vim.wait(timeout_ms or 10000, function()
    return done
  end, 5), "async callback timed out")
  return out_res, out_err
end

local function settle(wb)
  h.assert.truthy(vim.wait(10000, function()
    return wb.sheet_layout ~= nil
      and wb.pages:is_idle()
      and wb:_get_cached_row(wb.row_offset) ~= nil
  end, 5), "layout and first page did not settle")
  wb:render()
end

local function open(opts)
  config.reset()
  -- A fixed locale keeps number formats independent of the machine running the tests.
  config.setup(vim.tbl_deep_extend("force", { workbook = { locale = "en_US" } }, opts or {}))
  vim.o.columns = 120
  vim.o.lines = 30
  local sess, err = wait_cb(function(done)
    specio.open({ path = FIXTURE }, done)
  end)
  h.assert.eq(err, nil, "opening the fixture should succeed")
  settle(sess.views.workbook)
  return sess
end

local function with_session(opts, fn)
  local sess = open(opts)
  local ok, err = xpcall(fn, debug.traceback, sess)
  sess:close()
  config.reset()
  if not ok then
    error(err, 0)
  end
end

local function select(sess, name)
  local wb = sess.views.workbook
  for _, s in ipairs(sess.workbook_meta.sheets) do
    if s.name == name then
      wait_cb(function(done)
        wb:select_sheet(s.index, done)
      end)
      settle(wb)
      return wb
    end
  end
  error("no sheet " .. name)
end

local function buf_lines(sess)
  return vim.api.nvim_buf_get_lines(sess.workspace.buf, 0, -1, false)
end

local function count_marks(sess, pattern, from_line)
  local ns = vim.api.nvim_get_namespaces()[NS]
  local n = 0
  local all = vim.api.nvim_buf_get_extmarks(sess.workspace.buf, ns, 0, -1, { details = true })
  for _, m in ipairs(all) do
    if m[2] >= (from_line or 0) and m[4].hl_group and m[4].hl_group:match(pattern) then
      n = n + 1
    end
  end
  return n
end

---The column-letter header line (the first line after the top rule).
local function header_letters(sess)
  local lines = buf_lines(sess)
  for i, l in ipairs(lines) do
    if l:match("^─") and lines[i + 1] then
      return vim.split(vim.trim(lines[i + 1]), "%s+", { trimempty = true })
    end
  end
end

h.describe("Workbook view: source layouts", function()
  h.it("converts Excel widths to terminal cells", function()
    h.assert.eq(workbook.width_to_cells(8.43), 8)
    h.assert.eq(workbook.width_to_cells(2.7109375), 3)
    h.assert.eq(workbook.width_to_cells(13), 13)
    h.assert.eq(workbook.width_to_cells(0.5), 1)
    h.assert.eq(workbook.width_to_cells(0), 0)
    local specs = { { start_col = 1, end_col = 3 }, { start_col = 7, end_col = 7 } }
    h.assert.eq(workbook._find_col_spec(specs, 2), specs[1])
    h.assert.eq(workbook._find_col_spec(specs, 7), specs[2])
    h.assert.eq(workbook._find_col_spec(specs, 5), nil)
  end)

  h.it("starts at A1, draws gridlines and no invented colors on a plain sheet", function()
    with_session(nil, function(sess)
      local wb = sess.views.workbook
      h.assert.eq(wb:presentation(), "source")
      h.assert.eq(sess.workbook_meta.active_sheet_name, "Plain")
      h.assert.eq(header_letters(sess)[1], "A")
      h.assert.truthy(count_marks(sess, "^SpecioGridLine$") > 0, "gridlines are on by default")
      -- The grid body starts after title, formula bar, rule, letters and rule.
      h.assert.eq(count_marks(sess, "^SpecioType", 5), 0, "no type colors in the grid")
      local text = table.concat(buf_lines(sess), "\n")
      h.assert.matches(text, "Apples")
      h.assert.matches(text, "Source view")
    end)
  end)

  h.it("respects showGridLines=0", function()
    with_session(nil, function(sess)
      select(sess, "NoGrid")
      h.assert.eq(count_marks(sess, "^SpecioGridLine$"), 0)
    end)
  end)

  h.it("uses source widths, the sheet default width and zero-width hidden columns", function()
    with_session(nil, function(sess)
      local wb = select(sess, "Dims")
      h.assert.eq(wb:_source_col_width(0), 3)
      h.assert.eq(wb:_source_col_width(1), 21)
      h.assert.eq(wb:_source_col_width(2), 50)
      h.assert.eq(wb:_source_col_width(4), 0, "width 0 hides the column")
      h.assert.eq(wb:_source_col_width(5), 13, "defaultColWidth 12.71")
      -- A text cell never widens a narrow source column.
      wb:jump_to_ref("A2")
      wb:render()
      h.assert.eq(wb:_source_col_width(0), 3)
      -- Viewer resizing overrides the source width, starting from it.
      wb:resize_current_column(4)
      h.assert.eq(wb:_source_col_width(0), 7)
    end)
  end)

  h.it("hides hidden columns without renumbering the others", function()
    with_session(nil, function(sess)
      local wb = select(sess, "Hidden")
      local letters = header_letters(sess)
      h.assert.eq({ letters[1], letters[2], letters[3], letters[4] }, { "A", "C", "E", "F" })
      wb:move_cols(1)
      h.assert.eq(wb.cursor_rel_col, 2, "moving right skips hidden B")
      wb:move_cols(1)
      h.assert.eq(wb.cursor_rel_col, 4, "and hidden D")
      wb:move_cols(-2)
      h.assert.eq(wb.cursor_rel_col, 0)
    end)
  end)

  h.it("addresses offset sheets from A1 and jumps, searches and copies by absolute cell", function()
    with_session(nil, function(sess)
      local wb = select(sess, "Sparse")
      h.assert.eq({ wb:current_abs_coords() }, { 0, 0 })
      h.assert.eq(wb:row_count(), 200)
      h.assert.eq(wb:col_count(), 26)
      h.assert.truthy(wb:jump_to_ref("F20"))
      settle(wb)
      h.assert.eq({ wb:current_abs_coords() }, { 19, 5 })
      local text = table.concat(buf_lines(sess), "\n")
      h.assert.matches(text, "\n F20  │ ")
      local copied = wait_cb(function(done)
        wb:yank_selection(done)
      end)
      h.assert.eq(copied, "starts at F20")

      wait_cb(function(done)
        wb:run_search_input("lone", done)
      end)
      settle(wb)
      h.assert.eq({ wb:current_abs_coords() }, { 199, 25 })
      h.assert.truthy(count_marks(sess, "^SpecioMatchCurrent$") > 0)
    end)
  end)

  h.it("opens a sheet at its saved top-left cell", function()
    with_session(nil, function(sess)
      -- Without a freeze, the view's top-left cell; FreezeOrigin covers the frozen case.
      local wb = select(sess, "FreezeOrigin")
      wb.freeze_override = false
      wb:_apply_initial_scroll()
      h.assert.eq({ wb:current_abs_coords() }, { 4, 2 }, "sheetView topLeftCell C5")
    end)
  end)

  h.it("falls back to the semantic view when the core lacks presentation support", function()
    with_session(nil, function(sess)
      local wb = sess.views.workbook
      local caps = sess.client.handshake_info.capabilities
      local saved = caps.presentation_version
      caps.presentation_version = nil
      local ok, err = pcall(function()
        h.assert.eq(wb:presentation(), "semantic")
      end)
      caps.presentation_version = saved
      assert(ok, err)
    end)
  end)

  h.it("compact view fits widths to content and drops gridlines", function()
    with_session({ workbook = { presentation = "compact" } }, function(sess)
      local wb = select(sess, "Dims")
      h.assert.eq(wb:presentation(), "compact")
      h.assert.eq(count_marks(sess, "^SpecioGridLine$"), 0)
      local axis_spec = wb:_col_axis()
      h.assert.truthy(axis_spec.size(0) >= config.get().table.min_column_width, "content-fit width")
      h.assert.eq(axis_spec.size(4), 0, "hidden columns stay hidden")
    end)
  end)

  h.it("overflows text visually while every cell keeps its own value", function()
    with_session(nil, function(sess)
      local wb = select(sess, "Overflow")
      local lines = buf_lines(sess)
      local function row_line(n)
        for _, l in ipairs(lines) do
          if l:match("^%s+" .. n .. " ") then
            return l
          end
        end
      end
      h.assert.matches(row_line(1), "Quarterly financial projection for 2027 %(overflows into B:D%)")
      h.assert.matches(row_line(2), "Blocked b…│occupied", "an occupied cell blocks")
      h.assert.matches(row_line(3), "Blocked b…│", "a formula returning an empty string blocks")
      h.assert.matches(row_line(4), "Blocked b…│", "an explicit empty string blocks")
      h.assert.matches(row_line(5), "Right%-aligned text overflows to the left│", "right-aligned spills left")
      h.assert.matches(row_line(6), "Centered text overflows both ways")
      h.assert.matches(row_line(7), "│1234567890│", "General shortens a number to fit, as Excel does")
      h.assert.matches(row_line(8), "Stops at …│", "a merged region blocks")
      h.assert.matches(row_line(9), "Blank styled neighbour still allows overflow")
      h.assert.truthy(#lines[4] > 0 and lines[4]:match(" I "), "the grid continues past column D")

      -- B1 is covered by A1's text but stays its own, empty cell.
      h.assert.truthy(wb:jump_to_ref("B1"))
      wb:render()
      h.assert.eq({ wb:current_abs_coords() }, { 0, 1 })
      h.assert.matches(table.concat(buf_lines(sess), "\n"), "\n B1   │ ")
      local copied = wait_cb(function(done)
        wb:yank_selection(done)
      end)
      h.assert.eq(copied, "")
      h.assert.truthy(wb:jump_to_ref("A7"))
      copied = wait_cb(function(done)
        wb:yank_selection(done)
      end)
      h.assert.eq(copied, "1234567890.125", "the shortened display is display only")

      -- A search hit on A1 highlights the whole overflowing text.
      wait_cb(function(done)
        wb:run_search_input("Quarterly", done)
      end)
      settle(wb)
      local ns = vim.api.nvim_get_namespaces()[NS]
      local hit
      local all = vim.api.nvim_buf_get_extmarks(sess.workspace.buf, ns, 0, -1, { details = true })
      for _, m in ipairs(all) do
        if m[4].hl_group == "SpecioMatchCurrent" then
          hit = m
        end
      end
      h.assert.truthy(hit, "the match is highlighted")
      local line = vim.api.nvim_buf_get_lines(sess.workspace.buf, hit[2], hit[2] + 1, false)[1]
      h.assert.matches(line:sub(hit[3] + 1, hit[4].end_col), "^Quarterly.*B:D%)%s*$")
    end)
  end)

  h.it("renders source styles through a window highlight namespace (G2)", function()
    local saved_tgc = vim.o.termguicolors
    vim.o.termguicolors = true
    local grid_style = require("specio.ui.grid.style")
    local group
    with_session(nil, function(sess)
      local wb = select(sess, "Fills")
      h.assert.truthy(wb:jump_to_ref("A5"))
      wb:render()
      local win = sess.workspace.win
      local snss = grid_style.namespace()
      h.assert.eq(vim.api.nvim_get_hl_ns({ winid = win }), snss, "the workspace window uses it")

      local lines = buf_lines(sess)
      local lnum, col
      for i, l in ipairs(lines) do
        local at = l:find("Header", 1, true)
        if at and l:match("^%s+1 ") then
          lnum, col = i, at
        end
      end
      h.assert.truthy(lnum, "row 1 shows the header")
      local ns = vim.api.nvim_get_namespaces()[NS]
      local all = vim.api.nvim_buf_get_extmarks(sess.workspace.buf, ns, { lnum - 1, 0 }, { lnum - 1, -1 }, {
        details = true,
      })
      for _, m in ipairs(all) do
        local hl = m[4].hl_group
        if hl and hl:match("^SpecioSrc_") and m[3] < col and m[4].end_col >= col then
          group = hl
        end
      end
      h.assert.truthy(group, "the header cell has a source style group")
      local def = vim.api.nvim_get_hl(snss, { name = group })
      h.assert.eq({ def.fg, def.bg, def.bold }, { 0xFFFFFF, 0x243447, true })
      h.assert.eq(vim.tbl_isempty(vim.api.nvim_get_hl(0, { name = group })), true, "not global")

      -- The screen shows exactly the attributes of an equal global group (cterm colors are
      -- part of a screen attribute, so the reference copies the whole definition).
      vim.api.nvim_set_hl(0, "SpecioG2Ref", def)
      vim.cmd("botright new")
      local ref_win = vim.api.nvim_get_current_win()
      vim.api.nvim_buf_set_lines(0, 0, -1, false, { "Header" })
      local ref_ns = vim.api.nvim_create_namespace("specio_g2_ref")
      vim.api.nvim_buf_set_extmark(0, ref_ns, 0, 0, { end_col = 6, hl_group = "SpecioG2Ref" })
      vim.api.nvim_set_current_win(win)
      vim.cmd("redraw!")
      local function attr(w, l, c)
        local pos = vim.fn.screenpos(w, l, c)
        h.assert.truthy(pos.row > 0, "position is on screen")
        return vim.fn.screenattr(pos.row, pos.col)
      end
      local src_attr = attr(win, lnum, col + 1)
      h.assert.eq(src_attr, attr(ref_win, 1, 2), "styled cell renders like the reference")

      -- A selection over the styled cell still shows on top of it.
      h.assert.truthy(wb:jump_to_ref("A1"))
      wb:toggle_selection()
      wb:move_rows(1)
      vim.cmd("redraw!")
      h.assert.truthy(attr(win, lnum, col + 1) ~= src_attr, "the selection overlay is visible")
      vim.api.nvim_win_close(ref_win, true)
      vim.api.nvim_set_hl(0, "SpecioG2Ref", {})
    end)
    vim.o.termguicolors = saved_tgc
    h.assert.eq(grid_style.count(), 0, "closing the last workbook clears the groups")
    h.assert.eq(vim.tbl_isempty(vim.api.nvim_get_hl(grid_style.namespace(), { name = group })), true)
  end)

  h.it("shows numbers and dates in their number format and the viewer's locale", function()
    local function rows(sess)
      local out = {}
      for _, l in ipairs(buf_lines(sess)) do
        local n, a, b = l:match("^%s+(%d+) │([^│]*)│([^│]*)│")
        if n then
          out[tonumber(n)] = vim.trim(b)
        end
      end
      return out
    end
    with_session(nil, function(sess)
      local wb = select(sess, "NumFmt")
      local r = rows(sess)
      h.assert.eq(r[2], "1234.5", "General")
      h.assert.eq(r[5], "1,234,568")
      h.assert.eq(r[7], "26%")
      h.assert.eq(r[10], "8/15/2026", "built-in short date")
      h.assert.eq(r[12], "6:00 PM")
      h.assert.eq(r[15], "R$ 1,234.50")
      h.assert.eq(r[16], "-")
      h.assert.eq(r[17], "-R$ 42.10")
      h.assert.truthy(wb:jump_to_ref("B22"))
      settle(wb)
      h.assert.eq(rows(sess)[19], "Aug/26")
      h.assert.truthy(wb:jump_to_ref("B1"))
      settle(wb)
      -- [Red] colors the text.
      local ns = vim.api.nvim_get_namespaces()[NS]
      local red
      for i, l in ipairs(buf_lines(sess)) do
        if l:match("^%s+17 ") then
          local marks = vim.api.nvim_buf_get_extmarks(sess.workspace.buf, ns, { i - 1, 0 }, { i - 1, -1 }, {
            details = true,
          })
          for _, m in ipairs(marks) do
            local hl = m[4].hl_group or ""
            if hl:match("^SpecioSrc_") then
              local def = vim.api.nvim_get_hl(require("specio.ui.grid.style").namespace(), { name = hl })
              red = red or def.fg == 0xFF0000
            end
          end
        end
      end
      h.assert.truthy(red, "the [Red] section is drawn red")
      -- Formatting is display only.
      h.assert.truthy(wb:jump_to_ref("B15"))
      local copied = wait_cb(function(done)
        wb:yank_selection(done)
      end)
      h.assert.eq(copied, "1234.5")
    end)
    with_session({ workbook = { locale = "pt_BR" } }, function(sess)
      local wb = select(sess, "NumFmt")
      local r = rows(sess)
      h.assert.eq(r[2], "1234,5", "General uses the locale's decimal mark")
      h.assert.eq(r[10], "15/08/2026")
      h.assert.eq(r[15], "R$ 1.234,50")
      h.assert.truthy(wb:jump_to_ref("B22"))
      settle(wb)
      h.assert.eq(rows(sess)[19], "ago/26")
    end)
  end)

  h.it("wraps source-wrapped cells into tall rows and moves by logical row", function()
    with_session(nil, function(sess)
      local wb = select(sess, "Wrap")
      local lines = buf_lines(sess)
      local first
      for i, l in ipairs(lines) do
        if l:match("^%s+1 │") then
          first = i
        end
      end
      h.assert.truthy(first, "row 1 is drawn")
      h.assert.matches(lines[first], "│A long%s+│line one")
      h.assert.matches(lines[first + 1], "^%s+│sentence that%s+│line two")
      h.assert.matches(lines[first + 5], "│of text%.")
      h.assert.matches(lines[first + 6], "^%s+2 │not wrapped", "row 2 follows the six lines of row 1")
      h.assert.eq(wb:_row_lines(0), 6)

      -- j moves to the next logical row and the cursor sits on its first line.
      wb:move_rows(1)
      h.assert.eq({ wb:current_abs_coords() }, { 1, 0 })
      h.assert.eq(vim.api.nvim_win_get_cursor(sess.workspace.win)[1], first + 6)
      wb:move_rows(-1)
      h.assert.eq(vim.api.nvim_win_get_cursor(sess.workspace.win)[1], first)

      -- A narrower column reflows the row.
      h.assert.truthy(wb:jump_to_ref("B1"))
      wb:resize_current_column(-4)
      h.assert.truthy(wb:_row_lines(0) >= 6)
    end)
  end)

  h.it("gives rows their source height and caps it with max_row_lines", function()
    with_session(nil, function(sess)
      local wb = select(sess, "Dims")
      h.assert.eq(wb:_row_lines(1), 3, "ht 45 on a 15-point default is 3 lines")
      h.assert.eq(wb:_row_lines(0), 1)
    end)
    with_session({ workbook = { max_row_lines = 4 } }, function(sess)
      local wb = select(sess, "Wrap")
      h.assert.eq(wb:_row_lines(0), 4, "capped")
      local text = table.concat(buf_lines(sess), "\n")
      h.assert.matches(text, "inside a…", "the cut is marked")
    end)
    with_session({ workbook = { presentation = "compact" } }, function(sess)
      local wb = select(sess, "Wrap")
      h.assert.eq(wb:_row_lines(0), 1, "compact keeps one line per row")
    end)
  end)

  h.it("draws horizontal source borders as underlines without adding lines", function()
    with_session(nil, function(sess)
      select(sess, "Borders")
      local grid_style = require("specio.ui.grid.style")
      local ns = vim.api.nvim_get_namespaces()[NS]
      local lines = buf_lines(sess)
      local function underline_on(row)
        for i, l in ipairs(lines) do
          if l:match("^%s+" .. row .. " ") then
            for _, m in ipairs(vim.api.nvim_buf_get_extmarks(sess.workspace.buf, ns, { i - 1, 0 }, {
              i - 1,
              -1,
            }, { details = true })) do
              if m[4].priority == 109 then
                return vim.api.nvim_get_hl(grid_style.namespace(), { name = m[4].hl_group })
              end
            end
            return false
          end
        end
      end
      h.assert.truthy((underline_on(1) or {}).underline, "B2's top border underlines row 1")
      h.assert.truthy((underline_on(2) or {}).underline, "and its bottom border row 2")
      -- The border color (#C00000), lifted for contrast like font colors: still pure red.
      local sp = (underline_on(2) or {}).sp or 0
      h.assert.truthy(sp % 0x10000 == 0 and math.floor(sp / 0x10000) >= 0xC0, string.format("%06X", sp))
      h.assert.truthy((underline_on(8) or {}).underdouble, "double borders")
      h.assert.truthy((underline_on(12) or {}).underdashed, "dashed borders")
      h.assert.eq(underline_on(40) or false, false, "no border, no underline")
      h.assert.matches(lines[6] or "", "^%s+1 │", "no extra lines between rows")
    end)
  end)

  h.it("shows formulas, stored values and formats in the formula bar", function()
    with_session(nil, function(sess)
      local wb = select(sess, "Formulas")
      local function bar(ref)
        h.assert.truthy(wb:jump_to_ref(ref))
        settle(wb)
        for _, l in ipairs(buf_lines(sess)) do
          if l:sub(1, #ref + 2) == " " .. ref .. " " and l:find("│", 1, true) then
            return l
          end
        end
      end
      h.assert.eq(bar("B1"), " B1   │ fx =A1*2  cached 2")
      h.assert.eq(bar("A1"), " A1   │ 1")
      wb = select(sess, "NumFmt")
      h.assert.eq(bar("B3"), " B3   │ 1234.5  (shown as 1235)", "raw value, then the formatted one")
      wb = select(sess, "Merges")
      h.assert.eq(bar("B1"), ' B1   │ in merge A1:D1 → anchor A1: "Merged title across A1:D1"')
      h.assert.eq(bar("A1"), " A1   │ Merged title across A1:D1  merges A1:D1")
      wb = select(sess, "Fills")
      h.assert.eq(bar("B2"), " B2   │ (blank)")
    end)
  end)

  h.it("reports source presentation, defaults and viewer overrides in the Inspector", function()
    with_session(nil, function(sess)
      local wb = select(sess, "Fills")
      local function facts(ref)
        h.assert.truthy(wb:jump_to_ref(ref))
        settle(wb)
        local abs_r, abs_c = wb:current_abs_coords()
        local out = {}
        for _, f in ipairs(wb:presentation_facts(abs_r, abs_c)) do
          out[f[1]] = f[2]
        end
        return out
      end
      local header = facts("A1")
      h.assert.eq(header.Font, "bold")
      h.assert.eq(header["Font color"], "#FFFFFF")
      h.assert.eq(header.Fill, "#243447")
      h.assert.eq(header.Horizontal, "center")
      h.assert.eq(header.Vertical, "bottom (default)")
      h.assert.eq(facts("A15").Fill, "#00B050 (patterned, shown solid)")
      local plain = facts("D30")
      h.assert.eq(plain.Style, "none (workbook default)")
      h.assert.eq(plain["Font color"], "automatic (default)")
      h.assert.eq(plain.Borders, "none")
      wb:resize_current_column(3)
      h.assert.matches(facts("D30")["Column width"], "%(viewer%)$")

      wb = select(sess, "Dims")
      h.assert.eq(facts("A2")["Row height"], "45 pt, 3 lines")
      h.assert.eq(facts("B1")["Column width"], "20.7109 characters, 21 cells")
      -- The cursor skips hidden columns, so ask for E1 directly.
      local e1 = {}
      for _, f in ipairs(wb:presentation_facts(0, 4)) do
        e1[f[1]] = f[2]
      end
      h.assert.eq(e1["Column width"], "hidden (width 0)")

      -- The Inspector shows the section; semantic view has none.
      local insp = wait_cb(function(done)
        wb:inspect_current(done)
      end)
      h.assert.truthy(insp.presentation and #insp.presentation > 0)
      local panel = sess.inspector and sess.inspector.buf
      if panel and vim.api.nvim_buf_is_valid(panel) then
        local text = table.concat(vim.api.nvim_buf_get_lines(panel, 0, -1, false), "\n")
        h.assert.matches(text, "Presentation:")
      end
      require("specio.ui.inspector").close(sess)
      wb.presentation_override = "semantic"
      h.assert.eq(wb:presentation_facts(0, 0), nil, "semantic view has no presentation section")
      wb.presentation_override = nil
    end)
  end)

  -- Grid rows as { [excel_row] = line }, and the excel rows in screen order.
  local function grid_rows(sess)
    local by_row, order = {}, {}
    for _, l in ipairs(buf_lines(sess)) do
      local n = l:match("^%s+(%d+) │")
      if n then
        by_row[tonumber(n)] = l
        order[#order + 1] = tonumber(n)
      end
    end
    return by_row, order
  end

  local function move(wb, rows, cols)
    if rows ~= 0 then
      wb:move_rows(rows)
    end
    if cols ~= 0 then
      wb:move_cols(cols)
    end
    settle(wb)
    wb:render()
  end

  h.it("keeps source frozen rows and columns on screen while the body scrolls", function()
    with_session(nil, function(sess)
      local wb = select(sess, "FreezeBoth")
      h.assert.eq({ wb:current_abs_coords() }, { 1, 1 }, "opens at the pane's top-left cell, B2")
      local rows, order = grid_rows(sess)
      h.assert.eq(order[1], 1)
      h.assert.matches(rows[1], "^%s+1 │A1%s+┃B1%s+│", "column A frozen, then a separator")

      move(wb, 30, 20)
      rows, order = grid_rows(sess)
      h.assert.eq(order[1], 1, "row 1 stays first")
      h.assert.eq(order[2], wb.row_offset + 1, "the body follows")
      h.assert.truthy(order[2] > 2, "the body scrolled")
      local seen = {}
      for _, r in ipairs(order) do
        h.assert.falsy(seen[r], "no row is drawn twice")
        seen[r] = true
      end
      h.assert.matches(rows[1], "^%s+1 │A1%s+┃[F-Z]1 ", "column A stays, the rest scrolled")
      h.assert.matches(rows[order[#order]], "^%s+%d+ │A%d+%s+┃")
      h.assert.truthy(count_marks(sess, "^SpecioFrozenEdge$") == 1, "one edge under the band")

      -- Moving into the band does not scroll the body.
      local off = wb.row_offset
      h.assert.truthy(wb:jump_to_ref("A1"))
      settle(wb)
      h.assert.eq(wb.row_offset, off)
      h.assert.eq({ wb:current_abs_coords() }, { 0, 0 })
    end)
  end)

  h.it("freezes from the view's top-left cell and opens the body where the author left it", function()
    with_session(nil, function(sess)
      local wb = select(sess, "FreezeOrigin")
      h.assert.eq({ wb:current_abs_coords() }, { 8, 3 }, "D9")
      local _, order = grid_rows(sess)
      h.assert.eq({ order[1], order[2], order[3] }, { 5, 6, 9 }, "rows 5-6 frozen, body from 9")
      h.assert.matches(table.concat(buf_lines(sess), "\n"), "\n%s+C%s+┃%s+D ", "column C frozen")

      -- Excel cannot reach cells before the freeze; Specio suspends it to get there.
      h.assert.truthy(wb:jump_to_ref("A1"))
      settle(wb)
      wb:render()
      _, order = grid_rows(sess)
      h.assert.eq(order[1], 1)
      h.assert.matches(table.concat(buf_lines(sess), "\n"), "freeze suspended")
    end)
  end)

  h.it("freezes rows only, columns only, and never treats a split as a freeze", function()
    with_session(nil, function(sess)
      local wb = select(sess, "FreezeRows")
      move(wb, 40, 0)
      local _, order = grid_rows(sess)
      h.assert.eq({ order[1], order[2] }, { 1, 2 })
      h.assert.truthy(order[3] > 3)
      h.assert.falsy(table.concat(buf_lines(sess), "\n"):find("┃", 1, true), "no column separator")

      wb = select(sess, "FreezeCols")
      move(wb, 0, 30)
      local rows = grid_rows(sess)
      h.assert.matches(rows[1], "^%s+1 │A1%s+│B1%s+┃", "A and B frozen")

      wb = select(sess, "Split")
      h.assert.eq(wb:_freeze(), nil)
      h.assert.matches(table.concat(buf_lines(sess), "\n"), "split panes shown as one")
    end)
  end)

  h.it("reduces the frozen band on small windows and keeps every cell reachable", function()
    with_session(nil, function(sess)
      vim.o.lines = 14
      local wb = select(sess, "FreezeBoth")
      wb:render()
      local text = table.concat(buf_lines(sess), "\n")
      h.assert.matches(text, "frozen pane reduced")
      -- The freeze itself is unchanged, and rows that no longer fit the band scroll.
      h.assert.truthy(wb:_freeze() ~= nil)
      h.assert.truthy(wb:jump_to_ref("A1"))
      settle(wb)
      wb:render()
      h.assert.eq({ wb:current_abs_coords() }, { 0, 0 })
      local _, order = grid_rows(sess)
      h.assert.truthy(vim.tbl_contains(order, 1), "A1 is on screen")
      vim.o.lines = 30
      wb:render()
      h.assert.falsy(table.concat(buf_lines(sess), "\n"):find("frozen pane reduced", 1, true))
    end)
  end)

  h.it("keeps frozen rows cached while the body scrolls far away", function()
    with_session(nil, function(sess)
      local wb = select(sess, "FreezeRows")
      move(wb, 59, 0)
      h.assert.truthy(wb:_get_cached_row(0) ~= nil, "row 1 is still cached")
      h.assert.truthy(wb.pages.pinned[0], "its page is pinned")
    end)
  end)

  h.it("lays merged regions out as one cell, anchored and aligned as in the source", function()
    with_session(nil, function(sess)
      local wb = select(sess, "Merges")
      h.assert.truthy(wb:jump_to_ref("D4"))
      settle(wb)
      wb:render()
      local rows = grid_rows(sess)
      -- A1:D1 is centered across all four columns; column A is frozen, so the separator
      -- takes the boundary cell inside the title.
      h.assert.matches(rows[1], "Mer┃ed title across A1:D1")
      -- C3:E5 has no inner boundaries, and its text sits on its last row (bottom aligned).
      -- B (8), the B|C and E|F boundaries hidden by the block's fill (1 + 1), C3:E5 with no
      -- inner boundaries (8 + 1 + 8 + 1 + 8, its inner cells blank), then F (8).
      h.assert.eq(#(rows[3]:match("┃( +)│") or ""), 44, "no boundaries inside C3:E5")
      h.assert.eq(#(rows[4]:match("┃( +)│") or ""), 44)
      h.assert.matches(rows[5], "Block C3:E5")
      h.assert.matches(rows[6], "^%s+6 │Vertical┃", "A3:A6 shows on its last row")

      -- The cursor in a covered cell highlights the whole region.
      local ns = vim.api.nvim_get_namespaces()[NS]
      local active = 0
      for _, m in ipairs(vim.api.nvim_buf_get_extmarks(sess.workspace.buf, ns, 0, -1, { details = true })) do
        if m[4].hl_group == "SpecioCellActive" then
          active = active + 1
        end
      end
      h.assert.eq(active, 9, "C3:E5 is 3 x 3 cells")

      -- Copying a covered cell copies its merged cell's value, as before; the view only
      -- changes how the region is drawn.
      local copied = wait_cb(function(done)
        wb:yank_selection(done)
      end)
      h.assert.eq(copied, "Block C3:E5")
      h.assert.eq({ wb:current_abs_coords() }, { 3, 3 }, "the cursor stays on D4 itself")
    end)
  end)

  h.it("hides source-hidden rows and columns, keeping their coordinates", function()
    with_session(nil, function(sess)
      local wb = select(sess, "Hidden")
      local text = table.concat(buf_lines(sess), "\n")
      h.assert.matches(text, "\n%s+A%s+C%s+E%s+F%s", "B and D are hidden; letters are kept")
      local _, order = grid_rows(sess)
      h.assert.eq({ order[1], order[2], order[3], order[4], order[5] }, { 1, 3, 4, 5, 8 }, "rows 2, 6, 7 hidden")

      -- j and k step over hidden rows.
      h.assert.truthy(wb:jump_to_ref("A5"))
      settle(wb)
      move(wb, 1, 0)
      h.assert.eq({ wb:current_abs_coords() }, { 7, 0 }, "A5 -> A8")
      move(wb, -1, 0)
      h.assert.eq({ wb:current_abs_coords() }, { 4, 0 }, "A8 -> A5")
      move(wb, 0, 1)
      h.assert.eq({ wb:current_abs_coords() }, { 4, 2 }, "A -> C")

      -- A selection over hidden cells says how many it includes.
      wb.selection = { anchor_row = 0, anchor_col = 0 }
      h.assert.truthy(wb:jump_to_ref("F20"))
      settle(wb)
      wb:render()
      h.assert.matches(table.concat(buf_lines(sess), "\n"), "Sel A1:F20 · 3 hidden rows · 2 hidden columns")
      wb.selection = nil

      -- Jumping into a hidden cell shows hidden cells, with a notice; zh hides them again.
      h.assert.truthy(wb:jump_to_ref("B7"))
      settle(wb)
      wb:render()
      h.assert.eq({ wb:current_abs_coords() }, { 6, 1 }, "the cursor lands on B7 itself")
      text = table.concat(buf_lines(sess), "\n")
      h.assert.matches(text, "\n%s+A%s+B%s+C%s+D%s+E", "hidden columns shown")
      h.assert.matches(text, "hidden cells shown")
      -- D, row 2 and row 6; B and row 7 hold the cursor and keep their active highlight.
      h.assert.eq(count_marks(sess, "^SpecioHidden$"), 3, "revealed headers and rows are marked")
      wb:toggle_reveal_hidden(false)
      settle(wb)
      h.assert.falsy(table.concat(buf_lines(sess), "\n"):find("hidden cells shown", 1, true))
      h.assert.truthy(wb.cursor_rel_row ~= 6, "the cursor left the hidden row")
    end)
  end)

  h.it("applies viewer overrides from commands and keys, and resets to the source", function()
    local commands = require("specio.commands")
    local function run(...)
      commands.execute({ fargs = { ... } })
      local wb = require("specio.session").current().views.workbook
      settle(wb)
      wb:render()
      return table.concat(buf_lines(require("specio.session").current()), "\n")
    end
    with_session(nil, function(sess)
      vim.api.nvim_set_current_win(sess.workspace.win)
      local wb = select(sess, "Plain")
      h.assert.truthy(vim.fn.maparg("zf", "n", false, true).buffer == 1, "zf is mapped in the view")

      -- freeze B2: row 1 and column A, as Excel's Freeze Panes at B2.
      local text = run("freeze", "B2")
      h.assert.eq(wb:_freeze(), { r0 = 0, r1 = 1, c0 = 0, c1 = 1 })
      h.assert.matches(text, "┃")
      h.assert.matches(text, "viewer freeze")
      text = run("unfreeze")
      h.assert.falsy(text:find("┃", 1, true))

      -- gridlines and presentation.
      run("gridlines", "off")
      h.assert.eq(count_marks(sess, "^SpecioGridLine$"), 0)
      run("gridlines", "on")
      h.assert.truthy(count_marks(sess, "^SpecioGridLine$") > 0)
      h.assert.truthy(wb:jump_to_ref("B3"))
      settle(wb)
      text = run("presentation", "semantic")
      h.assert.matches(text, "Spreadsheet mode")
      h.assert.eq({ wb:current_abs_coords() }, { 2, 1 }, "the cursor stays on B3")
      text = run("presentation", "source")
      h.assert.matches(text, "Source view")
      h.assert.eq({ wb:current_abs_coords() }, { 2, 1 })

      -- A sheet frozen in the source: unfreeze, then reset-view brings the freeze back.
      wb = select(sess, "FreezeBoth")
      text = run("unfreeze")
      h.assert.matches(text, "unfrozen")
      h.assert.eq(wb:_freeze(), nil)
      text = run("reset-view")
      h.assert.truthy(wb:_freeze() ~= nil, "the source freeze is back")
      h.assert.falsy(text:find("unfrozen", 1, true))

      -- autofit sets a viewer width from loaded text; reset-view drops it.
      wb = select(sess, "Overflow")
      h.assert.truthy(wb:jump_to_ref("A1"))
      settle(wb)
      run("autofit")
      h.assert.truthy(wb.col_widths[0] and wb.col_widths[0] > 10, "column A fits its long text")
      run("reset-view")
      h.assert.eq(wb.col_widths[0], nil)

      -- wrap: off and back on with zw.
      wb = select(sess, "Wrap")
      h.assert.eq(wb:_row_lines(0), 6)
      run("wrap", "off")
      h.assert.eq(wb:_row_lines(0), 1)
      vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("zw", true, false, true), "x", false)
      h.assert.eq(wb:_row_lines(0), 6, "zw turns it back on")

      -- hidden: shown on request, hidden again.
      wb = select(sess, "Hidden")
      text = run("hidden", "on")
      h.assert.matches(text, "\n%s+A%s+B%s+C")
      text = run("hidden", "off")
      h.assert.matches(text, "\n%s+A%s+C%s+E")
    end)
    h.assert.eq(commands.complete("", "Specio presentation "), { "source", "compact", "semantic" })
    h.assert.eq(commands.complete("a", "Specio autofit a"), { "all" })
  end)

  h.it("selects, copies, searches and pages across frozen panes and hidden cells", function()
    with_session(nil, function(sess)
      local wb = select(sess, "FreezeBoth")
      -- A selection from the frozen corner into the scrolled body is one absolute rectangle.
      h.assert.truthy(wb:jump_to_ref("A1"))
      settle(wb)
      wb.selection = { anchor_row = 0, anchor_col = 0 }
      h.assert.truthy(wb:jump_to_ref("C40"))
      settle(wb)
      wb:render()
      h.assert.matches(table.concat(buf_lines(sess), "\n"), "Sel A1:C40")
      local copied = wait_cb(function(done)
        wb:yank_selection(done)
      end)
      local lines = vim.split(copied, "\n", { trimempty = true })
      h.assert.eq(#lines, 40)
      h.assert.eq(lines[1], "A1\tB1\tC1")
      h.assert.eq(lines[40], "A40\tB40\tC40")
      wb.selection = nil

      -- From the frozen row, j goes to row 2 and the body scrolls back to show it.
      h.assert.truthy(wb:jump_to_ref("A1"))
      settle(wb)
      wb:move_rows(1)
      settle(wb)
      h.assert.eq({ wb:current_abs_coords() }, { 1, 0 })
      h.assert.eq(wb.row_offset, 1)

      -- A page moves by the scrolling part only.
      local body_h = wb:_metrics()
      wb:scroll_page(1)
      h.assert.eq(wb.cursor_rel_row, 1 + body_h - wb:_freeze_rows(body_h).lines)

      -- Search lands in the body; the frozen band stays.
      wait_cb(function(done)
        wb:run_search_input("C35", done)
      end)
      settle(wb)
      wb:render()
      h.assert.eq({ wb:current_abs_coords() }, { 34, 2 })
      local _, order = grid_rows(sess)
      h.assert.eq(order[1], 1, "row 1 is still frozen on top")
      h.assert.truthy(vim.tbl_contains(order, 35))

      -- Hidden cells are in what a selection copies, as the status line says.
      wb = select(sess, "Hidden")
      h.assert.truthy(wb:jump_to_ref("A1"))
      settle(wb)
      wb.selection = { anchor_row = 0, anchor_col = 0 }
      h.assert.truthy(wb:jump_to_ref("C3"))
      settle(wb)
      copied = wait_cb(function(done)
        wb:yank_selection(done)
      end)
      h.assert.eq(vim.split(copied, "\n", { trimempty = true }), { "A1\tB1\tC1", "A2\tB2\tC2", "A3\tB3\tC3" })
    end)
  end)

  h.it("keeps dropped frozen columns on screen when narrowed, shows ◀ when scrolled, and lets unscrolled text cross the seam", function()
    local budget = vim.fn.fnamemodify("tests/fixtures/xlsx/budget_report.xlsx", ":p")
    config.reset()
    config.setup({ workbook = { locale = "en_US" } })
    vim.o.columns = 140
    vim.o.lines = 45
    local sess, err = wait_cb(function(done)
      specio.open({ path = budget }, done)
    end)
    h.assert.eq(err, nil)
    local ok, run_err = xpcall(function()
      local wb = sess.views.workbook
      settle(wb)
      local function hdr_line()
        local lines = buf_lines(sess)
        for i, l in ipairs(lines) do
          if l:match("^─") and lines[i + 1] then
            return lines[i + 1]
          end
        end
      end
      local function row_line(n)
        for _, l in ipairs(buf_lines(sess)) do
          if l:match("^%s+" .. n .. " ") then
            return l
          end
        end
      end
      -- Wide: A, B, C frozen; D starts scrolling; unscrolled footnote crosses the C┃D seam.
      h.assert.matches(hdr_line(), "A%s+B%s+C%s+┃%s+D")
      h.assert.falsy(hdr_line():find("◀", 1, true), "unscrolled has no left indicator")
      local note_line
      for _, l in ipairs(buf_lines(sess)) do
        if l:find("Note: each row", 1, true) then
          note_line = l
          break
        end
      end
      h.assert.truthy(note_line, "footnote row is on screen")
      h.assert.matches(note_line, "every value in this workbook is generated%.", "footnote crosses unscrolled C┃D seam")

      -- Opening the real side-split Inspector (curwin has wrap+linebreak) fires WinResized
      -- without crashing on long overflowing lines and keeps C right after ┃.
      h.assert.truthy(wb:jump_to_ref("A5"))
      settle(wb)
      wait_cb(function(done)
        wb:inspect_current(done)
      end)
      vim.api.nvim_exec_autocmds("WinResized", {})
      h.assert.matches(hdr_line(), "A%s+B%s+┃%s+C", "Inspector split shows dropped C right after ┃")
      require("specio.ui.inspector").close(sess)
      vim.api.nvim_exec_autocmds("WinResized", {})
      h.assert.matches(hdr_line(), "A%s+B%s+C%s+┃%s+D", "closing Inspector restores A, B, C frozen")

      -- Move cursor into frozen A5, then narrow (like opening the Inspector split): C leaves
      -- the frozen band and must appear right after ┃ instead of vanishing behind D, and row 2
      -- crosses the contiguous B┃C seam instead of clipping at ┃.
      h.assert.truthy(wb:jump_to_ref("A5"))
      settle(wb)
      vim.o.columns = 105
      wb:clamp_cursor()
      wb:render()
      h.assert.matches(hdr_line(), "A%s+B%s+┃%s+C%s+D", "dropped column C shows right after ┃")
      h.assert.falsy(hdr_line():find("◀", 1, true), "still unscrolled: no ◀")
      h.assert.matches(row_line(2), "Summary: synthetic operating forecast across regions", "row 2 crosses B┃C seam")

      -- Narrow further with cursor on D5 so C+D do not both fit: D stays on screen and ◀ marks C.
      h.assert.truthy(wb:jump_to_ref("D5"))
      settle(wb)
      vim.o.columns = 80
      wb:clamp_cursor()
      wb:render()
      h.assert.matches(hdr_line(), "A%s+B%s+┃◀%s*D", "◀ signals C is scrolled off to the left")

      -- Widening back restores A, B, C frozen with no duplicate column and no ◀.
      vim.o.columns = 140
      wb:clamp_cursor()
      wb:render()
      h.assert.matches(hdr_line(), "A%s+B%s+C%s+┃%s+D")
      h.assert.falsy(hdr_line():find("◀", 1, true))

      -- Scrolling right clips the footnote at the frozen seam and shows ◀; narrowing keeps that scroll.
      wb:move_cols(6) -- D -> J
      settle(wb)
      wb:render()
      h.assert.truthy(hdr_line():find("┃◀", 1, true), "scrolled right shows ◀")
      note_line = nil
      for _, l in ipairs(buf_lines(sess)) do
        if l:find("Note: each row", 1, true) then
          note_line = l
          break
        end
      end
      h.assert.truthy(note_line and note_line:find("┃", 1, true), "scrolled freeze stops footnote at the seam")
      local scrolled_off = wb.col_offset
      vim.o.columns = 105
      wb:clamp_cursor()
      h.assert.truthy(wb.col_offset >= scrolled_off, "narrowing preserves an explicit horizontal scroll")

      -- Vertical narrowing with unscrolled body pulls row_offset back so dropped frozen rows do not vanish.
      h.assert.truthy(wb:jump_to_ref("A1"))
      wb.row_offset = 4
      wb._last_freeze_rows_end = 4
      vim.o.lines = 14
      wb:clamp_cursor()
      h.assert.truthy(wb.row_offset < 4, "dropped frozen rows join the top of the scrolling body")
    end, debug.traceback)
    sess:close()
    config.reset()
    if not ok then
      error(run_err, 0)
    end
  end)

  h.it("leaves no Specio workspace behind", function()
    client_mod.reset_shared()
    h.assert.truthy(true)
  end)
end)
