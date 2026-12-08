local h = require("tests.lua.harness")
local client_mod = require("specio.core.client")
local config = require("specio.config")
local session_mod = require("specio.session")
local specio = require("specio")

local FIXTURE_CSV = vim.fn.fnamemodify("tests/fixtures/inventory.csv", ":p")
local FIXTURE_TSV = vim.fn.fnamemodify("tests/fixtures/sales.tsv", ":p")

local function wait_cb(fn, timeout_ms)
  local done = false
  local out_err, out_res
  fn(function(err, res)
    out_err = err
    out_res = res
    done = true
  end)
  local ok = vim.wait(timeout_ms or 5000, function()
    return done
  end, 10)
  h.assert.truthy(ok, "async callback timed out")
  return out_res, out_err
end

local function wait_page_loaded(tv, page_idx, timeout_ms)
  local ok = vim.wait(timeout_ms or 5000, function()
    return tv.page_cache[page_idx] ~= nil
  end, 10)
  h.assert.truthy(ok, "viewport page " .. tostring(page_idx) .. " failed to load")
end

h.describe("Phase 1: End-to-end CSV/TSV vertical slice", function()
  h.it("opens CSV, renders virtualized table, navigates, filters, sorts, searches, inspects, copies, switches raw, and jumps to source", function()
    config.reset()
    local original_bytes = table.concat(vim.fn.readfile(FIXTURE_CSV, "b"), "\n")

    local sess, err = wait_cb(function(done)
      specio.open({ path = FIXTURE_CSV }, done)
    end)
    h.assert.eq(err, nil, "opening inventory.csv should succeed")
    h.assert.eq(sess.format, "csv")
    h.assert.eq(sess.table_meta.total_rows, 7)
    h.assert.eq(sess.table_meta.total_cols, 8)
    h.assert.eq(sess.active_view, "table")

    local tv = sess.views.table
    wait_page_loaded(tv, 0)

    -- Verify rendered buffer contains title, frozen header, and leading-zero SKU 00101
    local buf_lines = vim.api.nvim_buf_get_lines(sess.workspace.buf, 0, -1, false)
    local joined = table.concat(buf_lines, "\n")
    h.assert.matches(joined, "Specio / inventory%.csv")
    h.assert.matches(joined, "TABLE")
    h.assert.matches(joined, "00101")
    h.assert.matches(joined, "Laptop Pro 14")

    -- Navigate rows & columns
    tv:move_rows(2)
    h.assert.eq(tv.cursor_row, 2)
    tv:move_cols(3)
    h.assert.eq(tv.cursor_vis_col, 3)

    -- Resize, reorder, and toggle visibility of columns
    local orig_width = tv.col_widths[3]
    tv:resize_current_column(4)
    h.assert.eq(tv.col_widths[3], orig_width + 4)
    tv:move_current_column(-1)
    h.assert.eq(tv.cursor_vis_col, 2)
    h.assert.eq(tv:current_actual_col(), 3)
    tv:reset_columns()
    h.assert.eq(tv:current_actual_col(), 2)

    -- Inspect a multiline quoted cell (row 3 = Wireless Mouse, col 7 = Notes)
    tv:jump_to_row(3)
    tv:jump_to_vis_col(7)
    local inspected, insp_err = wait_cb(function(done)
      tv:inspect_current_cell(done)
    end)
    h.assert.eq(insp_err, nil)
    h.assert.eq(inspected.column_name, "Notes")
    h.assert.matches(inspected.cell.raw, "Backordered")
    h.assert.matches(inspected.cell.raw, "Expected next month")
    h.assert.truthy(sess.inspector ~= nil, "inspector panel should be open")
    require("specio.ui.inspector").close(sess)
    h.assert.eq(sess.inspector, nil)

    -- Filter: Stock >= 45 (should match rows: Laptop 120, Monitor 84, Keyboard 210, Dock 45, Desk Mat 300 -> 5 rows)
    local fres, ferr = wait_cb(function(done)
      tv:set_filters({
        combinator = "and",
        filters = {
          { column = 3, op = "gte", value = "45", case_sensitive = false },
        },
      }, done)
    end)
    h.assert.eq(ferr, nil)
    h.assert.eq(fres.filtered_rows, 5)
    wait_page_loaded(tv, 0)

    -- Sort filtered rows by Price DESC (col 4): Laptop 1299.99 should be first!
    local _, serr = wait_cb(function(done)
      tv:set_sort({ { column = 4, direction = "desc", nulls = "last" } }, done)
    end)
    h.assert.eq(serr, nil)
    wait_page_loaded(tv, 0)
    local top_row = tv:_get_cached_row(0)
    h.assert.eq(top_row.cells[1].display, "00101")
    h.assert.eq(top_row.cells[5].display, "1299.99")

    -- Search across active filtered/sorted view
    local search_res, srch_err = wait_cb(function(done)
      tv:run_search_input("Dock", done)
    end)
    h.assert.eq(srch_err, nil)
    h.assert.eq(search_res.total_matches, 1)
    h.assert.eq(tv.cursor_row, search_res.matches[1].view_row)

    -- Range select & copy to Neovim register
    tv:jump_to_row(0)
    tv:jump_to_vis_col(0)
    tv:toggle_selection()
    tv:move_rows(1)
    tv:move_cols(1)
    local copied, copy_err = wait_cb(function(done)
      tv:yank_selection(done)
    end)
    h.assert.eq(copy_err, nil)
    h.assert.matches(copied, "00101\tLaptop Pro 14")
    h.assert.eq(vim.fn.getreg('"'), copied)
    tv:clear_selection()

    -- Switch to Raw view and back to Table view preserving filters/sort
    local sw_ok, sw_err = sess:switch_view("raw")
    h.assert.truthy(sw_ok, tostring(sw_err))
    local raw_ready = vim.wait(3000, function()
      return sess.views.raw.total_lines > 0
    end, 10)
    h.assert.truthy(raw_ready, "raw view should load lines")
    local raw_text = table.concat(vim.api.nvim_buf_get_lines(sess.workspace.buf, 0, -1, false), "\n")
    h.assert.matches(raw_text, "RAW")

    local back_ok = sess:switch_view("table")
    h.assert.truthy(back_ok)
    h.assert.eq(#sess.active_filters.filters, 1, "switching views preserves filters")
    h.assert.eq(#sess.active_sort, 1, "switching views preserves sort")

    -- Jump to original source jumps to exact line in inventory.csv
    sess:jump_to_source({ path = FIXTURE_CSV, line = 6, byte_offset = 0 })
    h.assert.eq(vim.fn.fnamemodify(vim.api.nvim_buf_get_name(0), ":p"), FIXTURE_CSV)
    h.assert.eq(vim.api.nvim_win_get_cursor(0)[1], 6)

    -- Close session cleans up
    sess:close()
    h.assert.eq(#specio.sessions(), 0)

    -- Verify original CSV file is completely untouched!
    local after_bytes = table.concat(vim.fn.readfile(FIXTURE_CSV, "b"), "\n")
    h.assert.eq(after_bytes, original_bytes, "source CSV file must remain untouched")
  end)

  h.it("opens TSV and supports multiple independent sessions simultaneously", function()
    local s1, e1 = wait_cb(function(done)
      specio.open({ path = FIXTURE_CSV, layout = "split" }, done)
    end)
    local s2, e2 = wait_cb(function(done)
      specio.open({ path = FIXTURE_TSV, layout = "float" }, done)
    end)
    h.assert.eq(e1, nil)
    h.assert.eq(e2, nil)
    h.assert.eq(s2.format, "tsv")
    h.assert.eq(s2.table_meta.total_rows, 4)
    h.assert.eq(#specio.sessions(), 2)

    wait_page_loaded(s2.views.table, 0)
    local r0 = s2.views.table:_get_cached_row(0)
    h.assert.eq(r0.cells[1].display, "0001") -- leading zeros preserved in TSV!

    specio.close({ all = true })
    h.assert.eq(#specio.sessions(), 0)
  end)

  h.it("opens unsaved Neovim buffer via :Specio without writing to disk", function()
    local buf = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, {
      "code,amount",
      "007,42",
      "008,0",
    })
    local sess, err = wait_cb(function(done)
      specio.open({ bufnr = buf }, done)
    end)
    h.assert.eq(err, nil)
    h.assert.eq(sess.source_info.kind, "buffer")
    h.assert.eq(sess.table_meta.total_rows, 2)
    wait_page_loaded(sess.views.table, 0)
    h.assert.eq(sess.views.table:_get_cached_row(0).cells[1].display, "007")
    sess:close()
    pcall(vim.api.nvim_buf_delete, buf, { force = true })
    client_mod.reset_shared()
  end)
end)
