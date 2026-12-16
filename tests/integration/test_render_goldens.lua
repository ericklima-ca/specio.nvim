-- Render goldens pin the contents, extmarks and cursor at fixed editor sizes.
-- Update deliberately and review the diff. See docs/development.md.
--   SPECIO_UPDATE_GOLDENS=1 ./scripts/test_nvim.sh tests/integration/test_render_goldens.lua

local h = require("tests.lua.harness")
local snap = require("tests.lua.snapshot")
local client_mod = require("specio.core.client")
local config = require("specio.config")
local specio = require("specio")

local function abs(path)
  return vim.fn.fnamemodify(path, ":p")
end

local REPORT_XLSX = abs("examples/financial_report.xlsx")
local INVENTORY_CSV = abs("tests/fixtures/inventory.csv")
local EDGE_CSV = abs("examples/edge_cases.csv")
local TX50K_CSV = abs("examples/transactions_50k.csv")

local WB_NS = "specio_workbook_view"
local TABLE_NS = "specio_table_view"

local function wait_cb(fn, timeout_ms)
  local done = false
  local out_err, out_res
  fn(function(err, res)
    out_err = err
    out_res = res
    done = true
  end)
  h.assert.truthy(vim.wait(timeout_ms or 10000, function()
    return done
  end, 5), "async callback timed out")
  h.assert.eq(out_err, nil, "async operation failed")
  return out_res
end

local function ensure_tx50k()
  if vim.fn.filereadable(TX50K_CSV) ~= 1 then
    dofile("scripts/generate_large_example.lua")
  end
  h.assert.eq(vim.fn.filereadable(TX50K_CSV), 1, "transactions_50k.csv fixture must exist")
end

---Open at a fixed size. Workbook goldens pin semantic presentation. The source layout and
---ADR-008 formatting guarantees are exercised in test_workbook_source.lua.
local function open(path, cols, lines, opts)
  config.reset()
  config.setup(
    vim.tbl_deep_extend("force", { ui = { layout = "tab" }, workbook = { presentation = "semantic" } }, opts or {})
  )
  snap.set_editor_size(cols, lines)
  return wait_cb(function(done)
    specio.open({ path = path }, done)
  end)
end

local function close(sess)
  if sess and not sess.closed then
    sess:close()
  end
  config.reset()
end

---Open a session, run `fn(sess)`, and always close the session, even when an assertion fails,
---so one failing golden does not leak a workspace into the next scenario.
local function with_session(path, cols, lines, opts, fn)
  local sess = open(path, cols, lines, opts)
  local ok, err = xpcall(fn, debug.traceback, sess)
  close(sess)
  if not ok then
    error(err, 0)
  end
end

---Wait until every row the view currently shows is cached and no page request is in flight.
local function settle(view, first_visible_row)
  h.assert.truthy(vim.wait(10000, function()
    return view.pages:is_idle() and view:_get_cached_row(first_visible_row) ~= nil
  end, 5), "viewport pages did not settle")
end

local function settle_workbook(wb)
  if wb:row_count() > 0 then
    settle(wb, wb.row_offset)
  end
  wb:render()
end

local function settle_table(tv)
  if tv:row_count() > 0 then
    settle(tv, tv.row_offset)
  end
  tv:render()
end

local function golden_workbook(name, sess)
  settle_workbook(sess.views.workbook)
  snap.assert_golden("workbook/" .. name, snap.capture(sess.workspace, WB_NS))
end

local function golden_table(name, sess)
  settle_table(sess.views.table)
  snap.assert_golden("table/" .. name, snap.capture(sess.workspace, TABLE_NS))
end

