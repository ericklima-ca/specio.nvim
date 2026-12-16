local context = require("specio.actions.context")
local registry = require("specio.actions.registry")
local charts = require("specio.ui.charts")
local chrome = require("specio.ui.chrome")
local config = require("specio.config")
local icons = require("specio.ui.icons")
local layout = require("specio.ui.layout")
local modal = require("specio.ui.modal")
local protocol = require("specio.core.protocol")
local text = require("specio.utils.text")

local M = {}
local View = {}
View.__index = View

local api = vim.api
local NS = api.nvim_create_namespace("specio_analytics")
local levels = { "info", "debug", "trace", "unknown", "warn", "error", "fatal" }
local modes = {
  overview = "Log analytics",
  volume = "Event volume",
  severity = "Severity over time",
  metric = "Metric time series",
  histogram = "Metric histogram",
  heatmap = "Activity heatmap",
  fields = "Field distribution",
  errors = "Error frequency",
}
M.modes = modes

local function present(value)
  return value ~= nil and value ~= vim.NIL
end

local function integer(value)
  return text.format_int(value or 0)
end

local function number(value)
  return present(value) and string.format("%.4g", value) or "-"
end

local function at(second, basis, short)
  if basis == "clock" then
    if second == 86400 then return "24:00:00" end
    second = second % 86400
    return string.format("%02d:%02d:%02d", math.floor(second / 3600), math.floor(second / 60) % 60, second % 60)
  end
  return os.date(short and "!%H:%M:%S" or "!%Y-%m-%d %H:%M:%S UTC", second)
end

local function range_label(first, last, basis)
  return at(first, basis, false) .. " - " .. at(last, basis, basis == "utc" and last - first < 86400
    and math.floor(first / 86400) == math.floor(last / 86400))
end

function M.new(session)
  return setmetatable({
    session = session,
    mode = "overview",
    stat = "mean",
    selected = 1,
    targets = {},
    token = 0,
  }, View)
end

function View:visible()
  return not self.session.closed and self.session.active_view == "analytics" and self.session:is_visible()
end

function View:cancel_preview()
  local preview = self.preview
  self.preview = nil
  if preview then
    for _, id in ipairs(preview.requests) do self.session.client:cancel(id) end
  end
end

function View:toggle_preview()
  self.preview_enabled = not self.preview_enabled
  if not self.preview_enabled then self:cancel_preview() end
  self:render()
end

