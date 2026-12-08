local h = require("tests.lua.harness")
local client_mod = require("specio.core.client")
local config = require("specio.config")
local inspector = require("specio.ui.inspector")
local specio = require("specio")

local API_JSON = vim.fn.fnamemodify("examples/api_response.json", ":p")
local CATALOG_JSON = vim.fn.fnamemodify("examples/catalog_items.json", ":p")
local AUDIT_JSONL = vim.fn.fnamemodify("examples/audit_events.jsonl", ":p")
local ORDERS_CSV = vim.fn.fnamemodify("examples/ecommerce_orders.csv", ":p")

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

h.describe("Navigation enhancements: Shift+Arrows pagination & jump-to-row", function()
  h.it("supports page scrolling, horizontal column paging, and :Specio goto <row>", function()
    config.reset()
    local sess, err = wait_cb(function(done)
      specio.open({ path = ORDERS_CSV }, done)
    end)
    h.assert.eq(err, nil)

    local tv = sess.views.table
    h.assert.truthy(vim.wait(3000, function() return tv.page_cache[0] ~= nil end, 10))

    -- Page down / up (Shift+Down / Shift+Up handlers)
    tv:scroll_page(1.0)
    h.assert.truthy(tv.cursor_row > 0, "scroll_page(1.0) should advance cursor_row")
    local after_down = tv.cursor_row
    tv:scroll_page(-1.0)
    h.assert.truthy(tv.cursor_row < after_down, "scroll_page(-1.0) should move cursor_row back")

    -- Horizontal column paging (Shift+Right / Shift+Left handlers)
    tv:scroll_cols_page(1)
    h.assert.truthy(tv.cursor_vis_col > 0, "scroll_cols_page(1) should advance column")
    tv:scroll_cols_page(-1)
    h.assert.eq(tv.cursor_vis_col, 0)

    -- `:Specio goto 20` jumps directly to 1-based row 20 (0-based index 19)
    dofile("plugin/specio.lua")
    vim.cmd("Specio goto 20")
    h.assert.eq(tv.cursor_row, 19)

    sess:close()
  end)
end)