h.describe("Render goldens: Workbook view (current presentation)", function()
  h.it("Sales sheet, initial render at 80x24", function()
    with_session(REPORT_XLSX, 80, 24, nil, function(sess)
      golden_workbook("sales_initial_80x24", sess)
    end)
  end)

  h.it("Sales sheet, formula cell E2 in the formula bar at 80x24", function()
    with_session(REPORT_XLSX, 80, 24, nil, function(sess)
      local wb = sess.views.workbook
      settle_workbook(wb)
      h.assert.truthy(wb:jump_to_ref("E2"))
      golden_workbook("sales_formula_e2_80x24", sess)
      h.assert.truthy(wb:jump_to_ref("E10")) -- cached #DIV/0! error
      golden_workbook("sales_error_e10_80x24", sess)
    end)
  end)

  h.it("Sales sheet, search matches and range selection at 120x30", function()
    with_session(REPORT_XLSX, 120, 30, nil, function(sess)
      local wb = sess.views.workbook
      settle_workbook(wb)
      wait_cb(function(done)
        wb:run_search_input("Accessories", done)
      end)
      h.assert.truthy(wb:jump_to_ref("A2"))
      wb:toggle_selection()
      h.assert.truthy(wb:jump_to_ref("C4"))
      golden_workbook("sales_search_selection_120x30", sess)
    end)
  end)

  h.it("Sales sheet, widened and narrowed column overrides at 80x24", function()
    with_session(REPORT_XLSX, 80, 24, nil, function(sess)
      local wb = sess.views.workbook
      settle_workbook(wb)
      h.assert.truthy(wb:jump_to_ref("A1"))
      wb:resize_current_column(8)
      h.assert.truthy(wb:jump_to_ref("B1"))
      wb:resize_current_column(-4)
      golden_workbook("sales_resized_columns_80x24", sess)
    end)
  end)

  h.it("Sales sheet, narrow window with horizontal scroll at 40x16", function()
    with_session(REPORT_XLSX, 40, 16, nil, function(sess)
      local wb = sess.views.workbook
      settle_workbook(wb)
      golden_workbook("sales_narrow_40x16", sess)
      wb:scroll_cols_page(1)
      golden_workbook("sales_narrow_scrolled_40x16", sess)
    end)
  end)

  h.it("Sales sheet with ASCII glyphs (ui.icons = false) at 80x24", function()
    with_session(REPORT_XLSX, 80, 24, { ui = { icons = false } }, function(sess)
      local wb = sess.views.workbook
      settle_workbook(wb)
      h.assert.truthy(wb:jump_to_ref("E9"))
      golden_workbook("sales_ascii_80x24", sess)
    end)
  end)

  h.it("Expenses sheet with negative variances at 100x24", function()
    with_session(REPORT_XLSX, 100, 24, nil, function(sess)
      local wb = sess.views.workbook
      settle_workbook(wb)
      wait_cb(function(done)
        wb:select_sheet(1, done)
      end)
      h.assert.truthy(wb:jump_to_ref("E3"))
      golden_workbook("expenses_100x24", sess)
    end)
  end)

  h.it("OffsetSummary sheet: offset used range, merges, uncached formula at 100x24", function()
    with_session(REPORT_XLSX, 100, 24, nil, function(sess)
      local wb = sess.views.workbook
      settle_workbook(wb)
      wait_cb(function(done)
        wb:select_sheet(2, done)
      end)
      golden_workbook("offset_summary_100x24", sess)
      h.assert.truthy(wb:jump_to_ref("D3")) -- covered cell of merge C3:F3
      golden_workbook("offset_summary_covered_d3_100x24", sess)
      h.assert.truthy(wb:jump_to_ref("F9")) -- formula without a cached value
      golden_workbook("offset_summary_uncached_f9_100x24", sess)
    end)
  end)

  h.it("EmptyNotes sheet: empty state at 80x24", function()
    with_session(REPORT_XLSX, 80, 24, nil, function(sess)
      local wb = sess.views.workbook
      settle_workbook(wb)
      wait_cb(function(done)
        wb:select_sheet(3, done)
      end)
      golden_workbook("empty_notes_80x24", sess)
    end)
  end)
end)