function View:update_preview(focused, first, last)
  if not self.preview_enabled or not focused or not focused.time or not focused.preview_rows then
    if self.preview then self:cancel_preview() end
    return
  end
  local session = self.session
  local selected_rows = {}
  for index = first, last do
    for _, row in ipairs(self.targets[index].preview_rows or {}) do
      local at = #selected_rows + 1
      while at > 1 and selected_rows[at - 1] > row do at = at - 1 end
      if at <= 3 and selected_rows[at] ~= row and selected_rows[at - 1] ~= row then
        table.insert(selected_rows, at, row)
        selected_rows[4] = nil
      end
    end
  end
  local key = { session.source_revision, session.view_revision, selected_rows }
  if self.preview and vim.deep_equal(self.preview.key, key) then return end
  if not self.loaded or self.loaded[1] ~= key[1] or self.loaded[2] ~= key[2] then
    if self.preview then self:cancel_preview() end
    return
  end
  self:cancel_preview()
  local preview = { key = key, rows = {}, ready = #selected_rows == 0, requests = {} }
  self.preview = preview
  local remaining = #selected_rows
  if preview.ready then return end
  for i, index in ipairs(selected_rows) do
    local id = session.client:request("events.viewport", {
      session_id = session.session_id,
      offset = index,
      limit = 1,
      max_message_chars = 180,
    }, function(err, response)
      if self.preview ~= preview or not self:visible() then return end
      if err or response.source_revision ~= key[1] or response.view_revision ~= key[2] then
        preview.failed = true
      else
        preview.rows[i] = response.events[1]
      end
      remaining = remaining - 1
      if remaining == 0 then
        preview.ready = not preview.failed
        preview.requests = {}
        self:render()
      end
    end)
    if id then preview.requests[#preview.requests + 1] = id end
  end
end

function View:cancel()
  self:cancel_preview()
  self.token = self.token + 1
  if self.request_id then self.session.client:cancel(self.request_id) end
  self.request_id, self.pending, self.after = nil, nil, nil
end

function View:reset()
  self:cancel()
  self.chart, self.error, self.loaded, self.after = nil, nil, nil, nil
  self.anchor, self.selected = nil, 1
  self.drill_origin = nil
end

local function content_width(width)
  return math.min(144, width - (width >= 44 and 4 or 2))
end

local function plot_room(mode, width)
  if mode == "overview" and width >= 92 then return math.floor((width - 2) * 0.63) end
  return width
end

function View:ensure_viewport_loaded()
  if not self:visible() or self.session.backend_lost then return end
  local session = self.session
  local width = layout.window_dimensions(session:active_window())
  local options = {
    buckets = math.min(60, math.max(8, math.floor((plot_room(self.mode, content_width(width)) - 11) / 2))),
    interval = self.interval,
    field = self.field,
    metric = self.metric,
    patterns = self.patterns == true,
  }
  local key = { session.source_revision, session.view_revision, options }
  if vim.deep_equal(key, self.loaded) then return end
  if self.pending then return end
  self.pending = key
  local token = self.token
  self.request_id = session.client:request("events.analytics", {
    session_id = session.session_id,
    options = options,
  }, function(err, res)
    if self.token ~= token or session.closed then return end
    self.pending, self.request_id = nil, nil
    if err then
      self.loaded = key
      self.error = protocol.format_error(err)
    else
      self.error = nil
      if res.source_revision >= session.source_revision and res.view_revision >= session.view_revision then
        if res.source_revision ~= session.source_revision then self.anchor = nil end
        local meta = session.events_meta
        if meta then
          res.events_meta.following, res.events_meta.paused = meta.following, meta.paused
        end
        session.source_revision, session.view_revision = res.source_revision, res.view_revision
        session.events_meta = res.events_meta
        self.chart = res.chart
        self.loaded = { res.source_revision, res.view_revision, options }
      end
    end
    if self:visible() then
      self:render()
      local after = self.after
      self.after = nil
      if after and self.chart and not err then
        after()
      elseif after and not err then
        self.after = after
      end
      if not err then self:ensure_viewport_loaded() end
    end
  end)
end

local function pad(value, cells, g, align)
  return text.fit_cell(charts.clean(value), cells, align or "left", g.ellipsis, false)
end

local function percentage(count, total)
  return total > 0 and string.format("%.1f%%", 100 * count / total) or "0.0%"
end

local function event_count(count)
  return integer(count) .. (count == 1 and " event" or " events")
end

local function duration(seconds)
  if seconds % 86400 == 0 then return integer(seconds / 86400) .. "d" end
  if seconds % 3600 == 0 then return integer(seconds / 3600) .. "h" end
  if seconds % 60 == 0 then return integer(seconds / 60) .. "m" end
  return integer(seconds) .. "s"
end

local function severity_highlight(level)
  if level == "error" or level == "fatal" then return "SpecioAnalyticsError" end
  if level == "warn" then return "SpecioAnalyticsWarning" end
  if level == "info" then return "SpecioAnalyticsEvents" end
  return "SpecioAnalyticsMuted"
end

local function axis_row(room, margin, first, last, label_at)
  local line = string.rep(" ", margin)
  if room < #first + #last + 2 then
    return { { line .. first, "SpecioAnalyticsMuted" } }
  end
  line = line .. first
  local steps = room >= 47 and 3 or room >= 29 and 2 or 1
  for i = 1, steps - 1 do
    local ratio = i / steps
    local label = label_at(ratio)
    local pos = margin + math.floor(room * ratio - #label / 2)
    if pos > #line and pos + #label < margin + room - #last then
      line = line .. string.rep(" ", pos - #line) .. label
    end
  end
  line = line .. string.rep(" ", margin + room - #line - #last) .. last
  return { { line, "SpecioAnalyticsMuted" } }
end

local function focus_span(lines, mark, lnum, from, to, hl)
  local line = lines[lnum]
  local start, finish
  local col = 0
  for ci = 0, vim.fn.strchars(line) - 1 do
    local glyph = vim.fn.strcharpart(line, ci, 1)
    local byte = vim.fn.byteidx(line, ci)
    if not start and col >= from then start = byte end
    if col >= to then finish = byte; break end
    col = col + api.nvim_strwidth(glyph)
  end
  if start then mark(lnum - 1, start, finish or #line, hl, 140) end
end

local function preview_panel(view, focused, width, g)
  local panel = { title = "Event preview", body = {} }
  local preview = view.preview
  if not focused or not focused.time then
    panel.body[1] = { { "Select a time bucket to preview its events", "SpecioAnalyticsMuted" } }
  elseif not focused.preview_rows then
    panel.body[1] = { { "Preview requires a newer specio-core", "SpecioAnalyticsMuted" } }
  elseif preview and preview.ready and #preview.rows > 0 then
    panel.note = "First " .. event_count(#preview.rows)
    for _, event in ipairs(preview.rows) do
      local timestamp = present(event.timestamp) and event.timestamp or "-"
      panel.body[#panel.body + 1] = {
        { pad(timestamp, 8, g), "SpecioAnalyticsMuted" },
        { "  " .. pad(event.severity_label or "LOG", 5, g) .. "  ", severity_highlight(event.severity) },
        { pad(event.message_preview or "", math.max(1, width - 21), g), "SpecioText" },
      }
    end
  else
    local label = "Loading matching events" .. g.ellipsis
    if preview and preview.failed then
      label = "Could not load event preview"
    elseif preview and preview.ready then
      label = "No events in the selected time range"
    end
    panel.body[1] = { { label, "SpecioAnalyticsMuted" } }
  end
  return panel
end

local function contains_time(region, old)
  return region and old and region.basis == old.basis and old.start >= region.start and old.start < region["end"]
end

local function find_focus(targets, old)
  if not old then return nil end
  for i, item in ipairs(targets) do
    if contains_time(item.time, old.time)
        or (old.severity and item.severity == old.severity)
        or (old.hour and vim.deep_equal(item.hour, old.hour))
        or (old.facet and vim.deep_equal(item.facet, old.facet))
        or (old.numeric and item.numeric and item.numeric.field == old.numeric.field
          and old.numeric.min >= item.numeric.min
          and (old.numeric.min < item.numeric.max or item.numeric.inclusive and old.numeric.min == item.numeric.max)) then
      return i
    end
  end
end

function View:render()
  if not self:visible() then return end
  local session = self.session
  local win = session:active_window()
  local width, height = layout.window_dimensions(win)
  session:note_rendered_size(width, height, win)
  local content = content_width(width)
  local inset = math.floor((width - content) / 2)
  local cfg = config.get()
  local g = text.glyphs(cfg.ui.icons)
  local unicode = icons.unicode(cfg.ui.icons) and vim.o.ambiwidth ~= "double"
  local data = self.chart
  local lines, marks, targets = {}, {}, {}
  local function mark(line, begin, finish, hl, priority)
    if hl and finish > begin then
      marks[#marks + 1] = { line, begin, finish, hl, priority }
    end
  end
  local function row(parts)
    local out = { string.rep(" ", inset) }
    local byte = inset
    for _, part in ipairs(charts.clip(parts or {}, content, g.ellipsis)) do
      out[#out + 1] = part[1]
      mark(#lines, byte, byte + #part[1], part[3], 85)
      mark(#lines, byte, byte + #part[1], part[2], 110)
      byte = byte + #part[1]
    end
    lines[#lines + 1] = parts and table.concat(out) or ""
  end
  local function note(value, hl)
    row({ { " " .. value, hl or "SpecioAnalyticsMuted" } })
  end
  local frame_glyphs = unicode and { "╭", "╮", "╰", "╯", "│", "─" } or { "+", "+", "+", "+", "|", "-" }
  local function panel_rows(panel, room, rows)
    local body = room - 4
    local border = "SpecioAnalyticsBorder"
    local function inside(parts)
      local line = { { frame_glyphs[5], border }, { " " } }
      vim.list_extend(line, charts.pad(parts or {}, body, g.ellipsis))
      line[#line + 1] = { " " }
      line[#line + 1] = { frame_glyphs[5], border }
      return line
    end
    local rule = string.rep(frame_glyphs[6], room - 2)
    local out = {
      { { frame_glyphs[1] .. rule .. frame_glyphs[2], border } },
      inside(charts.align({ { panel.title, "SpecioAnalyticsHeading" } },
        panel.note and { { panel.note, "SpecioAnalyticsMuted" } } or {}, body, g.ellipsis)),
    }
    for i = 1, rows do out[#out + 1] = inside(panel.body[i]) end
    out[#out + 1] = { { frame_glyphs[3] .. rule .. frame_glyphs[4], border } }
    return out
  end

  local function place_panel(left, left_width, right)
    local start = #lines
    local body_lines = math.max(#left.body, right and #right.body or 0)
    local left_rows = panel_rows(left, left_width, body_lines)
    local right_width = content - left_width - 2
    local right_rows = right and panel_rows(right, right_width, body_lines) or {}
    for i, parts in ipairs(left_rows) do
      row(right and charts.join(parts, right_rows[i], left_width, content, g.ellipsis) or parts)
    end
    local function add_targets(panel, from, room)
      for _, item in ipairs(panel.targets or {}) do
        item.top = start + 2 + item.top
        item.bottom = start + 2 + item.bottom
        item.from = inset + from + 2 + item.from
        item.to = inset + from + 2 + item.to
        item.panel = { row = start + 1, from = inset + from, to = inset + from + room }
        targets[#targets + 1] = item
      end
    end
    add_targets(left, 0, left_width)
    if right then add_targets(right, left_width + 2, right_width) end
  end

  local meta = session.events_meta
  local right_header = { { icons.get("events") .. " LOG ANALYTICS", "SpecioAnalyticsEvents" } }
  if meta and meta.paused then
    right_header[#right_header + 1] = { "   " .. icons.get("paused") .. " PAUSED", "SpecioAnalyticsWarning" }
  elseif meta and meta.following then
    right_header[#right_header + 1] = { "   " .. icons.get("live") .. " LIVE", "SpecioLiveBadge" }
  end
  local left_header = {
    { " " .. icons.get("analytics") .. " SPECIO  ", "SpecioAnalyticsEvents" },
    { session.name or "Untitled", "SpecioAnalyticsHeading" },
  }
  if content < 44 then right_header = { { "ANALYTICS", "SpecioAnalyticsEvents" } } end
  row(charts.align(left_header, right_header, content - 1, g.ellipsis))
  row({ { string.rep(g.rule, content), "SpecioAnalyticsBorder" } })

  local filter = require("specio.views.events").format_filter_badge(session.active_event_filter)
  if filter then note(icons.get("filter") .. " " .. filter, "SpecioFilter") end
  if meta and type(meta.notice) == "string" then note(meta.notice, "SpecioAnalyticsWarning") end

  local function severity_panel(room)
    local panel = { title = "Severity distribution", body = {}, targets = {} }
    local counts = data.counts
    local ordered = vim.deepcopy(levels)
    table.sort(ordered, function(a, b)
      local ca, cb = counts[a] or 0, counts[b] or 0
      if ca == cb then return a < b end
      return ca > cb
    end)
    local count_width = math.max(2, #integer(data.events))
    -- Keep a short, fixed-scale track so labels and exact figures carry most of the information.
    local bar_width = math.max(0, math.min(16, room - count_width - 17))
    for _, level in ipairs(ordered) do
      local count = counts[level] or 0
      if count > 0 then
        local label = level == "unknown" and "LOG" or level:upper()
        local hl = severity_highlight(level)
        local parts = { { pad(label, 6, g), hl } }
        if bar_width > 0 then
          parts[#parts + 1] = { " " }
          vim.list_extend(parts, charts.track(count, data.events, bar_width, unicode, hl))
        end
        local gap = math.max(1, room - charts.width(parts) - count_width - 7)
        parts[#parts + 1] = { string.rep(" ", gap) .. pad(integer(count), count_width, g, "right"), "SpecioText" }
        local percent = percentage(count, data.events)
        parts[#parts + 1] = { " " .. pad(percent, 6, g, "right"), "SpecioAnalyticsMuted" }
        panel.body[#panel.body + 1] = parts
        local line = #panel.body
        panel.targets[#panel.targets + 1] = {
          label = label .. g.sep .. event_count(count) .. g.sep .. percent,
          severity = level, top = line, bottom = line, from = 0, to = charts.width(parts),
        }
      end
    end
    if #panel.body == 0 then panel.body[1] = { { "No matching events", "SpecioAnalyticsMuted" } } end
    return panel
  end

  local function chart_panel(name, mode, panel_width, chart_height)
    local panel = { title = name, body = {}, targets = {} }
    local hist = mode == "histogram"
    local source = hist and data.histogram or data.timeline or {}
    if #source == 0 then
      panel.body[1] = { { hist and "No numeric values" or "No usable timestamps", "SpecioAnalyticsMuted" } }
      return panel
    end
    if not hist then
      panel.note = duration(data.interval) .. "/bucket"
      if data.basis == "utc" then panel.note = panel.note .. g.sep .. "UTC" end
    end
    local body_width = panel_width - 4
    local margin = body_width >= 34 and 7 or 4
    local room = body_width - margin
    -- A resize can leave more old buckets than fit until the adjusted aggregation returns.
    if #source > room then
      panel.body[1] = { { "Resizing chart" .. g.ellipsis, "SpecioAnalyticsMuted" } }
      return panel
    end
    local graph, slots, ticks
    if mode == "metric" then
      local values = {}
      for _, bin in ipairs(source) do
        values[#values + 1] = present(bin.metric) and bin.metric[self.stat] or false
      end
      graph, slots, ticks = charts.series(values, room, chart_height, unicode)
      if not ticks[1] then
        panel.body[1] = { { "No timestamped values for this metric", "SpecioAnalyticsMuted" } }
        return panel
      end
    else
      local bars = {}
      local fatal = unicode and "╏" or "!"
      local error_bar = unicode and "▌" or "+"
      for _, bin in ipairs(source) do
        local bar = {}
        if mode == "severity" then
          for _, level in ipairs(levels) do
            local glyph = level == "fatal" and fatal or level == "error" and error_bar or nil
            bar[#bar + 1] = { bin.counts[level] or 0, severity_highlight(level), glyph }
          end
        elseif hist then
          bar[1] = { bin.count, "SpecioChartMetric" }
        else
          local errors, fatals = bin.counts.error or 0, bin.counts.fatal or 0
          bar[1] = { bin.count - errors - fatals, "SpecioChartVolume" }
          bar[2] = { errors, "SpecioChartError", error_bar }
          bar[3] = { fatals, "SpecioChartFatal", fatal }
        end
        bars[#bars + 1] = bar
      end
      graph, slots, ticks = charts.bars(bars, room, chart_height, unicode)
    end
    local y_edge = unicode and "│" or "|"
    for i, parts in ipairs(graph) do
      local line = {
        { pad(ticks[i] and number(ticks[i]) or "", margin - 2, g, "right"), "SpecioAnalyticsMuted" },
        { " " .. y_edge, "SpecioAnalyticsBorder" },
      }
      panel.body[#panel.body + 1] = vim.list_extend(line, parts)
    end
    panel.body[#panel.body + 1] = {
      { pad(mode ~= "metric" and "0" or "", margin - 2, g, "right"), "SpecioAnalyticsMuted" },
      { " " .. (unicode and "└" or "+") .. string.rep(g.rule, room), "SpecioAnalyticsBorder" },
    }

    local start = source[1]
    local finish = source[#source]
    local day_span = not hist and data.basis == "utc"
      and math.floor(start.start / 86400) ~= math.floor(finish["end"] / 86400)
    local function tick(value)
      if hist then return number(value) end
      if day_span then return os.date(room >= 55 and "!%m-%d %H:%M" or "!%m-%d", value) end
      return at(value, data.basis, true)
    end
    local first_label = tick(hist and start.min or start.start)
    local end_label = tick(hist and finish.max or finish["end"])
    panel.body[#panel.body + 1] = axis_row(room, margin, first_label, end_label, function(ratio)
      local index = math.min(#source, math.floor(#source * ratio) + 1)
      return tick(hist and source[index].min or source[index].start)
    end)

    for i, slot in ipairs(slots) do
      local item = source[i]
      local spec
      if hist then
        spec = {
          label = number(item.min) .. " - " .. number(item.max) .. g.sep .. integer(item.count) .. " samples",
          numeric = { field = self.metric, min = item.min, max = item.max, inclusive = item.inclusive },
        }
      else
        local suffix = present(item.metric) and (g.sep .. self.stat .. " " .. number(item.metric[self.stat])) or ""
        local errors, fatal = item.counts.error or 0, item.counts.fatal or 0
        if errors + fatal > 0 then
          suffix = suffix .. g.sep .. integer(errors) .. " error / " .. integer(fatal) .. " fatal"
        end
        spec = {
          label = range_label(item.start, item["end"], data.basis) .. g.sep .. event_count(item.count) .. suffix,
          time = { basis = data.basis, start = item.start, ["end"] = item["end"] },
          preview_rows = item.preview_rows,
          count = item.count,
        }
      end
      spec.top, spec.bottom = 1, #graph + 1
      spec.from, spec.to = margin + slot.from, margin + slot.to
      spec.axis = margin + slot.center
      panel.targets[#panel.targets + 1] = spec
    end

    local legend = {}
    if mode == "volume" then
      legend = {
        { unicode and "▌ " or "# ", "SpecioChartVolume" }, { "Other   ", "SpecioAnalyticsMuted" },
        { unicode and "▌ " or "+ ", "SpecioChartError" }, { "Error   ", "SpecioAnalyticsMuted" },
        { unicode and "╏ " or "! ", "SpecioChartFatal" }, { "Fatal", "SpecioAnalyticsMuted" },
      }
    elseif mode == "severity" then
      for _, level in ipairs(levels) do
        if (data.counts[level] or 0) > 0 then
          legend[#legend + 1] = { (level == "fatal" and (unicode and "╏ " or "! ") or "") .. level:upper() .. "  ",
            severity_highlight(level) }
        end
      end
    elseif mode == "histogram" then
      legend = { { "Sample counts per bin", "SpecioAnalyticsMuted" } }
    end
    if #legend > 0 then panel.body[#panel.body + 1] = legend end
    return panel
  end

  local function ranking_panel(label, ranks, field)
    local panel = { title = label, body = {}, targets = {} }
    if #ranks == 0 then
      panel.body[1] = { { field and "No values in this field" or "No error messages", "SpecioAnalyticsMuted" } }
      return panel
    end
    panel.note = #ranks < 8 and (#ranks .. (field and " distinct values" or " distinct messages")) or "Top 8 shown"
    local room = content - 4
    local show_bars = room >= 62 and ranks[1].count > ranks[#ranks].count and ranks[1].count > 1
    local components, messages, component_width = {}, {}, 0
    for i, item in ipairs(ranks) do
      local component, message = item.label:match("^%[([^%]]+)%]%s+(.+)$")
      components[i], messages[i] = component, message or item.label
      component_width = math.max(component_width, api.nvim_strwidth(component or ""))
    end
    component_width = room >= 48 and math.min(component_width, 16) or 0
    for i, item in ipairs(ranks) do
      local count = (item.approximate and "~" or "") .. integer(item.count)
      local count_label = room >= 48 and (count .. (item.count == 1 and " event" or " events")) or count
      local parts = {}
      if not field then parts[1] = { (unicode and "×" or "x") .. " ", "SpecioAnalyticsError" } end
      if component_width > 0 then
        parts[#parts + 1] = { pad(components[i] or "", component_width, g) .. "  ", "SpecioAnalyticsEvents" }
      end
      local bar_width = show_bars and math.min(14, math.floor(room / 6)) or 0
      local name_width = room - charts.width(parts) - api.nvim_strwidth(count_label) - 2 - bar_width
      parts[#parts + 1] = { pad(component_width > 0 and messages[i] or item.label,
        math.max(1, name_width - (show_bars and 2 or 0)), g), "SpecioText" }
      if show_bars then
        parts[#parts + 1] = { "  " }
        vim.list_extend(parts, charts.track(item.count, ranks[1].count, bar_width, unicode,
          field and "SpecioChartVolume" or "SpecioChartError"))
      end
      parts[#parts + 1] = { "  " .. count_label, "SpecioAnalyticsMuted" }
      panel.body[#panel.body + 1] = parts
      panel.targets[#panel.targets + 1] = {
        label = item.label .. g.sep .. count_label,
        facet = { field = field, value = item.value, pattern = not field and self.patterns == true },
        top = i, bottom = i, from = 0, to = room,
      }
    end
    return panel
  end

  local function heatmap()
    local panel = { title = "Activity by hour", body = {}, targets = {} }
    if data.timed == 0 then
      panel.body[1] = { { "No usable timestamps", "SpecioAnalyticsMuted" } }
      return panel
    end
    local days = { "Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun" }
    local intensity = unicode and { "·", "░", "▒", "▓", "█" } or { ".", "-", "+", "*", "#" }
    local peak = 0
    for _, day in ipairs(data.heatmap) do
      for _, count in ipairs(day) do peak = math.max(peak, count) end
    end
    local step = content >= 58 and 2 or 1
    local block = content >= 33 and 24 or 12
    for hour_start = 0, 23, block do
      local axis = { { "      " } }
      for hour = hour_start, hour_start + block - 1, 6 do
        axis[#axis + 1] = { pad(string.format("%02d", hour), 6 * step, g), "SpecioAnalyticsMuted" }
      end
      panel.body[#panel.body + 1] = axis
      for i, day in ipairs(data.heatmap) do
        local label = data.basis == "utc" and days[i] or "Day"
        local parts = { { pad(label, 6, g), "SpecioAnalyticsMuted" } }
        local line = #panel.body + 1
        for hour = hour_start, hour_start + block - 1 do
          local count = day[hour + 1] or 0
          local level = count == 0 and 1 or math.min(5, math.ceil(4 * count / math.max(peak, 1)) + 1)
          parts[#parts + 1] = { intensity[level] .. (step == 2 and " " or ""),
            count == 0 and "SpecioChartTrack" or "SpecioChartVolume" }
          local col = 6 + (hour - hour_start) * step
          panel.targets[#panel.targets + 1] = {
            label = string.format("%s %02d:00%s%s", label, hour, g.sep, event_count(count)),
            hour = { basis = data.basis, weekday = data.basis == "utc" and i - 1 or nil, hour = hour },
            top = line, bottom = line, from = col, to = col + step,
          }
        end
        panel.body[#panel.body + 1] = parts
      end
    end
    return panel
  end

  if session.backend_lost then
    note("Core disconnected. Refresh to reconnect.", "SpecioError")
  elseif self.error then
    note(self.error, "SpecioError")
  elseif data then
    if height >= 25 then row() end
    local label = modes[self.mode]
    if self.mode == "overview" then
      local elapsed = data.timed > 1 and data.to - data.from or 0
      local rate = elapsed > 0 and data.timed / elapsed or nil
      local errors = data.counts.error or 0
      local fatal = data.counts.fatal or 0
      local warnings = data.counts.warn or 0
      local cards = {
        { "TOTAL EVENTS", integer(data.events), integer(data.timed) .. " timestamped", "SpecioAnalyticsHeading" },
        { "ERRORS + FATAL", integer(errors + fatal), integer(errors) .. " error / " .. integer(fatal) .. " fatal", "SpecioAnalyticsError" },
        { "WARNINGS", integer(warnings), percentage(warnings, data.events) .. " of events", "SpecioAnalyticsWarning" },
        { "AVG. RATE", rate and (rate >= 0.01 and string.format("%.2f", rate) or number(rate)) .. "/s" or "-",
          rate and (event_count(data.timed) .. " / " .. duration(elapsed)) or "Needs a time span", "SpecioAnalyticsEvents" },
      }
      local per_row = content >= 70 and 4 or 2
      local gap = per_row == 4 and 2 or 1
      local card_space = content - gap * (per_row - 1)
      local card_width = math.floor(card_space / per_row)
      local card_extra = card_space % per_row
      for from = 1, 4, per_row do
        for line = 1, 3 do
          local parts = {}
          for i = from, from + per_row - 1 do
            local cells = card_width + (i - from < card_extra and 1 or 0)
            parts[#parts + 1] = { pad(" " .. cards[i][line], cells, g),
              line == 2 and cards[i][4] or "SpecioAnalyticsMuted", "SpecioAnalyticsCard" }
            if i < from + per_row - 1 then parts[#parts + 1] = { string.rep(" ", gap) } end
          end
          row(parts)
        end
        if from == 1 and per_row == 2 then row() end
      end
      local room = plot_room(self.mode, content)
      local side = room < content
      if height >= 25 or not side then row() end
      local sparse = data.timed <= 24
      local chart_height = sparse and (height >= 24 and 6 or 4)
        or math.min(11, math.max(5, height - (side and 16 or 23)))
      local volume = chart_panel("Event volume", "volume", room, chart_height)
      if side then
        place_panel(volume, room, severity_panel(content - room - 6))
      else
        place_panel(volume, room)
        row()
        place_panel(severity_panel(content - 4), content)
      end
      if height >= 25 or not side then row() end
      place_panel(ranking_panel(self.patterns and "Frequent error patterns" or "Most frequent errors", data.errors), content)
    elseif self.mode == "fields" then
      place_panel(ranking_panel("Frequency by " .. (self.field or "field"), data.categories, self.field), content)
    elseif self.mode == "errors" then
      place_panel(ranking_panel(self.patterns and "Frequent error patterns" or label, data.errors), content)
    elseif self.mode == "heatmap" then
      place_panel(heatmap(), content)
    else
      local metric = present(data.metric) and data.metric or nil
      if self.mode == "metric" or self.mode == "histogram" then
        label = label .. g.sep .. (self.metric or "Choose numeric field")
        if metric then
          local sampled = metric.samples < metric.count and (" (" .. integer(metric.samples) .. " sampled)") or ""
          note(integer(metric.count) .. " values" .. sampled .. g.sep .. "Mean " .. number(metric.mean)
            .. g.sep .. "p50 " .. number(metric.p50) .. g.sep .. "p95 " .. number(metric.p95)
            .. g.sep .. "p99 " .. number(metric.p99))
        end
      end
      local chart_height = data.timed <= 24 and 6 or math.min(13, math.max(5, height - 12))
      place_panel(chart_panel(label, self.mode, content, chart_height), content)
    end
  else
    note("Aggregating indexed events" .. g.ellipsis)
  end

  self.selected = find_focus(targets, self.targets[self.selected])
    or math.max(1, math.min(self.selected, #targets))
  self.targets = targets
  local anchor_index = find_focus(targets, self.anchor and { time = self.anchor } or nil)
  self.anchor = anchor_index and targets[anchor_index].time or nil
  local focused = targets[self.selected]
  local lo, hi = self.selected, self.selected
  if anchor_index and focused and focused.time then lo, hi = math.min(lo, anchor_index), math.max(hi, anchor_index) end

  self:update_preview(focused, lo, hi)
  if self.preview_enabled then
    row()
    place_panel(preview_panel(self, focused, content, g), content)
  end

  if focused then
    focus_span(lines, mark, focused.panel.row, focused.panel.from, focused.panel.to, "SpecioAnalyticsEvents")
    for i = lo, hi do
      local area = targets[i]
      for lnum = area.top, area.bottom do
        focus_span(lines, mark, lnum, area.from, area.to, "SpecioChartSelected")
      end
      if area.axis then
        focus_span(lines, mark, area.bottom, area.from, area.to, "SpecioAnalyticsEvents")
      end
    end
  end
  if focused or data then
    local label = focused and focused.label or ""
    if focused and focused.time then
      local span = focused.time
      local count = focused.count or 0
      if self.anchor then
        count = 0
        for i = lo, hi do count = count + (targets[i].count or 0) end
        span = { start = math.min(self.anchor.start, span.start),
          ["end"] = math.max(self.anchor["end"], span["end"]), basis = span.basis }
        label = range_label(span.start, span["end"], span.basis) .. g.sep .. event_count(count)
      end
      if content < 55 then
        label = event_count(count) .. g.sep .. at(span.start, span.basis, true)
          .. " - " .. at(span["end"], span.basis, true)
      end
    end
    local warning
    if data and data.timed < data.events then
      warning = (unicode and "△ " or "! ") .. integer(data.events - data.timed) .. " without comparable time"
    elseif data and data.basis == "clock" then
      warning = "Time of day"
    end
    local details = label ~= "" and { { " " .. label, "SpecioAnalyticsEvents" } } or {}
    if warning and content < 76 then
      row(details)
      note(warning, "SpecioAnalyticsWarning")
    else
      row(charts.align(details, warning and { { warning, "SpecioAnalyticsWarning" } } or {}, content - 1, g.ellipsis))
    end
  end
  if chrome.show_hints() then
    while #lines < height - 1 do row() end
    local footer = {}
    chrome.footer(footer, function(_, begin, finish, hl, priority)
      if hl == "SpecioHintDesc" then hl = "SpecioAnalyticsMuted" end
      if hl == "SpecioHintKey" then hl = "SpecioAnalyticsEvents" end
      mark(#lines, begin + inset, finish + inset, hl, priority)
    end, "analytics", self, content, g)
    lines[#lines + 1] = string.rep(" ", inset) .. footer[1]
  end

  local buf = session.buf
  api.nvim_buf_clear_namespace(buf, NS, 0, -1)
  vim.bo[buf].modifiable = true
  api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
  for _, item in ipairs(marks) do
    api.nvim_buf_set_extmark(buf, NS, item[1], item[2], {
      end_col = item[3], hl_group = item[4], priority = item[5],
    })
  end
  if focused and win and api.nvim_win_is_valid(win) and api.nvim_win_get_buf(win) == buf then
    -- Keep the cursor in the gutter. The shaded bucket and its axis mark carry focus.
    api.nvim_win_set_cursor(win, { focused.bottom, math.max(0, inset - 1) })
  end
end

function View:change_mode(mode)
  if self.mode ~= mode then
    self.mode, self.selected, self.anchor, self.targets = mode, 1, nil, {}
  end
  self:render()
  self:ensure_viewport_loaded()
end

function View:pick_field(mode)
  local function show_fields()
    local fields = vim.tbl_filter(function(field) return mode == "fields" or field.numeric > 0 end,
      self.chart and self.chart.fields or {})
    if #fields == 0 then
      vim.notify(mode == "fields" and "Specio: no structured fields in these events"
        or "Specio: no numeric fields in these events", vim.log.levels.INFO)
      return
    end
    modal.select(fields, {
      title = mode == "fields" and "Chart structured field" or "Chart numeric field",
      icon = "chart",
      format_item = function(field)
        return string.format("%s  (%s values)", field.name, integer(mode == "fields" and field.count or field.numeric))
      end,
    }, function(field)
      if not field or not self:visible() then return end
      self:cancel()
      if mode == "fields" then self.field = field.name else self.metric = field.name end
      self:change_mode(mode)
    end)
  end
  if self.chart then show_fields() else self.after = show_fields end
end

function View:show_metric_stat()
  modal.select({ "mean", "p50", "p95", "p99", "max" }, { title = "Metric statistic", icon = "chart" }, function(value)
    if value and self:visible() then self.stat = value; self:render() end
  end)
end

function View:pick_interval()
  modal.select({
    { name = "Automatic" }, { name = "1 second", value = 1 }, { name = "10 seconds", value = 10 },
    { name = "1 minute", value = 60 }, { name = "5 minutes", value = 300 },
    { name = "1 hour", value = 3600 }, { name = "1 day", value = 86400 },
  }, { title = "Aggregation interval", icon = "chart", format_item = function(item) return item.name end },
    function(item)
      if not item or not self:visible() then return end
      self:cancel()
      self.interval, self.anchor = item.value, nil
      self:ensure_viewport_loaded()
    end)
end

function View:pick_range()
  local chart = self.chart
  local items = { { label = "Clear time range" } }
  if chart and chart.timed > 0 then
    vim.list_extend(items, {
      { label = "Last minute of recorded events", seconds = 60 },
      { label = "Last 5 minutes of recorded events", seconds = 300 },
      { label = "Last hour of recorded events", seconds = 3600 },
      { label = "Last day of recorded events", seconds = 86400 },
    })
  end
  modal.select(items, { title = "Filter time range", icon = "filter", format_item = function(item) return item.label end },
    function(item)
      if not item or not self:visible() then return end
      local spec = vim.deepcopy(self.session.active_event_filter or {})
      spec.time_range = item.seconds and { basis = chart.basis, start = chart.to - item.seconds + 1, ["end"] = chart.to + 1 } or nil
      self.session.views.events:set_filter(spec)
    end)
end

function View:toggle_range()
  local item = self.targets[self.selected]
  if item and item.time then
    self.anchor = not self.anchor and vim.deepcopy(item.time) or nil
    self:render()
  end
end

function View:toggle_patterns()
  self:cancel()
  self.patterns = not self.patterns
  self:ensure_viewport_loaded()
end

function View:drill()
  local item = self.targets[self.selected]
  if not item then return end
  local session = self.session
  local view = session.views.events
  if view.loading_message then return end
  local origin = {
    filter = vim.deepcopy(session.active_event_filter or {}),
    target = item,
    anchor = self.anchor,
  }
  local spec = vim.deepcopy(origin.filter)
  if item.time then
    local time = vim.deepcopy(item.time)
    local anchor = self.anchor
    if anchor and anchor.basis == time.basis then
      time.start = math.min(time.start, anchor.start)
      time["end"] = math.max(time["end"], anchor["end"])
    end
    if present(spec.time_range) and spec.time_range.basis == time.basis then
      time.start = math.max(time.start, spec.time_range.start)
      time["end"] = math.min(time["end"], spec.time_range["end"])
    end
    spec.time_range = time
  elseif item.hour then
    spec.hour = item.hour
  elseif item.severity then
    spec.severities = { item.severity }
  elseif item.facet then
    spec.facets = spec.facets or {}
    spec.facets[#spec.facets + 1] = item.facet
  elseif item.numeric then
    spec.numeric = spec.numeric or {}
    spec.numeric[#spec.numeric + 1] = item.numeric
  end
  view:set_filter(spec, function(err)
    if not err and self:visible() then
      self.drill_origin = origin
      self.anchor = nil
      session:switch_view("events")
      view:jump_to_row(0)
    end
  end)
end

function View:return_from_drill()
  local origin = self.drill_origin
  if not origin then return false end
  if origin.returning then return true end

  origin.returning = true
  local session = self.session
  session.views.events:set_filter(origin.filter, function(err)
    if self.drill_origin ~= origin then return end
    origin.returning = nil
    if err or session.active_view ~= "events" then return end
    self.selected = find_focus(self.targets, origin.target) or self.selected
    self.anchor = origin.anchor
    session:switch_view("analytics")
  end)
  return true
end

function View:export()
  local chart = self.chart
  if not chart then return end
  local value = vim.json.encode({
    chart = chart, filters = self.session.active_event_filter,
    mode = self.mode, field = self.field, metric = self.metric, statistic = self.stat,
  })
  modal.select({ "Copy chart JSON", "Write chart JSON to a new file" }, {
    title = "Export chart data", icon = "export",
  }, function(chosen)
    if chosen == "Copy chart JSON" then
      vim.fn.setreg('"', value)
      pcall(vim.fn.setreg, "+", value)
      vim.notify("Specio: copied chart JSON")
    elseif chosen then
      modal.input({ title = "Chart export path", completion = "file", icon = "export" }, function(path)
        if not path or vim.trim(path) == "" then return end
        path = vim.fn.expand(vim.trim(path))
        local file, err = vim.uv.fs_open(path, "wx", tonumber("600", 8))
        if not file then vim.notify("Specio: " .. err, vim.log.levels.ERROR); return end
        local written, failure = vim.uv.fs_write(file, value .. "\n", 0)
        vim.uv.fs_close(file)
        if written ~= #value + 1 then
          vim.uv.fs_unlink(path)
          vim.notify("Specio: " .. (failure or "incomplete chart export"), vim.log.levels.ERROR)
        else
          vim.notify("Specio: exported chart JSON")
        end
      end)
    end
  end)
end

function View:move(step, across_rows)
  if #self.targets == 0 then return end
  local current = self.targets[self.selected]
  local next_index = self.selected
  repeat
    next_index = (next_index - 1 + step) % #self.targets + 1
  until not across_rows or next_index == self.selected or self.targets[next_index].top ~= current.top
  self.selected = next_index
  self:render()
end

function View:activate()
  local session = self.session
  if config.get().keymaps.enabled then
    local function map(key, fn)
      vim.keymap.set("n", key, fn, { buffer = session.buf, silent = true, nowait = true })
    end
    for _, spec in ipairs({ { "h", -1 }, { "l", 1 }, { "<Left>", -1 }, { "<Right>", 1 },
      { "k", -1, true }, { "j", 1, true }, { "<Up>", -1, true }, { "<Down>", 1, true } }) do
      map(spec[1], function() self:move(spec[2], spec[3]) end)
    end
    local function click(drill)
      local pointer = vim.fn.getmousepos()
      local win = session:active_window()
      if pointer.winid ~= win then return end
      local info = vim.fn.getwininfo(win)[1]
      local col = pointer.wincol - (info.textoff or 0) - 1
      for i, item in ipairs(self.targets) do
        if pointer.line >= item.top and pointer.line <= item.bottom and col >= item.from and col < item.to then
          self.selected = i
          if drill then self:drill() else self:render() end
          return
        end
      end
    end
    map("<LeftMouse>", function() click(false) end)
    map("<2-LeftMouse>", function() click(true) end)
    registry.bind(context.for_view(session, "analytics", self))
  end
  self:render()
  self:ensure_viewport_loaded()
  session.views.events:activate_follow()
end

return M
