local h = require("tests.lua.harness")
local client_mod = require("specio.core.client")
local config = require("specio.config")
local grid_style = require("specio.ui.grid.style")
local session_mod = require("specio.session")
local specio = require("specio")

local FIXTURE_CSV = vim.fn.fnamemodify("tests/fixtures/inventory.csv", ":p")
local FIXTURE_TSV = vim.fn.fnamemodify("tests/fixtures/sales.tsv", ":p")
local API_JSON = vim.fn.fnamemodify("examples/api_response.json", ":p")
local PRES_XLSX = vim.fn.fnamemodify("tests/fixtures/xlsx/presentation.xlsx", ":p")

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

local function wait_table_page(tv, page_idx)
  h.assert.truthy(vim.wait(5000, function()
    return tv.pages:has_page(page_idx)
  end, 10), "table page did not load")
end

local function reset_editor()
  specio.close({ all = true })
  config.reset()
  vim.cmd("silent! tabonly!")
  vim.cmd("silent! only!")
  local fresh = vim.api.nvim_create_buf(true, false)
  vim.api.nvim_win_set_buf(0, fresh)
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if b ~= fresh and vim.api.nvim_buf_is_valid(b) then
      pcall(vim.api.nvim_buf_delete, b, { force = true })
    end
  end
end

