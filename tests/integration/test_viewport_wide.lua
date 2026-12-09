-- Regression: sheets and tables wider than one viewport request (500 columns, specio-core's
-- MAX_VIEWPORT_COLS) must load and render every column, not show columns past 500 as blank.
--
-- tests/fixtures/wide_600_cols.xlsx has one sheet "Wide" of 3 rows x 600 columns: row 1 holds
-- `H<col>`, row 2 `r2c<col>`, row 3 the number `<col> * 10`. It was written with
-- `build_workbook` from scripts/generate_xlsx_examples.py.
local h = require("tests.lua.harness")
local client_mod = require("specio.core.client")
local config = require("specio.config")
local specio = require("specio")

local WIDE_XLSX = vim.fn.fnamemodify("tests/fixtures/wide_600_cols.xlsx", ":p")
local WIDE_COLS = 600

local function wait_cb(fn, timeout_ms)
  local done = false
  local out_err, out_res
  fn(function(err, res)
    out_err = err
    out_res = res
    done = true
  end)
  h.assert.truthy(
    vim.wait(timeout_ms or 5000, function()
      return done
    end, 10),
    "async callback timed out"
  )
  return out_res, out_err
end

local function open(path, opts)
  config.reset()
  if opts then
    config.setup(opts)
  end
  vim.o.columns = 120
  vim.o.lines = 30
  local sess, err = wait_cb(function(done)
    specio.open({ path = path }, done)
  end)
  h.assert.eq(err, nil, "opening " .. path .. " should succeed")
  return sess
end

---Run `fn(sess)` and always close the session, so a failing assertion leaks no workspace.
local function with_session(path, fn, opts)
  local sess = open(path, opts)
  local ok, err = xpcall(fn, debug.traceback, sess)
  sess:close()
  config.reset()
  if not ok then
    error(err, 0)
  end
end

---@return integer number of SpecioLoading extmarks in the view's namespace
local function loading_marks(sess, ns_name)
  local ns = vim.api.nvim_get_namespaces()[ns_name]
  local n = 0
  local marks = vim.api.nvim_buf_get_extmarks(sess.workspace.buf, ns, 0, -1, { details = true })
  for _, m in ipairs(marks) do
    if m[4].hl_group == "SpecioLoading" then
      n = n + 1
    end
  end
  return n
end

local function wait_idle(view, pred, what)
  h.assert.truthy(
    vim.wait(5000, function()
      return view.pages:is_idle() and pred()
    end, 10),
    "timed out waiting for " .. what
  )
end

local function buffer_text(sess)
  return table.concat(vim.api.nvim_buf_get_lines(sess.workspace.buf, 0, -1, false), "\n")
end