h.describe("Phase 2: End-to-end JSON and JSONL vertical slice", function()
  h.it("explores nested JSON in Tree view, auto-expands deep search matches, inspects, copies paths, and jumps to source", function()
    local original_bytes = table.concat(vim.fn.readfile(API_JSON, "b"), "\n")

    local sess, err = wait_cb(function(done)
      specio.open({ path = API_JSON }, done)
    end)
    h.assert.eq(err, nil, "opening api_response.json should succeed")
    h.assert.eq(sess.format, "json")
    h.assert.eq(sess.active_view, "tree")
    h.assert.eq(sess.tree_meta.duplicate_key_count, 1)
    h.assert.eq(sess.tree_meta.precision_warning_count, 1)

    local tr = sess.views.tree
    -- Wait for initial depth=1 auto-expansion
    h.assert.truthy(
      vim.wait(3000, function() return #tr.visible_rows > 1 end, 10),
      "root should auto-expand to depth 1"
    )

    local rendered = table.concat(vim.api.nvim_buf_get_lines(sess.workspace.buf, 0, -1, false), "\n")
    h.assert.matches(rendered, "Specio / api_response%.json")
    h.assert.matches(rendered, "TREE")
    h.assert.matches(rendered, "workspace")

    -- Deep structural search inside collapsed subtree (`workspace.feature_flags["tilde~escape"]`)
    local sres, serr = wait_cb(function(done)
      tr:run_search_input("RFC 6901", done)
    end)
    h.assert.eq(serr, nil)
    h.assert.eq(sres.total_matches, 1)

    local cur = tr:current_node()
    h.assert.truthy(cur ~= nil)
    h.assert.eq(cur.pointer, "/workspace/feature_flags/tilde~0escape")
    h.assert.eq(cur.jsonpath, '$.workspace.feature_flags["tilde~escape"]')

    -- Copy JSON Pointer and JSONPath
    tr:yank_path(false)
    h.assert.eq(vim.fn.getreg('"'), "/workspace/feature_flags/tilde~0escape")
    tr:yank_path(true)
    h.assert.eq(vim.fn.getreg('"'), '$.workspace.feature_flags["tilde~escape"]')

    -- Inspect node opens adaptive Node Inspector
    local insp, ierr = wait_cb(function(done)
      tr:inspect_current(done)
    end)
    h.assert.eq(ierr, nil)
    h.assert.eq(insp.raw_value, "RFC 6901 pointer test")
    h.assert.truthy(sess.inspector ~= nil)
    inspector.close(sess)

    -- Recursive expand and collapse all work cleanly
    tr:jump_to_row(0)
    local exp_res, eerr = wait_cb(function(done)
      tr:expand_recursive_current(4, done)
    end)
    h.assert.eq(eerr, nil)
    h.assert.truthy(#exp_res.groups >= 3)
    local expanded_count = #tr.visible_rows
    tr:collapse_all()
    h.assert.truthy(#tr.visible_rows < expanded_count)

    -- Jump to source navigates to exact line in api_response.json
    sess:jump_to_source({ path = API_JSON, line = 6, byte_offset = 0 })
    h.assert.eq(vim.fn.fnamemodify(vim.api.nvim_buf_get_name(0), ":p"), API_JSON)
    h.assert.eq(vim.api.nvim_win_get_cursor(0)[1], 6)

    sess:close()
    local after_bytes = table.concat(vim.fn.readfile(API_JSON, "b"), "\n")
    h.assert.eq(after_bytes, original_bytes, "JSON source file must remain untouched")
  end)

  h.it("switches homogeneous JSON array of objects seamlessly between Tree and Table views", function()
    local sess, err = wait_cb(function(done)
      specio.open({ path = CATALOG_JSON }, done)
    end)
    h.assert.eq(err, nil)
    h.assert.eq(sess.active_view, "tree")
    h.assert.truthy(vim.tbl_contains(sess.available_views, "table"))

    -- Switch to Table view and filter price > 200
    local ok = sess:switch_view("table")
    h.assert.truthy(ok)
    local tv = sess.views.table
    h.assert.truthy(vim.wait(3000, function() return tv.page_cache[0] ~= nil end, 10))

    local fres, ferr = wait_cb(function(done)
      tv:set_filters({
        combinator = "and",
        filters = { { column = 3, op = "gt", value = "200" } },
      }, done)
    end)
    h.assert.eq(ferr, nil)
    h.assert.eq(fres.filtered_rows, 3) -- Laptop 1299.99, Monitor 549.50, Headphones 249.00

    sess:close()
  end)

  h.it("opens JSONL in Table view with malformed record isolation and inspects focused record in Tree view", function()
    local sess, err = wait_cb(function(done)
      specio.open({ path = AUDIT_JSONL }, done)
    end)
    h.assert.eq(err, nil)
    h.assert.eq(sess.format, "jsonl")
    h.assert.eq(sess.active_view, "table")
    h.assert.eq(sess.table_meta.total_rows, 10)
    h.assert.eq(sess.table_meta.ragged_rows, 1) -- 1 malformed line isolated!

    local tv = sess.views.table
    h.assert.truthy(vim.wait(3000, function() return tv.page_cache[0] ~= nil end, 10))

    -- Focus row 6 (0-based = line 7 upstream timeout with nested `upstream` object) and switch to Tree view!
    tv:jump_to_row(6)
    local sw_ok = sess:switch_view("tree")
    h.assert.truthy(sw_ok)

    local tr = sess.views.tree
    h.assert.truthy(
      vim.wait(3000, function()
        return sess.jsonl_record_index == 6 and #tr.visible_rows > 1
      end, 10),
      "Tree view should load focused JSONL record #7"
    )

    -- Step backward to record 4 (malformed line 5) -> renders Invalid node without crashing
    local rec_res, rerr = wait_cb(function(done)
      tr:select_jsonl_record({ record_index = 4 }, done)
    end)
    h.assert.eq(rerr, nil)
    h.assert.eq(rec_res.tree_meta.root_kind, "invalid")

    sess:close()
    client_mod.reset_shared()
  end)
end)
