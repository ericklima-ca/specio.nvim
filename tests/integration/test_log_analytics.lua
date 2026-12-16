local h = require("tests.lua.harness")
local specio = require("specio")
local config = require("specio.config")
local context = require("specio.actions.context")
local registry = require("specio.actions.registry")

local function wait(label, predicate, milliseconds)
  h.assert.truthy(vim.wait(milliseconds or 4000, predicate, 10), label)
end

local function open(path)
  local session, err
  specio.open({ path = path }, function(e, s) err, session = e, s end)
  wait("open timed out", function() return session or err end)
  h.assert.eq(err, nil)
  return session
end

local function with_log(path, opts, fn)
  config.setup(opts)
  local session = open(path)
  local ok, err = xpcall(fn, debug.traceback, session)
  if vim.bo.filetype == "specio_modal_query" then
    vim.fn.maparg("<Esc>", "i", false, true).callback()
  end
  vim.cmd.stopinsert()
  session:close()
  config.reset()
  if not ok then error(err, 0) end
end

local function mapping(lhs, mode)
  local binding = vim.fn.maparg(lhs, mode or "n", false, true)
  h.assert.eq(binding.buffer, 1, lhs .. " should be buffer-local")
  binding.callback()
end

local function choice(phrase)
  wait("expected the field selector", function() return vim.bo.filetype == "specio_modal_query" end)
  vim.api.nvim_buf_set_lines(0, 0, -1, false, { phrase })
  mapping("<CR>", "i")
end

local function chart(view, predicate)
  wait("chart did not settle: " .. tostring(view.error), function()
    return view.chart and not view.pending and (not predicate or predicate(view.chart))
  end)
  return view.chart
end