---Write a `rows` x `cols` CSV whose header cells are `hN` and data cells `rRcN`.
local function write_wide_csv(rows, cols)
  local path = vim.fn.tempname() .. "_wide.csv"
  local lines = {}
  local header = {}
  for c = 1, cols do
    header[c] = "h" .. c
  end
  lines[1] = table.concat(header, ",")
  for r = 1, rows do
    local cells = {}
    for c = 1, cols do
      cells[c] = string.format("r%dc%d", r, c)
    end
    lines[#lines + 1] = table.concat(cells, ",")
  end
  vim.fn.writefile(lines, path)
  return path
end

h.describe("Viewports wider than one 500-column request", function()
  for _, mode in ipairs({ "semantic", "source" }) do
  h.it("Workbook view loads and renders columns past 500 (WB2 of 600, " .. mode .. ")", function()
    with_session(WIDE_XLSX, function(sess)
      local wb = sess.views.workbook
      -- Source layouts know the sheet extent once `workbook.sheet_layout` has answered.
      h.assert.truthy(vim.wait(5000, function()
        return wb:col_count() == WIDE_COLS
      end, 5), "sheet extent is known")
      wait_idle(wb, function()
        return wb:_get_cached_cell(1, 0) ~= nil
      end, "first column window")

      h.assert.truthy(wb:jump_to_ref("WB2"), "WB2 is inside the sheet")
      -- Until the second window arrives its cells are drawn as loading, never as blanks.
      h.assert.falsy(wb:_is_window_loaded(1, 599))
      h.assert.truthy(loading_marks(sess, "specio_workbook_view") > 0, "pending cells show loading")
      wait_idle(wb, function()
        return wb:_get_cached_cell(1, 599) ~= nil
      end, "second column window")
      wb:render()

      local last = wb:_get_cached_cell(1, 599)
      h.assert.eq(last.cell.display, "r2c600", "column 600 holds its own value")
      h.assert.eq(wb:_get_cached_cell(2, 599).cell.display, "6000")
      h.assert.truthy(wb.columns[600] ~= nil, "column 600 metadata is cached at its own index")
      local text = buffer_text(sess)
      h.assert.matches(text, "r2c600", "column 600 is rendered")
      h.assert.truthy(text:find("Cell: WB2", 1, true) or text:find(" WB2  │ ", 1, true), "formula bar names the selected cell")
      h.assert.eq(loading_marks(sess, "specio_workbook_view"), 0, "nothing left loading")
      -- The first window is off screen now, so it is dropped from the cache.
      h.assert.falsy(wb:_is_window_loaded(1, 0), "off-screen window is pruned")
      h.assert.eq(wb:_get_cached_cell(1, 0), nil)

      -- SF is column 500, the last of the first window: both windows are on screen and both
      -- land in the same cached rows.
      h.assert.truthy(wb:jump_to_ref("SF2"))
      wait_idle(wb, function()
        return wb:_is_window_loaded(1, 499) and wb:_is_window_loaded(1, 500)
      end, "both column windows")
      wb:render()
      h.assert.eq(wb:_get_cached_cell(1, 499).cell.display, "r2c500", "last column of window 1")
      h.assert.eq(wb:_get_cached_cell(1, 500).cell.display, "r2c501", "first column of window 2")
      text = buffer_text(sess)
      h.assert.matches(text, "r2c500.*r2c501", "both sides of the window edge are rendered")
      h.assert.eq(loading_marks(sess, "specio_workbook_view"), 0, "nothing left loading")
    end, { workbook = { presentation = mode } })
  end)
  end

  h.it("Table view loads and renders columns past 500 (column 600 of 600)", function()
    local path = write_wide_csv(3, WIDE_COLS)
    with_session(path, function(sess)
      local tv = sess.views.table
      wait_idle(tv, function()
        return tv:_get_cached_row(0) ~= nil
      end, "first column window")

      tv:jump_to_vis_col(WIDE_COLS - 1)
      h.assert.falsy(tv:_is_window_loaded(0, WIDE_COLS - 1))
      h.assert.truthy(loading_marks(sess, "specio_table_view") > 0, "pending cells show loading")
      wait_idle(tv, function()
        local row = tv:_get_cached_row(0)
        return row ~= nil and row.cells[WIDE_COLS] ~= nil
      end, "second column window")
      tv:render()

      local row = tv:_get_cached_row(0)
      h.assert.eq(row.cells[WIDE_COLS].display, "r1c600", "column 600 holds its own value")
      h.assert.eq(tv:_get_cached_row(2).cells[WIDE_COLS].display, "r3c600")
      local text = buffer_text(sess)
      h.assert.matches(text, "r1c600", "column 600 is rendered")
      h.assert.falsy(text:find("∅", 1, true), "no cell is shown as missing")
      h.assert.eq(loading_marks(sess, "specio_table_view"), 0, "nothing left loading")
      -- The first window is off screen now, so it is dropped from the cache.
      h.assert.falsy(tv:_is_window_loaded(0, 0), "off-screen window is pruned")
      h.assert.eq(row.cells[1], nil)

      -- Column 500 is the last of the first window: both windows are on screen and both land
      -- in the same cached rows.
      tv:jump_to_vis_col(499)
      wait_idle(tv, function()
        return tv:_is_window_loaded(0, 499) and tv:_is_window_loaded(0, 500)
      end, "both column windows")
      tv:render()
      row = tv:_get_cached_row(0)
      h.assert.eq(row.cells[500].display, "r1c500", "last column of window 1")
      h.assert.eq(row.cells[501].display, "r1c501", "first column of window 2")
      text = buffer_text(sess)
      h.assert.matches(text, "r1c500.*r1c501", "both sides of the window edge are rendered")
      h.assert.eq(loading_marks(sess, "specio_table_view"), 0, "nothing left loading")
    end)
    os.remove(path)
  end)

  h.it("leaves no Specio workspace behind", function()
    h.assert.eq(#require("specio.session").list(), 0)
    client_mod.reset_shared()
  end)
end)