h.describe("Render goldens: Table view (current presentation)", function()
  h.it("inventory.csv, initial render at 80x24", function()
    with_session(INVENTORY_CSV, 80, 24, nil, function(sess)
      golden_table("inventory_initial_80x24", sess)
    end)
  end)

  h.it("inventory.csv, sorted and filtered at 120x30", function()
    with_session(INVENTORY_CSV, 120, 30, nil, function(sess)
      local tv = sess.views.table
      settle_table(tv)
      wait_cb(function(done)
        tv:set_sort({ { column = 4, direction = "desc", nulls = "last" } }, done)
      end)
      wait_cb(function(done)
        tv:set_filters({
          combinator = "and",
          filters = { { column = 2, op = "eq", value = "Electronics", case_sensitive = false } },
        }, done)
      end)
      golden_table("inventory_sorted_filtered_120x30", sess)
    end)
  end)

  h.it("inventory.csv, search matches and range selection at 80x24", function()
    with_session(INVENTORY_CSV, 80, 24, nil, function(sess)
      local tv = sess.views.table
      settle_table(tv)
      wait_cb(function(done)
        tv:run_search_input("Electronics", done)
      end)
      tv:jump_to_row(1)
      tv:jump_to_vis_col(1)
      tv:toggle_selection()
      tv:jump_to_row(3)
      tv:jump_to_vis_col(3)
      golden_table("inventory_search_selection_80x24", sess)
    end)
  end)

  h.it("inventory.csv, hidden, reordered and resized columns at 80x24", function()
    with_session(INVENTORY_CSV, 80, 24, nil, function(sess)
      local tv = sess.views.table
      settle_table(tv)
      tv:toggle_column_visibility(2) -- hide Category
      tv:jump_to_vis_col(0)
      tv:move_current_column(1) -- swap SKU and Product
      tv:resize_current_column(6)
      golden_table("inventory_columns_customized_80x24", sess)
    end)
  end)

  h.it("inventory.csv, narrow window with horizontal scroll at 40x16", function()
    with_session(INVENTORY_CSV, 40, 16, nil, function(sess)
      local tv = sess.views.table
      settle_table(tv)
      golden_table("inventory_narrow_40x16", sess)
      tv:scroll_cols_page(1)
      golden_table("inventory_narrow_scrolled_40x16", sess)
    end)
  end)

  h.it("inventory.csv with ASCII glyphs (ui.icons = false) at 80x24", function()
    with_session(INVENTORY_CSV, 80, 24, { ui = { icons = false } }, function(sess)
      golden_table("inventory_ascii_80x24", sess)
    end)
  end)

  h.it("edge_cases.csv: empty, null, missing and Unicode cells at 120x30", function()
    with_session(EDGE_CSV, 120, 30, nil, function(sess)
      golden_table("edge_cases_120x30", sess)
    end)
  end)

  h.it("transactions_50k.csv: jump to the last row at 120x30", function()
    ensure_tx50k()
    with_session(TX50K_CSV, 120, 30, nil, function(sess)
      local tv = sess.views.table
      settle_table(tv)
      tv:jump_to_row(tv:row_count() - 1)
      golden_table("transactions_50k_last_row_120x30", sess)
    end)
  end)

  h.it("Dataset Mode projection of Sales!A1:G8 at 100x24", function()
    with_session(REPORT_XLSX, 100, 24, nil, function(sess)
      local wb = sess.views.workbook
      settle_workbook(wb)
      wait_cb(function(done)
        wb:project_dataset({ range_ref = "A1:G8", has_header = true }, done)
      end)
      h.assert.eq(sess.active_view, "table")
      golden_table("dataset_sales_a1_g8_100x24", sess)
    end)
  end)

  h.it("leaves no Specio workspace behind", function()
    h.assert.eq(#require("specio.session").list(), 0)
    client_mod.reset_shared()
  end)
end)

h.describe("Render goldens: Tree, Events and Raw", function()
  h.it("JSON Tree with indentation and a selected node at 80x24", function()
    with_session(abs("examples/api_response.json"), 80, 24, nil, function(sess)
      local tree = sess.views.tree
      h.assert.truthy(vim.wait(5000, function() return #tree.visible_rows > 1 end, 5))
      tree:jump_to_row(3)
      snap.assert_golden("tree/json_80x24", snap.capture(sess.workspace, "specio_tree_view"))
    end)
  end)

  h.it("Event Stream with an error and collapsed stack trace at 100x25", function()
    with_session(abs("examples/application.log"), 100, 25, nil, function(sess)
      local events = sess.views.events
      h.assert.truthy(vim.wait(5000, function() return events:get_cached_event(6) ~= nil end, 5))
      events:jump_to_row(6)
      snap.assert_golden("events/application_100x25", snap.capture(sess.workspace, "specio_events_view"))
    end)
  end)

  h.it("Raw JSON in a narrow ASCII window at 40x16", function()
    with_session(abs("examples/api_response.json"), 40, 16, { ui = { icon_style = "ascii" } }, function(sess)
      h.assert.truthy(sess:switch_view("raw"))
      local raw = sess.views.raw
      h.assert.truthy(vim.wait(5000, function() return #raw.cached_lines > 0 end, 5))
      raw:render()
      snap.assert_golden("raw/json_40x16", snap.capture(sess.workspace, "specio_raw_view"))
    end)
  end)
end)

h.describe("Render goldens: Log Analytics", function()
  h.it("renders the wide dashboard, severity distribution and error rankings", function()
    with_session(abs("examples/application.log"), 112, 26, nil, function(sess)
      h.assert.truthy(sess:switch_view("analytics"))
      local analytics = sess.views.analytics
      h.assert.truthy(vim.wait(5000, function() return analytics.chart ~= nil end, 5))
      snap.assert_golden("analytics/dashboard_112x26", snap.capture(sess.workspace, "specio_analytics"))
    end)
  end)

  h.it("stacks panels with compact axes and ASCII glyphs on narrow windows", function()
    with_session(abs("examples/application.log"), 55, 24, { ui = { icon_style = "ascii" } }, function(sess)
      h.assert.truthy(sess:switch_view("analytics"))
      local analytics = sess.views.analytics
      h.assert.truthy(vim.wait(5000, function() return analytics.chart ~= nil end, 5))
      snap.assert_golden("analytics/dashboard_ascii_55x24", snap.capture(sess.workspace, "specio_analytics"))
    end)
  end)
end)
