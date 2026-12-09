-- Workbook view in source layouts (ADR-009): the sheet addressed from A1 with source widths,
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
  if opts then
    config.setup(opts)
  end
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
    h.assert.eq(workbook.width_to_cells(2.7109375), 2)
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
      h.assert.eq(wb:_source_col_width(0), 2)
      h.assert.eq(wb:_source_col_width(1), 20)
      h.assert.eq(wb:_source_col_width(2), 49)
      h.assert.eq(wb:_source_col_width(4), 0, "width 0 hides the column")
      h.assert.eq(wb:_source_col_width(5), 12, "defaultColWidth 12.71")
      -- A text cell never widens a narrow source column.
      wb:jump_to_ref("A2")
      wb:render()
      h.assert.eq(wb:_source_col_width(0), 2)
      -- Viewer resizing overrides the source width, starting from it.
      wb:resize_current_column(4)
      h.assert.eq(wb:_source_col_width(0), 6)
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
      h.assert.matches(text, "Cell: F20")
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
      local wb = select(sess, "FreezeOrigin")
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
      h.assert.matches(row_line(2), "Blocked …│occupied", "an occupied cell blocks")
      h.assert.matches(row_line(3), "Blocked …│", "a formula returning an empty string blocks")
      h.assert.matches(row_line(4), "Blocked …│", "an explicit empty string blocks")
      h.assert.matches(row_line(5), "…ght%-aligned text overflows to the left│", "right-aligned spills left")
      h.assert.matches(row_line(6), "Centered text overflows both ways")
      h.assert.matches(row_line(7), "│#########│", "a number that does not fit shows ###")
      h.assert.matches(row_line(8), "Stops at…│", "a merged region blocks")
      h.assert.matches(row_line(9), "Blank styled neighbour still allows overflow")
      h.assert.truthy(#lines[4] > 0 and lines[4]:match(" I "), "the grid continues past column D")

      -- B1 is covered by A1's text but stays its own, empty cell.
      h.assert.truthy(wb:jump_to_ref("B1"))
      wb:render()
      h.assert.eq({ wb:current_abs_coords() }, { 0, 1 })
      h.assert.matches(table.concat(buf_lines(sess), "\n"), "Cell: B1")
      local copied = wait_cb(function(done)
        wb:yank_selection(done)
      end)
      h.assert.eq(copied, "")
      h.assert.truthy(wb:jump_to_ref("A7"))
      copied = wait_cb(function(done)
        wb:yank_selection(done)
      end)
      h.assert.eq(copied, "1234567890.125", "### is display only")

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

  h.it("leaves no Specio workspace behind", function()
    client_mod.reset_shared()
    h.assert.truthy(true)
  end)
end)