h.describe("Workspace persistence, first-class buffers, switcher, and lifecycle", function()
  h.it("supports `current` layout, listed hidden buffers, and window option save/restore", function()
    reset_editor()
    local win = vim.api.nvim_get_current_win()
    local orig_buf = vim.api.nvim_get_current_buf()
    local tabs_before = #vim.api.nvim_list_tabpages()

    vim.wo[win].number = true
    vim.wo[win].relativenumber = true
    vim.wo[win].signcolumn = "yes"
    vim.wo[win].wrap = true

    local sess, err = wait_cb(function(done)
      specio.open({ path = FIXTURE_CSV }, done)
    end)
    h.assert.eq(err, nil)
    wait_table_page(sess.views.table, 0)

    -- Opened in-place as a listed, hidden-persistent buffer with Specio window options.
    h.assert.eq(#vim.api.nvim_list_tabpages(), tabs_before)
    h.assert.eq(vim.api.nvim_get_current_win(), win)
    h.assert.eq(vim.api.nvim_get_current_buf(), sess.buf)
    h.assert.eq(vim.bo[sess.buf].buflisted, true)
    h.assert.eq(vim.bo[sess.buf].bufhidden, "hide")
    h.assert.eq(vim.api.nvim_buf_get_name(sess.buf), "specio://inventory.csv")
    h.assert.eq(vim.wo[win].number, false)
    h.assert.eq(vim.wo[win].signcolumn, "no")
    h.assert.eq(vim.wo[win].wrap, false)

    -- Switch to a normal file in the same window -> Specio stays alive, window options restored!
    local other_buf = vim.api.nvim_create_buf(true, false)
    vim.api.nvim_buf_set_lines(other_buf, 0, -1, false, { "line 1", "line 2", "line 3" })
    vim.api.nvim_win_set_buf(win, other_buf)

    h.assert.eq(sess.closed, false)
    h.assert.eq(sess:is_visible(), false)
    h.assert.eq(#specio.sessions(), 1)
    h.assert.eq(vim.api.nvim_buf_is_valid(sess.buf), true)
    h.assert.eq(vim.wo[win].number, true)
    h.assert.eq(vim.wo[win].relativenumber, true)
    h.assert.eq(vim.wo[win].signcolumn, "yes")
    h.assert.eq(vim.wo[win].wrap, true)

    -- Return via native buffer switching -> Specio window options re-applied, buffer visible!
    vim.cmd("buffer " .. sess.buf)
    h.assert.eq(vim.api.nvim_get_current_buf(), sess.buf)
    h.assert.eq(sess:is_visible(), true)
    h.assert.eq(sess:active_window(), win)
    h.assert.eq(vim.wo[win].number, false)
    h.assert.eq(vim.wo[win].signcolumn, "no")

    -- Explicit close (`q` / `sess:close()`) keeps the user's window open, restores options, and closes backend session.
    local closed_sid = sess.session_id
    local closed_buf = sess.buf
    sess:close()
    h.assert.eq(sess.closed, true)
    h.assert.eq(#specio.sessions(), 0)
    h.assert.eq(vim.api.nvim_win_is_valid(win), true)
    h.assert.eq(vim.api.nvim_buf_is_valid(closed_buf), false)
    h.assert.eq(vim.wo[win].number, true)
    h.assert.eq(vim.wo[win].signcolumn, "yes")
    h.assert.truthy(vim.api.nvim_get_current_buf() ~= closed_buf)

    local _, meta_err = specio.client():request_sync("session.metadata", { session_id = closed_sid }, 3000)
    h.assert.truthy(meta_err ~= nil and meta_err.code == "SESSION_NOT_FOUND", "backend session must be released")
    pcall(vim.api.nvim_buf_delete, orig_buf, { force = true })
    pcall(vim.api.nvim_buf_delete, other_buf, { force = true })
  end)

  h.it("preserves full logical state across switching for Table, Tree, and Workbook views", function()
    reset_editor()
    vim.o.columns = 120
    vim.o.lines = 34
    local win = vim.api.nvim_get_current_win()

    -- 1. Table (CSV): cursor, filter, sort, search, selection, column width/visibility
    local csv_sess, err1 = wait_cb(function(done)
      specio.open({ path = FIXTURE_CSV, layout = "current" }, done)
    end)
    h.assert.eq(err1, nil)
    local tv = csv_sess.views.table
    wait_table_page(tv, 0)

    local _, ferr = wait_cb(function(done)
      tv:set_filters({
        combinator = "and",
        filters = { { column = 3, op = "gte", value = "45", case_sensitive = false } },
      }, done)
    end)
    h.assert.eq(ferr, nil)
    wait_table_page(tv, 0)

    local _, serr = wait_cb(function(done)
      tv:set_sort({ { column = 4, direction = "desc", nulls = "last" } }, done)
    end)
    h.assert.eq(serr, nil)
    wait_table_page(tv, 0)

    local _, srch_err = wait_cb(function(done)
      tv:run_search_input("Dock", done)
    end)
    h.assert.eq(srch_err, nil)

    tv:jump_to_row(2)
    tv:jump_to_vis_col(2)
    tv:toggle_selection()
    tv:move_rows(1)
    local width_before = tv.col_widths[tv:current_actual_col()]
    tv:resize_current_column(6)
    local resized_width = tv.col_widths[tv:current_actual_col()]
    h.assert.eq(resized_width, width_before + 6)
    local saved_csv_cursor = { tv.cursor_row, tv.cursor_vis_col }

    -- 2. Tree (JSON): expanded nodes, cursor, search
    local json_sess, err2 = wait_cb(function(done)
      specio.open({ path = API_JSON, layout = "current" }, done)
    end)
    h.assert.eq(err2, nil)
    local tr = json_sess.views.tree
    h.assert.truthy(vim.wait(3000, function()
      return #tr.visible_rows > 1
    end, 10))
    local _, tserr = wait_cb(function(done)
      tr:run_search_input("tilde~escape", done)
    end)
    h.assert.eq(tserr, nil)
    local saved_tree_cursor = tr.cursor_idx
    local saved_tree_rows = #tr.visible_rows
    local saved_tree_expanded_count = vim.tbl_count(tr.expanded)
    h.assert.truthy(saved_tree_expanded_count >= 2)

    -- 3. Workbook (XLSX): non-default sheet, cursor, presentation override, hl_ns isolation
    local wb_sess, err3 = wait_cb(function(done)
      specio.open({ path = PRES_XLSX, layout = "current" }, done)
    end)
    h.assert.eq(err3, nil)
    local wb = wb_sess.views.workbook
    local fills_idx
    for _, s in ipairs(wb_sess.workbook_meta.sheets) do
      if s.name == "Fills" then
        fills_idx = s.index
      end
    end
    h.assert.truthy(fills_idx ~= nil)
    wait_cb(function(done)
      wb:select_sheet(fills_idx, done)
    end)
    h.assert.truthy(vim.wait(5000, function()
      return wb.sheet_layout ~= nil and wb.pages:is_idle()
    end, 10))
    wb:jump_to_ref("A4")
    wb:set_presentation("compact")
    wb:toggle_reveal_hidden(true)
    wb:render()
    h.assert.eq(vim.api.nvim_get_hl_ns({ winid = win }), grid_style.namespace())

    -- Switch to a plain normal buffer -> workbook hl_ns MUST be detached!
    local plain_buf = vim.api.nvim_create_buf(true, false)
    vim.api.nvim_win_set_buf(win, plain_buf)
    h.assert.truthy(vim.api.nvim_get_hl_ns({ winid = win }) ~= grid_style.namespace(), "hl_ns detached on leave")

    -- Return to CSV via native :buffer -> all Table state preserved!
    vim.cmd("buffer " .. csv_sess.buf)
    h.assert.eq(csv_sess.active_view, "table")
    h.assert.eq(tv.cursor_row, saved_csv_cursor[1])
    h.assert.eq(tv.cursor_vis_col, saved_csv_cursor[2])
    h.assert.eq(#csv_sess.active_filters.filters, 1)
    h.assert.eq(#csv_sess.active_sort, 1)
    h.assert.eq(tv.search_query.query, "Dock")
    h.assert.truthy(tv.selection ~= nil)
    h.assert.eq(tv.col_widths[tv:current_actual_col()], resized_width)

    -- Return to JSON via native :buffer -> all Tree state preserved!
    vim.cmd("buffer " .. json_sess.buf)
    h.assert.eq(json_sess.active_view, "tree")
    h.assert.eq(tr.cursor_idx, saved_tree_cursor)
    h.assert.eq(#tr.visible_rows, saved_tree_rows)
    h.assert.eq(vim.tbl_count(tr.expanded), saved_tree_expanded_count)
    h.assert.eq(tr.search_query.query, "tilde~escape")

    -- Return to Workbook via native :buffer -> sheet, cursor, overrides, AND hl_ns restored!
    vim.cmd("buffer " .. wb_sess.buf)
    h.assert.eq(wb_sess.active_view, "workbook")
    h.assert.eq(wb:active_sheet_summary().name, "Fills")
    h.assert.eq(wb:presentation(), "compact")
    h.assert.eq(wb.reveal_hidden_override, true)
    h.assert.eq(wb.cursor_rel_row, 3) -- A4 -> 0-based row 3
    h.assert.eq(vim.api.nvim_get_hl_ns({ winid = win }), grid_style.namespace())

    specio.close({ all = true })
    h.assert.eq(#specio.sessions(), 0)
  end)

  h.it("prevents duplicate workspaces on reopen (visible, hidden, concurrent) while allowing reuse = false", function()
    reset_editor()

    local s1, e1 = wait_cb(function(done)
      specio.open({ path = FIXTURE_CSV, layout = "current" }, done)
    end)
    h.assert.eq(e1, nil)
    wait_table_page(s1.views.table, 0)
    s1.views.table:jump_to_row(4)

    -- Reopen while visible -> reuses exact same workspace and preserves cursor!
    local s2, e2 = wait_cb(function(done)
      specio.open({ path = FIXTURE_CSV }, done)
    end)
    h.assert.eq(e2, nil)
    h.assert.eq(s2, s1)
    h.assert.eq(#specio.sessions(), 1)
    h.assert.eq(s1.views.table.cursor_row, 4)

    -- Hide s1, then reopen via :Specio open -> reuses s1 and reveals it again!
    local tmp_buf = vim.api.nvim_create_buf(true, false)
    vim.api.nvim_win_set_buf(0, tmp_buf)
    h.assert.eq(s1:is_visible(), false)

    local s3, e3 = wait_cb(function(done)
      specio.open({ path = FIXTURE_CSV }, done)
    end)
    h.assert.eq(e3, nil)
    h.assert.eq(s3, s1)
    h.assert.eq(s1:is_visible(), true)
    h.assert.eq(vim.api.nvim_get_current_buf(), s1.buf)
    h.assert.eq(s1.views.table.cursor_row, 4)

    -- Concurrent duplicate opens coalesce into one backend session.
    local c1_done, c2_done = false, false
    local c1_sess, c2_sess
    specio.open({ path = FIXTURE_TSV, layout = "current" }, function(_, s)
      c1_sess = s
      c1_done = true
    end)
    specio.open({ path = FIXTURE_TSV, layout = "current" }, function(_, s)
      c2_sess = s
      c2_done = true
    end)
    h.assert.truthy(vim.wait(5000, function()
      return c1_done and c2_done
    end, 10))
    h.assert.truthy(c1_sess ~= nil)
    h.assert.eq(c1_sess, c2_sess)
    h.assert.eq(#specio.sessions(), 2)

    -- Explicit `reuse = false` creates a distinct independent workspace with a non-colliding buffer name.
    local dup, dup_err = wait_cb(function(done)
      specio.open({ path = FIXTURE_CSV, layout = "current", reuse = false }, done)
    end)
    h.assert.eq(dup_err, nil)
    h.assert.truthy(dup.session_id ~= s1.session_id)
    h.assert.truthy(dup.buf ~= s1.buf)
    h.assert.eq(#specio.sessions(), 3)

    -- Unsaved buffer source reuses when unmodified and opens fresh when edited.
    local scratch = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_lines(scratch, 0, -1, false, { "k,v", "a,1" })
    local bs1, be1 = wait_cb(function(done)
      specio.open({ bufnr = scratch, layout = "current" }, done)
    end)
    h.assert.eq(be1, nil)
    local bs2, be2 = wait_cb(function(done)
      specio.open({ bufnr = scratch, layout = "current" }, done)
    end)
    h.assert.eq(be2, nil)
    h.assert.eq(bs2, bs1, "unmodified unsaved buffer reuses workspace")

    vim.api.nvim_buf_set_lines(scratch, 0, -1, false, { "k,v", "a,1", "b,2" })
    local bs3, be3 = wait_cb(function(done)
      specio.open({ bufnr = scratch, layout = "current" }, done)
    end)
    h.assert.eq(be3, nil)
    h.assert.truthy(bs3 ~= bs1, "edited unsaved buffer opens fresh snapshot")
    h.assert.eq(bs3.table_meta.total_rows, 2)

    specio.close({ all = true })
    pcall(vim.api.nvim_buf_delete, scratch, { force = true })
    h.assert.eq(#specio.sessions(), 0)
  end)

  h.it("keeps workspace alive on window/tab close, supports multi-window display, and cleans up on :bdelete", function()
    reset_editor()
    local base_win = vim.api.nvim_get_current_win()
    vim.wo[base_win].number = true

    -- Open in explicit `tab` layout -> Tab 2
    local sess, err = wait_cb(function(done)
      specio.open({ path = FIXTURE_CSV, layout = "tab" }, done)
    end)
    h.assert.eq(err, nil)
    wait_table_page(sess.views.table, 0)
    sess.views.table:jump_to_row(3)
    h.assert.eq(#vim.api.nvim_list_tabpages(), 2)

    -- Close Tab 2 via :tabclose -> workspace MUST survive as a hidden listed buffer!
    vim.cmd("tabclose")
    h.assert.eq(#vim.api.nvim_list_tabpages(), 1)
    h.assert.eq(sess.closed, false)
    h.assert.eq(sess:is_visible(), false)
    h.assert.eq(sess.workspace.win, nil)
    h.assert.eq(vim.api.nvim_buf_is_valid(sess.buf), true)
    h.assert.eq(vim.bo[sess.buf].buflisted, true)
    h.assert.eq(#specio.sessions(), 1)

    -- Reopening a hidden tab-created workspace via `specio.open` shows it in the current window
    -- rather than creating another tab, even when `ui.layout = "tab"` is configured.
    config.setup({ ui = { layout = "tab" } })
    local reopened, rerr = wait_cb(function(done)
      specio.open({ path = FIXTURE_CSV }, done)
    end)
    h.assert.eq(rerr, nil)
    h.assert.eq(reopened, sess)
    h.assert.eq(#vim.api.nvim_list_tabpages(), 1)
    h.assert.eq(vim.api.nvim_get_current_win(), base_win)
    h.assert.eq(vim.api.nvim_get_current_buf(), sess.buf)
    h.assert.eq(sess:is_visible(), true)
    h.assert.eq(sess.views.table.cursor_row, 3)
    config.reset()

    -- Split into two windows displaying the same buffer!
    vim.cmd("vsplit")
    local split_win = vim.api.nvim_get_current_win()
    h.assert.eq(#sess:windows(), 2)
    h.assert.eq(sess:active_window(), split_win)

    -- Opening `:vnew` from a Specio window restores normal options instead of leaking number=false!
    vim.cmd("vnew")
    local vnew_win = vim.api.nvim_get_current_win()
    h.assert.eq(vim.wo[vnew_win].number, true)
    vim.api.nvim_win_close(vnew_win, true)

    -- Close one of the two Specio splits -> workspace remains visible in the other split!
    vim.api.nvim_win_close(split_win, true)
    h.assert.eq(sess.closed, false)
    h.assert.eq(sess:is_visible(), true)
    h.assert.eq(#sess:windows(), 1)
    h.assert.eq(sess:active_window(), base_win)

    -- Explicit `:bdelete` while visible restores window options and releases backend session!
    local sid = sess.session_id
    vim.cmd("bdelete! " .. sess.buf)
    h.assert.eq(sess.closed, true)
    h.assert.eq(#specio.sessions(), 0)
    h.assert.eq(vim.wo[base_win].number, true)
    local _, meta_err = specio.client():request_sync("session.metadata", { session_id = sid }, 3000)
    h.assert.truthy(meta_err ~= nil and meta_err.code == "SESSION_NOT_FOUND")

    -- Explicit `:bdelete` on a HIDDEN workspace buffer also releases backend session!
    local s_hidden, err2 = wait_cb(function(done)
      specio.open({ path = FIXTURE_TSV, layout = "current" }, done)
    end)
    h.assert.eq(err2, nil)
    local hid_sid = s_hidden.session_id
    local other = vim.api.nvim_create_buf(true, false)
    vim.api.nvim_win_set_buf(0, other)
    h.assert.eq(s_hidden:is_visible(), false)
    vim.cmd("bdelete! " .. s_hidden.buf)
    h.assert.eq(s_hidden.closed, true)
    h.assert.eq(#specio.sessions(), 0)
    local _, hid_err = specio.client():request_sync("session.metadata", { session_id = hid_sid }, 3000)
    h.assert.truthy(hid_err ~= nil and hid_err.code == "SESSION_NOT_FOUND")
  end)

  h.it("switches workspaces via :Specio switch and disambiguates identical filenames", function()
    reset_editor()
    local root = vim.fn.tempname()
    local dir_a = root .. "/alpha"
    local dir_b = root .. "/beta"
    vim.fn.mkdir(dir_a, "p")
    vim.fn.mkdir(dir_b, "p")
    local file_a = dir_a .. "/report.csv"
    local file_b = dir_b .. "/report.csv"
    vim.fn.writefile({ "id,val", "1,from_alpha" }, file_a)
    vim.fn.writefile({ "id,val", "2,from_beta" }, file_b)

    local sa, ea = wait_cb(function(done)
      specio.open({ path = file_a, layout = "current" }, done)
    end)
    local sb, eb = wait_cb(function(done)
      specio.open({ path = file_b, layout = "current" }, done)
    end)
    h.assert.eq(ea, nil)
    h.assert.eq(eb, nil)
    h.assert.truthy(vim.api.nvim_buf_get_name(sa.buf) ~= vim.api.nvim_buf_get_name(sb.buf))
    h.assert.eq(vim.api.nvim_get_current_buf(), sb.buf)
    h.assert.eq(sa:is_visible(), false)

    -- Direct query switch via `:Specio switch alpha` focuses `sa` in current window!
    vim.cmd("runtime plugin/specio.lua")
    vim.cmd("Specio switch alpha")
    h.assert.eq(vim.api.nvim_get_current_buf(), sa.buf)
    h.assert.eq(sa:is_visible(), true)
    h.assert.eq(sb:is_visible(), false)

    -- Native `vim.ui.select` switcher displays disambiguation paths and focuses chosen workspace!
    local saved_select = vim.ui.select
    local captured_items = nil
    vim.ui.select = function(items, _opts, on_choice)
      captured_items = items
      for _, it in ipairs(items) do
        if it.session == sb then
          on_choice(it)
          return
        end
      end
      on_choice(nil)
    end
    config.setup({ ui = { picker = "native" } })
    specio.switch()
    vim.ui.select = saved_select

    h.assert.truthy(captured_items ~= nil and #captured_items == 2)
    h.assert.truthy(captured_items[1].disambiguation ~= nil)
    h.assert.truthy(captured_items[2].disambiguation ~= nil)
    h.assert.eq(vim.api.nvim_get_current_buf(), sb.buf)
    h.assert.eq(sb:is_visible(), true)

    specio.close({ all = true })
    vim.fn.delete(root, "rf")
  end)

  h.it("suspends live log follow when hidden and resumes with backlog on return, while preserving explicit pause", function()
    reset_editor()
    local tmp_log = vim.fn.tempname() .. ".log"
    local f = assert(io.open(tmp_log, "wb"))
    f:write("2026-12-09T10:00:01Z INFO boot\n")
    f:write("2026-12-09T10:00:02Z WARN warmup\n")
    f:close()

    local sess, err = wait_cb(function(done)
      specio.open({ path = tmp_log, layout = "current" }, done)
    end)
    h.assert.eq(err, nil)
    local ev = sess.views.events
    h.assert.truthy(vim.wait(3000, function()
      return ev.pages[0] ~= nil
    end, 10))

    -- Enable live follow.
    local _, ferr = wait_cb(function(done)
      ev:start_follow(done)
    end)
    h.assert.eq(ferr, nil)
    h.assert.eq(ev:is_following(), true)
    h.assert.eq(ev:is_paused(), false)

    -- Hide workspace by switching to a normal buffer -> follow pauses automatically!
    local other_buf = vim.api.nvim_create_buf(true, false)
    vim.api.nvim_win_set_buf(0, other_buf)
    h.assert.eq(sess:is_visible(), false)
    h.assert.eq(ev.follow_suspended_on_hide, true)
    h.assert.eq(ev:is_paused(), true)

    -- Wait for pause RPC to settle on backend, then append to disk while hidden.
    vim.wait(250, function()
      return false
    end, 25)
    local lines_snapshot_while_hidden = vim.api.nvim_buf_get_lines(sess.buf, 0, -1, false)
    local count_before_append = sess.events_meta.total_events

    local af = assert(io.open(tmp_log, "ab"))
    af:write("2026-12-09T10:00:05Z ERROR appended while hidden\n")
    af:close()

    -- Wait > 2 poll intervals: hidden workspace must NOT poll or re-render in the background!
    vim.wait(380, function()
      return false
    end, 25)
    h.assert.eq(sess.events_meta.total_events, count_before_append, "paused hidden log must not poll in background")
    h.assert.eq(vim.api.nvim_buf_get_lines(sess.buf, 0, -1, false), lines_snapshot_while_hidden)

    -- Return to workspace -> live follow resumes automatically AND ingests missed backlog!
    vim.cmd("buffer " .. sess.buf)
    local resumed = vim.wait(3000, function()
      return ev:is_following()
        and not ev:is_paused()
        and sess.events_meta.total_events == 3
        and ev:get_cached_event(2) ~= nil
    end, 15)
    h.assert.truthy(resumed, "returning to hidden live log must resume follow and ingest backlog")

    -- Explicit user pause MUST NOT be auto-resumed after hiding and returning.
    local _, perr = wait_cb(function(done)
      ev:pause_follow({}, done)
    end)
    h.assert.eq(perr, nil)
    h.assert.eq(ev:is_paused(), true)
    h.assert.eq(ev.follow_suspended_on_hide, false)

    vim.api.nvim_win_set_buf(0, other_buf)
    h.assert.eq(ev.follow_suspended_on_hide, false)
    vim.cmd("buffer " .. sess.buf)
    vim.wait(150, function()
      return false
    end, 25)
    h.assert.eq(ev:is_paused(), true, "explicitly paused log stays paused after hide/show")

    sess:close()
    pcall(os.remove, tmp_log)
  end)

  h.it("isolates asynchronous responses for hidden workspaces and recovers after backend termination", function()
    reset_editor()
    local win = vim.api.nvim_get_current_win()

    -- 1. Async response isolation while hidden
    local s1, e1 = wait_cb(function(done)
      specio.open({ path = FIXTURE_CSV, layout = "current" }, done)
    end)
    h.assert.eq(e1, nil)
    local tv = s1.views.table
    wait_table_page(tv, 0)

    local code_buf = vim.api.nvim_create_buf(true, false)
    vim.api.nvim_buf_set_lines(code_buf, 0, -1, false, { "alpha", "beta", "gamma", "delta" })
    vim.api.nvim_win_set_buf(win, code_buf)
    vim.api.nvim_win_set_cursor(win, { 3, 2 })
    h.assert.eq(s1:is_visible(), false)

    -- Trigger async filter + inspect while s1 is hidden -> must NOT steal window, move cursor, or pop inspector!
    local fres, ferr = wait_cb(function(done)
      tv:set_filters({
        combinator = "and",
        filters = { { column = 3, op = "gte", value = "100", case_sensitive = false } },
      }, done)
    end)
    h.assert.eq(ferr, nil)
    h.assert.eq(fres.filtered_rows, 3)

    local _, ierr = wait_cb(function(done)
      tv:inspect_current_cell(done)
    end)
    h.assert.eq(ierr, nil)

    h.assert.eq(vim.api.nvim_get_current_win(), win)
    h.assert.eq(vim.api.nvim_get_current_buf(), code_buf)
    h.assert.eq(vim.api.nvim_win_get_cursor(win), { 3, 2 })
    h.assert.eq(s1.inspector, nil, "hidden workspace must not pop open inspector over another buffer")
    h.assert.eq(s1.render_dirty, true)

    -- Switching back renders the newly filtered 3 rows cleanly.
    vim.cmd("buffer " .. s1.buf)
    wait_table_page(tv, 0)
    h.assert.eq(s1.render_dirty, false)
    h.assert.eq(tv:row_count(), 3)
    s1:close()

    -- 2. Backend termination handling and transparent recovery on refresh
    local isolated_client = client_mod.new()
    local vis_sess, ve = wait_cb(function(done)
      specio.open({ path = FIXTURE_CSV, layout = "current", client = isolated_client }, done)
    end)
    local hid_sess, he = wait_cb(function(done)
      specio.open({ path = FIXTURE_TSV, layout = "current", client = isolated_client }, done)
    end)
    h.assert.eq(ve, nil)
    h.assert.eq(he, nil)
    -- Now hid_sess is visible and vis_sess is hidden; swap so vis_sess is visible and hid_sess is hidden.
    vim.cmd("buffer " .. vis_sess.buf)
    h.assert.eq(vis_sess:is_visible(), true)
    h.assert.eq(hid_sess:is_visible(), false)

    local old_pid = isolated_client.pid
    isolated_client.handle:kill("sigkill")

    local marked_lost = vim.wait(3000, function()
      return vis_sess.backend_lost and hid_sess.backend_lost
    end, 15)
    h.assert.truthy(marked_lost, "both visible and hidden workspaces must detect backend exit")
    h.assert.eq(hid_sess.render_dirty, true)
    local err_text = table.concat(vim.api.nvim_buf_get_lines(vis_sess.buf, 0, -1, false), "\n")
    h.assert.matches(err_text, "Backend process terminated unexpectedly")

    -- Refreshing the second workspace FIRST (which receives the respawned backend's first session_id!)
    -- must NOT collide with `vis_sess` in the workspace registry.
    vim.cmd("buffer " .. hid_sess.buf)
    local hid_buf = hid_sess.buf
    local _, rerr = wait_cb(function(done)
      hid_sess:refresh(done)
    end)
    h.assert.eq(rerr, nil)
    h.assert.eq(hid_sess.backend_lost, false)
    h.assert.eq(hid_sess.buf, hid_buf)
    h.assert.truthy(isolated_client.pid ~= nil and isolated_client.pid ~= old_pid)
    wait_table_page(hid_sess.views.table, 0)
    h.assert.eq(hid_sess.views.table:_get_cached_row(0).cells[1].display, "0001")

    -- Closing the lost first workspace cleans up deterministically without affecting `hid_sess`!
    vis_sess:close()
    h.assert.eq(vis_sess.closed, true)
    h.assert.eq(#specio.sessions(), 1)
    h.assert.eq(specio.sessions()[1], hid_sess)
    hid_sess:close()
    h.assert.eq(#specio.sessions(), 0)
    isolated_client:stop_sync(1500)
    client_mod.reset_shared()
  end)
end)
