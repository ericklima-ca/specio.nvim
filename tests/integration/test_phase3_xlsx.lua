local h = require("tests.lua.harness")
local client_mod = require("specio.core.client")
local inspector = require("specio.ui.inspector")
local specio = require("specio")

local REPORT_XLSX = vim.fn.fnamemodify("examples/financial_report.xlsx", ":p")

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

h.describe("Phase 3: End-to-end XLSX Workbook vertical slice", function()
  h.it("opens multi-sheet workbook, inspects formulas, navigates offset coordinates, exports, and projects Dataset Mode", function()
    local rf = assert(io.open(REPORT_XLSX, "rb"))
    local before_bytes = rf:read("*a")
    rf:close()

    -- This flow pins the `semantic` presentation (merge glyphs, used-range coordinates);
    -- test_workbook_source.lua covers the same operations in source layouts.
    require("specio.config").setup({ workbook = { presentation = "semantic" } })
    local sess, err = wait_cb(function(done)
      specio.open({ path = REPORT_XLSX }, done)
    end)
    h.assert.eq(err, nil, "opening financial_report.xlsx should succeed")
    h.assert.eq(sess.format, "xlsx")
    h.assert.eq(sess.active_view, "workbook")
    h.assert.eq(sess.workbook_meta.sheet_count, 4)
    h.assert.eq(sess.workbook_meta.active_sheet_name, "Sales")

    local wb = sess.views.workbook
    h.assert.truthy(vim.wait(3000, function() return wb.pages:has_page(0) end, 10))

    -- Jump directly to formula cell E2 (`=C2*D2`, cached 119880) and inspect
    h.assert.truthy(wb:jump_to_ref("E2"))
    local abs_r, abs_c = wb:current_abs_coords()
    h.assert.eq(abs_r, 1)
    h.assert.eq(abs_c, 4)

    -- Formula bar renders formula preview for E2
    local buf_lines = vim.api.nvim_buf_get_lines(sess.workspace.buf, 0, -1, false)
    local joined = table.concat(buf_lines, "\n")
    h.assert.matches(joined, "WORKBOOK")
    h.assert.matches(joined, "fx: =C2%*D2")
    h.assert.matches(joined, "%[ Sales %]")

    local insp, ierr = wait_cb(function(done)
      wb:inspect_current(done)
    end)
    h.assert.eq(ierr, nil)
    h.assert.eq(insp.full_ref, "Sales!E2")
    h.assert.eq(insp.formula, "=C2*D2")
    h.assert.eq(insp.is_cached_formula_result, true)
    h.assert.eq(insp.cell.raw, "119880")
    h.assert.truthy(sess.inspector ~= nil)
    inspector.close(sess)

    -- Search formulas finds `SUM(E2:E8)` at E9
    local sres, serr = wait_cb(function(done)
      wb:run_search_input("SUM(E2:E8)", done)
    end)
    h.assert.eq(serr, nil)
    h.assert.eq(sres.total_matches, 1)
    h.assert.eq(sres.matches[1].cell_ref, "E9")

    -- Range selection & export to CSV (inline)
    wb:jump_to_ref("A1")
    wb:toggle_selection()
    wb:jump_to_ref("E3")
    local exp_res, eerr = wait_cb(function(done)
      wb:export_range("csv", wb:selection_bounds_abs(), false, nil, done)
    end)
    h.assert.eq(eerr, nil)
    h.assert.matches(exp_res.content, "Laptop Pro 14")
    h.assert.matches(exp_res.content, "119880")
    wb:toggle_selection()

    -- Enter Dataset Mode on A1:G8 -> Table view with filtering & sorting!
    local ds_snap, ds_err = wait_cb(function(done)
      wb:project_dataset({ range_ref = "A1:G8", has_header = true }, done)
    end)
    h.assert.eq(ds_err, nil)
    h.assert.eq(sess.active_view, "table")
    h.assert.eq(ds_snap.table_meta.total_rows, 7)

    local tv = sess.views.table
    h.assert.truthy(vim.wait(3000, function() return tv.pages:has_page(0) end, 10))
    local fres, ferr = wait_cb(function(done)
      tv:set_filters({
        combinator = "and",
        filters = { { column = 4, op = "gt", value = "20000" } },
      }, done)
    end)
    h.assert.eq(ferr, nil)
    h.assert.eq(fres.filtered_rows, 2) -- Laptop 119880, Monitor 20958

    -- Switch back to Workbook Spreadsheet Mode (`W`)
    h.assert.truthy(sess:switch_view("workbook"))
    h.assert.eq(sess.active_view, "workbook")

    -- Switch to Sheet 3 ("OffsetSummary", 0-based index 2) -> loads lazily and preserves C3:F9 coords + merged regions!
    local s3, s3err = wait_cb(function(done)
      wb:select_sheet(2, done)
    end)
    h.assert.eq(s3err, nil)
    h.assert.eq(s3.workbook_meta.active_sheet_name, "OffsetSummary")
    h.assert.eq(s3.workbook_meta.sheets[3].range_ref, "C3:F9")
    h.assert.eq(s3.workbook_meta.sheets[3].merged_count, 2)
    h.assert.truthy(vim.wait(3000, function() return wb.pages:has_page(0) end, 10))

    -- Jump onto covered merged cell D3 (inside horizontal merge C3:F3) and inspect anchor value
    h.assert.truthy(wb:jump_to_ref("D3"))
    local m_insp, m_err = wait_cb(function(done)
      wb:inspect_current(done)
    end)
    h.assert.eq(m_err, nil)
    h.assert.eq(m_insp.cell.raw, "Q4 Executive Summary")
    h.assert.eq(m_insp.merge.range_ref, "C3:F3")
    h.assert.eq(m_insp.merge.anchor_ref, "C3")
    h.assert.eq(m_insp.merge.is_anchor, false)
    inspector.close(sess)

    local s3_text = table.concat(vim.api.nvim_buf_get_lines(sess.workspace.buf, 0, -1, false), "\n")
    h.assert.matches(s3_text, "C3:F9")
    h.assert.matches(s3_text, "2 merged")
    h.assert.matches(s3_text, "←")
    h.assert.matches(s3_text, "↑")
    h.assert.matches(s3_text, "=F8%*1%.15") -- Uncached formula cell F9 rendered visibly!

    -- Switch to Sheet 4 ("EmptyNotes") -> renders empty state cleanly
    local s4, s4err = wait_cb(function(done)
      wb:select_sheet(3, done)
    end)
    h.assert.eq(s4err, nil)
    h.assert.eq(s4.workbook_meta.sheets[4].is_empty, true)

    sess:close()
    require("specio.config").reset()

    -- Verify original .xlsx workbook was NEVER modified!
    local af = assert(io.open(REPORT_XLSX, "rb"))
    local after_bytes = af:read("*a")
    af:close()
    h.assert.eq(after_bytes, before_bytes, "original .xlsx workbook must remain untouched")

    client_mod.reset_shared()
  end)
end)