h.describe("Log Analytics", function()
  h.it("opens from Event Stream, drills into a time range, and reflects shared event filters", function()
    with_log("examples/application.log", {}, function(session)
      local events, view = session.views.events, session.views.analytics
      h.assert.eq(session.active_view, "events")
      local workspace = session.buf
      mapping("A")
      h.assert.eq(vim.api.nvim_get_current_buf(), workspace)
      local data = chart(view)
      h.assert.eq(data.events, 16)
      h.assert.eq(data.timed, 15)
      local lines = table.concat(vim.api.nvim_buf_get_lines(workspace, 0, -1, false), "\n")
      h.assert.matches(lines, "Event volume")
      h.assert.matches(lines, "Most frequent errors")
      h.assert.matches(lines, "15 events / 23s")
      h.assert.matches(lines, "14:20:06")
      h.assert.matches(lines, "billing%s+Webhook")
      h.assert.falsy(lines:match("billing[^\n]*━"), "tied errors should not draw frequency bars")
      local revision = session.view_revision
      mapping("P")
      wait("preview of the selected interval", function()
        return view.preview and view.preview.ready and #view.preview.rows == 2
      end)
      h.assert.matches(view.preview.rows[1].message_preview, "Starting specio")
      h.assert.eq(session.view_revision, revision, "preview must not change the Event Stream filter")
      mapping("P")
      h.assert.eq(view.preview, nil)
      mapping("v")
      mapping("l")
      mapping("<CR>")
      wait("time drill-down", function() return session.active_view == "events" end)
      h.assert.truthy(type(session.active_event_filter.time_range) == "table")
      h.assert.truthy(events:event_count() > 0)
      h.assert.truthy(events:event_count() < data.events)
      mapping("A")
      chart(view, function(result) return result.events == events:event_count() end)
      events:clear_filter()
      chart(view, function(result) return result.events == 16 end)
      events:set_filter({ severities = { "error" } })
      chart(view, function(result) return result.events == 2 and result.counts.error == 2 end)
    end)
  end)

  h.it("returns to the selected chart range and its prior filter on Escape", function()
    with_log("examples/application.log", {}, function(session)
      local events, view = session.views.events, session.views.analytics
      events:set_filter({ severities = { "info" } })
      wait("event severity filter", function() return events:event_count() == 6 end)
      local previous_filter = vim.deepcopy(session.active_event_filter)
      mapping("A")
      chart(view, function(data) return data.events == 6 end)
      mapping("l")
      mapping("v")
      mapping("l")
      local selected = view.targets[view.selected].time
      local anchor = view.anchor

      mapping("<CR>")
      wait("drilled Event Stream", function() return session.active_view == "events" end)
      local range = session.active_event_filter.time_range
      h.assert.eq(range.start, anchor.start)
      h.assert.eq(range["end"], selected["end"])
      local action = registry.get("clear_context")
      h.assert.eq(registry.label(action, context.current()), "Back to chart")
      local lines = vim.api.nvim_buf_get_lines(session.buf, 0, -1, false)
      h.assert.matches(lines[#lines], "Esc Back")

      mapping("<Esc>")
      wait("return to Analytics", function() return session.active_view == "analytics" end)
      chart(view, function(data) return data.events == 6 end)
      h.assert.eq(session.active_event_filter, previous_filter)
      h.assert.eq(view.targets[view.selected].time, selected)
      h.assert.eq(view.anchor, anchor)

      mapping("E")
      h.assert.eq(registry.label(action, context.current()), "Clear search")
      events.search_query = { query = "Starting" }
      mapping("<Esc>")
      h.assert.eq(events.search_query, nil)
      h.assert.eq(session.active_view, "events")
    end)
  end)

  h.it("discovers structured fields and drills through histograms to the event inspector", function()
    with_log("examples/structured_json.log", { ui = { icon_style = "ascii" } }, function(session)
      h.assert.truthy(registry.run(registry.get("chart.fields"), context.current()))
      choice("status")
      local view = session.views.analytics
      local data = chart(view, function(result) return #result.categories > 0 end)
      h.assert.eq(view.field, "status")
      h.assert.eq(#data.categories, 2)
      view:export()
      choice("copy")
      wait("chart data copied", function()
        local ok, decoded = pcall(vim.json.decode, vim.fn.getreg('"'))
        return ok and type(decoded) == "table" and decoded.field == "status"
      end)

      h.assert.truthy(registry.run(registry.get("chart.metric"), context.current()))
      choice("latency_ms")
      data = chart(view, function(result) return type(result.metric) == "table" end)
      h.assert.eq(data.metric.count, 3)
      h.assert.eq(data.metric.p95, 940)
      h.assert.truthy(registry.run(registry.get("chart.histogram"), context.current()))
      choice("latency_ms")
      wait("histogram selection", function() return vim.bo.filetype == "specio" and not view.pending end)
      h.assert.eq(view.mode, "histogram")
      for i, target in ipairs(view.targets) do
        if target.numeric and target.numeric.inclusive then view.selected = i; break end
      end
      view:drill()
      wait("histogram drill-down", function() return session.active_view == "events" end)
      h.assert.eq(session.views.events:event_count(), 1)
      mapping("<CR>")
      wait("inspector opened", function() return session.inspector ~= nil end)
      h.assert.eq(session.inspector.data.fields.latency_ms, "940")
      local buf = session.inspector.buf
      vim.cmd.close()
      h.assert.falsy(vim.api.nvim_buf_is_valid(buf))
      h.assert.eq(session.inspector, nil)
    end)
  end)

  h.it("writes chart exports to new files without group or other permissions", function()
    local path = vim.fn.tempname() .. ".json"
    local ok, err = xpcall(function()
      with_log("examples/application.log", {}, function(session)
        mapping("A")
        local view = session.views.analytics
        chart(view)
        view:export()
        choice("write")
        choice(path)
        wait("chart file written", function() return vim.uv.fs_stat(path) end)
        if vim.fn.has("win32") == 0 then
          h.assert.eq(bit.band(vim.uv.fs_stat(path).mode, tonumber("077", 8)), 0)
        end
        local data = vim.json.decode(table.concat(vim.fn.readfile(path), "\n"))
        h.assert.eq(data.chart.events, 16)
      end)
    end, debug.traceback)
    vim.fn.delete(path)
    if not ok then error(err, 0) end
  end)

  h.it("updates the visible chart while following and preserves explicit pause", function()
    local path = vim.fn.tempname() .. ".log"
    vim.fn.writefile({ "2026-12-16T19:00:00Z INFO initial" }, path)
    local ok, err = xpcall(function()
      with_log(path, {}, function(session)
        h.assert.truthy(session:switch_view("analytics"))
        local view, events = session.views.analytics, session.views.events
        chart(view)
        mapping("<Space>")
        wait("live follow starts on analytics", function() return events:is_following() and not events:is_paused() end)
        vim.fn.writefile({ "2026-12-16T19:00:01Z ERROR appended" }, path, "a")
        chart(view, function(data) return data.events == 2 and data.counts.error == 1 end)
        mapping("<Space>")
        wait("pause recorded", function() return events:is_paused() end)
        vim.fn.writefile({ "2026-12-16T19:00:02Z INFO deferred" }, path, "a")
        h.assert.falsy(vim.wait(300, function() return view.chart.events > 2 end, 10))
        mapping("<Space>")
        chart(view, function(data) return data.events == 3 end)
        vim.fn.writefile({ "01:00:00 WARN truncated" }, path)
        chart(view, function(data) return data.events == 1 and data.basis == "clock" end)
      end)
    end, debug.traceback)
    vim.fn.delete(path)
    if not ok then error(err, 0) end
  end)
end)
