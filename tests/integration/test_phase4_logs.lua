local h = require("tests.lua.harness")
local client_mod = require("specio.core.client")
local inspector = require("specio.ui.inspector")
local specio = require("specio")

local APP_LOG = vim.fn.fnamemodify("examples/application.log", ":p")
local AUDIT_JSONL = vim.fn.fnamemodify("examples/audit_events.jsonl", ":p")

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

h.describe("Phase 4: End-to-end Log Event Stream & Live Follow vertical slice", function()
  h.it("opens static .log, renders severities & multiline stack traces, filters, jumps errors, and inspects events", function()
    local rf = assert(io.open(APP_LOG, "rb"))
    local before_bytes = rf:read("*a")
    rf:close()

    local sess, err = wait_cb(function(done)
      specio.open({ path = APP_LOG }, done)
    end)
    h.assert.eq(err, nil, "opening application.log should succeed")
    h.assert.eq(sess.format, "log")
    h.assert.eq(sess.active_view, "events")
    h.assert.eq(sess.events_meta.total_events, 16)
    h.assert.eq(sess.events_meta.counts.error, 2)
    h.assert.eq(sess.events_meta.counts.fatal, 1)
    h.assert.eq(sess.events_meta.counts.warn, 3)

    local ev = sess.views.events
    h.assert.truthy(vim.wait(3000, function() return ev.pages[0] ~= nil end, 10))

    local rendered = table.concat(vim.api.nvim_buf_get_lines(sess.workspace.buf, 0, -1, false), "\n")
    h.assert.matches(rendered, "EVENTS")
    h.assert.matches(rendered, "LINE")
    h.assert.matches(rendered, "LEVEL")
    h.assert.matches(rendered, "ERROR")
    h.assert.matches(rendered, "FATAL")
    h.assert.matches(rendered, "%(%+4 lines%)")

    -- Jump to next error (`]e`) -> lands on event index 6 (`#ORD-99412` multiline stack trace)
    local jres, jerr = wait_cb(function(done)
      ev:jump_severity({ "error", "fatal" }, true, "error/fatal", done)
    end)
    h.assert.eq(jerr, nil)
    h.assert.eq(jres.found, true)
    h.assert.eq(jres.view_index, 6)
    h.assert.eq(ev.cursor_idx, 6)

    -- Open Event Inspector on multiline error -> contains Caused by & stack trace lines
    local insp_res, ierr = wait_cb(function(done)
      ev:inspect_current(done)
    end)
    h.assert.eq(ierr, nil)
    h.assert.eq(insp_res.inspection.severity, "error")
    h.assert.eq(insp_res.inspection.line_count, 5)
    h.assert.matches(insp_res.inspection.message_display, "Caused by: pool timed out")
    h.assert.truthy(sess.inspector ~= nil)
    inspector.close(sess)

    -- Filter to ERROR + FATAL only -> 3 events
    local fres, ferr = wait_cb(function(done)
      ev:set_filter({ severities = { "error", "fatal" } }, done)
    end)
    h.assert.eq(ferr, nil)
    h.assert.eq(fres.events_meta.filtered_events, 3)

    -- Search regex inside filtered events -> matches `stripe_evt_8821a`
    local sres, serr = wait_cb(function(done)
      ev:run_search_input("re:stripe_evt_\\w+", done)
    end)
    h.assert.eq(serr, nil)
    h.assert.eq(sres.total_matches, 1)
    h.assert.eq(sres.matches[1].view_index, 1)

    -- Clear filter -> back to 16 events
    local cres, cerr = wait_cb(function(done)
      ev:clear_filter(done)
    end)
    h.assert.eq(cerr, nil)
    h.assert.eq(cres.events_meta.filtered_events, 16)

    -- Switch to Raw view and back to Events view
    h.assert.truthy(sess:switch_view("raw"))
    h.assert.eq(sess.active_view, "raw")
    h.assert.truthy(sess:switch_view("events"))
    h.assert.eq(sess.active_view, "events")

    sess:close()

    -- Verify original log file was NEVER modified
    local af = assert(io.open(APP_LOG, "rb"))
    local after_bytes = af:read("*a")
    af:close()
    h.assert.eq(after_bytes, before_bytes, "original .log file must remain untouched")
  end)

  h.it("streams live appended events via async notification, supports pause/resume, and reloads on truncation", function()
    local tmp_path = vim.fn.tempname() .. ".log"
    local f = assert(io.open(tmp_path, "wb"))
    f:write("2026-12-05T16:00:01Z INFO initial line 1\n")
    f:write("2026-12-05T16:00:02Z WARN initial warning 2\n")
    f:close()

    local sess, err = wait_cb(function(done)
      specio.open({ path = tmp_path }, done)
    end)
    h.assert.eq(err, nil)
    h.assert.eq(sess.events_meta.total_events, 2)

    local ev = sess.views.events
    h.assert.truthy(vim.wait(3000, function() return ev.pages[0] ~= nil end, 10))

    -- Enable live follow (`Space`)
    local _, ferr = wait_cb(function(done)
      ev:start_follow(done)
    end)
    h.assert.eq(ferr, nil)
    h.assert.eq(ev:is_following(), true)
    h.assert.eq(ev:is_paused(), false)

    local live_text = table.concat(vim.api.nvim_buf_get_lines(sess.workspace.buf, 0, -1, false), "\n")
    h.assert.matches(live_text, "LIVE")

    -- Append a brand new ERROR line to disk while live-following -> pushed automatically via `events.appended`!
    local af = assert(io.open(tmp_path, "ab"))
    af:write("2026-12-05T16:00:05Z ERROR live appended boom\n")
    af:close()

    local saw_append = vim.wait(3000, function()
      return sess.events_meta and sess.events_meta.total_events == 3 and ev:get_cached_event(2) ~= nil
    end, 20)
    h.assert.truthy(saw_append, "live follow must receive appended event automatically")
    h.assert.eq(ev.cursor_idx, 2) -- auto-scrolled to latest event

    -- Pause follow, append while paused, then resume -> backlog ingested on resume!
    local _, perr = wait_cb(function(done)
      ev:pause_follow({}, done)
    end)
    h.assert.eq(perr, nil)
    h.assert.eq(ev:is_paused(), true)

    local pf = assert(io.open(tmp_path, "ab"))
    pf:write("2026-12-05T16:00:09Z INFO appended while paused\n")
    pf:close()

    local _, rerr = wait_cb(function(done)
      ev:resume_follow(done)
    end)
    h.assert.eq(rerr, nil)
    h.assert.eq(ev:is_paused(), false)
    h.assert.eq(sess.events_meta.total_events, 4)

    -- Truncate log file on disk -> live follow detects truncation and reloads cleanly!
    local tf = assert(io.open(tmp_path, "wb"))
    tf:write("2026-12-05T16:10:00Z WARN fresh truncated generation\n")
    tf:close()

    local saw_trunc = vim.wait(3000, function()
      return sess.events_meta
        and sess.events_meta.total_events == 1
        and sess.events_meta.notice
        and sess.events_meta.notice:match("truncated") ~= nil
    end, 20)
    h.assert.truthy(saw_trunc, "live follow must detect truncation and reload cleanly")

    sess:close()
    pcall(os.remove, tmp_path)
  end)

  h.it("switches JSONL session seamlessly to Event Stream view with structured fields", function()
    local sess, err = wait_cb(function(done)
      specio.open({ path = AUDIT_JSONL }, done)
    end)
    h.assert.eq(err, nil)
    h.assert.eq(sess.format, "jsonl")
    h.assert.eq(sess.active_view, "table")
    h.assert.truthy(vim.tbl_contains(sess.available_views, "events"))

    -- Switch to Event Stream view lazily
    local ok, reason = sess:switch_view("events")
    h.assert.truthy(ok, reason)
    h.assert.eq(sess.active_view, "events")

    local ev = sess.views.events
    local loaded = vim.wait(3000, function()
      return sess.events_meta ~= nil and ev.pages[0] ~= nil
    end, 15)
    h.assert.truthy(loaded, "JSONL event stream should load lazily")
    h.assert.truthy(sess.events_meta.total_events >= 1)

    -- Switch back to Table view
    h.assert.truthy(sess:switch_view("table"))
    h.assert.eq(sess.active_view, "table")

    sess:close()
    client_mod.reset_shared()
  end)
end)
