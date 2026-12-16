local config = require("specio.config")
local modal = require("specio.ui.modal")
local actions = require("specio.actions.registry")
local action_context = require("specio.actions.context")
local chrome = require("specio.ui.chrome")
local icons = require("specio.ui.icons")
local highlights = require("specio.ui.highlights")
local inspector = require("specio.ui.inspector")
local layout = require("specio.ui.layout")
local protocol = require("specio.core.protocol")
local text = require("specio.utils.text")

local M = {}

local NS = vim.api.nvim_create_namespace("specio_events_view")
local PAGE_SIZE = 150

local SEVERITY_ORDER = { "trace", "debug", "info", "warn", "error", "fatal", "unknown" }
local VALID_SEVERITIES = {
  trace = "trace",
  trc = "trace",
  debug = "debug",
  dbg = "debug",
  info = "info",
  inf = "info",
  warn = "warn",
  warning = "warn",
  wrn = "warn",
  error = "error",
  err = "error",
  fatal = "fatal",
  critical = "fatal",
  crit = "fatal",
  panic = "fatal",
  unknown = "unknown",
  log = "unknown",
}

local EventsView = {}
EventsView.__index = EventsView

---Parse search/filter input with optional `re:` (regex) and `cs:` (case-sensitive) prefixes.
---@param input string
---@return table { query, mode, case_sensitive }
function M.parse_search_input(input)
  local mode = "plain"
  local case_sensitive = false
  local rest = input or ""

  while true do
    if vim.startswith(rest, "re:") then
      mode = "regex"
      rest = rest:sub(4)
    elseif vim.startswith(rest, "cs:") then
      case_sensitive = true
      rest = rest:sub(4)
    else
      break
    end
  end

  return {
    query = rest,
    mode = mode,
    case_sensitive = case_sensitive,
  }
end

---Parse comma/space-separated severity names into canonical deduplicated list.
---@param input string
---@return string[]
function M.parse_severity_list(input)
  local seen = {}
  local out = {}
  for token in (input or ""):gmatch("[^,%s]+") do
    local canon = VALID_SEVERITIES[token:lower()]
    if canon and not seen[canon] then
      seen[canon] = true
      table.insert(out, canon)
    end
  end
  return out
end

---Format a concise badge summarizing the active event filter (or nil if none).
---@param spec table|nil
---@return string|nil
function M.format_filter_badge(spec)
  if type(spec) ~= "table" then
    return nil
  end
  local parts = {}
  local sevs = spec.severities or {}
  if #sevs > 0 then
    local labels = {}
    for _, s in ipairs(sevs) do
      table.insert(labels, s == "unknown" and "LOG" or s:upper())
    end
    table.insert(parts, table.concat(labels, ","))
  end
  local q = spec.query
  if q and q ~= vim.NIL and q ~= "" then
    if spec.mode == "regex" then
      table.insert(parts, "/" .. q .. "/")
    else
      table.insert(parts, '"' .. q .. '"')
    end
  end
  if type(spec.time_range) == "table" then
    local range = spec.time_range
    local function time_label(value)
      if range.basis == "clock" then
        return os.date("!%H:%M:%S", value)
      end
      return os.date("!%m-%d %H:%M:%S", value)
    end
    parts[#parts + 1] = time_label(range.start) .. " - " .. time_label(range["end"])
  end
  if type(spec.hour) == "table" then
    local days = { "Mon", "Tue", "Wed", "Thu", "Fri", "Sat", "Sun" }
    local day = type(spec.hour.weekday) == "number" and days[spec.hour.weekday + 1] or nil
    parts[#parts + 1] = (day and day .. " " or "") .. string.format("%02d:00", spec.hour.hour)
  end
  for _, facet in ipairs(spec.facets or {}) do
    local field = type(facet.field) == "string" and facet.field or (facet.pattern and "Error pattern" or "Error")
    parts[#parts + 1] = field .. "=" .. facet.value
  end
  for _, band in ipairs(spec.numeric or {}) do
    parts[#parts + 1] = string.format("%s %.4g-%.4g", band.field, band.min, band.max)
  end
  if #parts == 0 then
    return nil
  end
  return table.concat(parts, " + ")
end

---@param session table
---@return table
function M.new(session)
  local self = setmetatable({
    session = session,
    row_offset = 0,
    cursor_idx = 0,
    pages = {}, -- [page_idx] = EventDto[]
    page_lru = {},
    inflight_pages = {},
    loading_message = nil,
    error_message = nil,
    search_query = nil,
    last_search_input = "",
    search_matches = {},
    search_match_map = {}, -- [view_index] = match_idx
    search_total = 0,
    search_truncated = false,
    current_match_idx = nil,
    auto_follow_initialized = false,
    follow_suspended_on_hide = false,
    follow_suspended_on_view_switch = false,
    unsubscribe_appended = nil,
  }, EventsView)

  if session.client and session.client.on_notification then
    self.unsubscribe_appended = session.client:on_notification("events.appended", function(params)
      self:_on_events_appended(params)
    end)
  end

  return self
end

function EventsView:destroy()
  if self.unsubscribe_appended then
    self.unsubscribe_appended()
    self.unsubscribe_appended = nil
  end
end

function EventsView:_max_cached_pages()
  local max_ev = config.get().logs.max_cached_events or 10000
  return math.max(8, math.floor(max_ev / PAGE_SIZE))
end

function EventsView:_metrics()
  local cfg = config.get()
  local win = self.session.active_window and self.session:active_window()
    or (self.session.workspace and self.session.workspace.win)
  local win_w, win_h = layout.window_dimensions(win)
  -- Title (1) + separator (1) + column header (1) + separator (1) = 4 lines
  local header_lines = 4
  local footer_lines = 0
  if cfg.ui.show_status or chrome.show_hints() then
    footer_lines = 1 + (cfg.ui.show_status and 1 or 0) + (chrome.show_hints() and 1 or 0)
  end
  local body_h = math.max(1, win_h - header_lines - footer_lines)
  return body_h, win_w, header_lines
end

function EventsView:event_count()
  local meta = self.session.events_meta
  if not meta then
    return 0
  end
  return meta.filtered_events or meta.total_events or 0
end

function EventsView:is_following()
  local meta = self.session.events_meta
  return meta ~= nil and meta.following == true
end

function EventsView:is_paused()
  local meta = self.session.events_meta
  return meta ~= nil and meta.paused == true
end

function EventsView:invalidate_cache()
  self.pages = {}
  self.page_lru = {}
  self.inflight_pages = {}
end

function EventsView:reset_from_session()
  self:invalidate_cache()
  self:clear_search()
  self:clamp_cursor()
end

function EventsView:clear_search()
  self.search_query = nil
  self.search_matches = {}
  self.search_match_map = {}
  self.search_total = 0
  self.search_truncated = false
  self.current_match_idx = nil
end

function EventsView:_touch_page(page_idx)
  for i = #self.page_lru, 1, -1 do
    if self.page_lru[i] == page_idx then
      table.remove(self.page_lru, i)
      break
    end
  end
  table.insert(self.page_lru, page_idx)
  local max_pages = self:_max_cached_pages()
  while #self.page_lru > max_pages do
    local oldest = table.remove(self.page_lru, 1)
    self.pages[oldest] = nil
  end
end

function EventsView:get_cached_event(view_idx)
  local page_idx = math.floor(view_idx / PAGE_SIZE)
  local page = self.pages[page_idx]
  if not page then
    return nil
  end
  return page[(view_idx % PAGE_SIZE) + 1]
end

function EventsView:clamp_cursor()
  local total = self:event_count()
  local body_h = self:_metrics()
  if total == 0 then
    self.cursor_idx = 0
    self.row_offset = 0
    return
  end
  self.cursor_idx = math.max(0, math.min(total - 1, self.cursor_idx))
  if self.cursor_idx < self.row_offset then
    self.row_offset = self.cursor_idx
  elseif self.cursor_idx >= self.row_offset + body_h then
    self.row_offset = self.cursor_idx - body_h + 1
  end
  local max_offset = math.max(0, total - body_h)
  self.row_offset = math.max(0, math.min(max_offset, self.row_offset))
end

function EventsView:fetch_page(page_idx, cb)
  if self.inflight_pages[page_idx] then
    return
  end
  self.inflight_pages[page_idx] = true
  local expected_src_rev = self.session.source_revision
  local expected_view_rev = self.session.view_revision

  self.session.client:request("events.viewport", {
    session_id = self.session.session_id,
    offset = page_idx * PAGE_SIZE,
    limit = PAGE_SIZE,
    max_message_chars = 512,
  }, function(err, res)
    self.inflight_pages[page_idx] = nil
    if self.session.closed then
      return
    end
    if err then
      self.error_message = protocol.format_error(err)
      if self.session.active_view == "events" then
        self:render()
      end
      if cb then
        cb(err, nil)
      end
      return
    end
    if
      res.source_revision ~= expected_src_rev
      or res.view_revision ~= expected_view_rev
    then
      -- Revision moved ahead while in flight (e.g. live follow appended new events); ignore stale page.
      if cb then
        cb(nil, nil)
      end
      return
    end

    self.error_message = nil
    self.session.stale = res.stale == true
    if res.events_meta then
      self.session.events_meta = res.events_meta
    end
    if res.active_event_filter then
      self.session.active_event_filter = res.active_event_filter
    end
    self.pages[page_idx] = res.events or {}
    self:_touch_page(page_idx)
    self:clamp_cursor()

    if self.session.active_view == "events" then
      self:render()
    end
    if cb then
      cb(nil, res)
    end
  end)
end

function EventsView:ensure_viewport_loaded(cb)
  if self.session.closed or self.session.backend_lost then
    if cb then
      cb(nil, nil)
    end
    return
  end
  if self.session.is_visible and not self.session:is_visible() then
    if cb then
      cb(nil, nil)
    end
    return
  end
  -- If lazily opening Event Stream (e.g. on JSONL), fetch page 0 first to bootstrap metadata.
  if not self.session.events_meta then
    self:fetch_page(0, cb)
    return
  end

  local total = self:event_count()
  if total == 0 then
    if cb then
      cb(nil, nil)
    end
    return
  end

  local body_h = self:_metrics()
  local first_row = math.max(0, self.row_offset)
  local last_row = math.min(total - 1, self.row_offset + body_h - 1)
  local p1 = math.floor(first_row / PAGE_SIZE)
  local p2 = math.floor(last_row / PAGE_SIZE)

  local needed = {}
  for p = p1, p2 do
    if not self.pages[p] and not self.inflight_pages[p] then
      table.insert(needed, p)
    end
  end

  if #needed == 0 then
    if cb then
      cb(nil, nil)
    end
    return
  end

  local remaining = #needed
  for _, p in ipairs(needed) do
    self:fetch_page(p, function(err, res)
      remaining = remaining - 1
      if remaining == 0 and cb then
        cb(err, res)
      end
    end)
  end
end

-- === Live Follow ===

function EventsView:_on_events_appended(params)
  if self.session.closed or not params or params.session_id ~= self.session.session_id then
    return
  end

  if params.view_revision and params.view_revision < self.session.view_revision then return end

  self.session.source_revision = params.source_revision or self.session.source_revision
  self.session.view_revision = params.view_revision or self.session.view_revision

  local meta = self.session.events_meta or {}
  meta.total_events = params.total_events or meta.total_events or 0
  meta.filtered_events = params.filtered_events or meta.filtered_events or 0
  meta.counts = params.counts or meta.counts
  if params.notice and params.notice ~= vim.NIL then
    meta.notice = params.notice
  elseif not params.rotated_or_truncated and (params.new_events or 0) > 0 then
    meta.notice = nil
  end
  self.session.events_meta = meta
  self.session.stale = false

  self:invalidate_cache()
  if params.rotated_or_truncated then
    self:clear_search()
  end

  local total = self:event_count()
  if meta.following and not meta.paused then
    local body_h = self:_metrics()
    if total > 0 then
      self.cursor_idx = total - 1
      self.row_offset = math.max(0, total - body_h)
    else
      self.cursor_idx = 0
      self.row_offset = 0
    end
  else
    self:clamp_cursor()
  end

  if self.session.active_view == "events" and (not self.session.is_visible or self.session:is_visible()) then
    self:render()
    self:ensure_viewport_loaded()
  elseif self.session.active_view == "analytics" and self.session:is_visible() then
    local view = self.session.views.analytics
    if params.rotated_or_truncated then view:reset() end
    view:ensure_viewport_loaded()
  else
    self.session.render_dirty = true
  end
end

function EventsView:in_event_workspace()
  return self.session.active_view == "events" or self.session.active_view == "analytics"
end

function EventsView:paint_current()
  if self.session.active_view == "analytics" then
    local view = self.session.views.analytics
    view:render()
    view:ensure_viewport_loaded()
  else
    self:render()
  end
end

---Suspend live-follow background polling while the workspace buffer is hidden.
function EventsView:on_hide()
  if
    not self.session.closed
    and not self.session.backend_lost
    and self:is_following()
    and not self:is_paused()
  then
    self.follow_suspended_on_hide = true
    self:pause_follow({ silent = true, internal = true })
  end
end

---Resume live-follow polling (and ingest backlog) when a hidden workspace becomes visible again.
function EventsView:on_show()
  if
    self.follow_suspended_on_hide
    and not self.session.closed
    and not self.session.backend_lost
    and self:in_event_workspace()
  then
    self.follow_suspended_on_hide = false
    self:resume_follow()
  end
end

---Suspend live-follow background polling when switching to another view inside the same workspace.
function EventsView:on_deactivate()
  if
    not self.session.closed
    and not self.session.backend_lost
    and self:is_following()
    and not self:is_paused()
  then
    self.follow_suspended_on_view_switch = true
    self:pause_follow({ silent = true, internal = true })
  end
end

function EventsView:start_follow(cb)
  if self.session.source_info and self.session.source_info.kind ~= "file" then
    vim.notify("Specio: live follow is only available for file-backed logs", vim.log.levels.WARN)
    if cb then
      cb({ code = "CAPABILITY_UNSUPPORTED", message = "not a file source" }, nil)
    end
    return
  end

  self.follow_suspended_on_hide = false
  self.follow_suspended_on_view_switch = false

  self.session.client:request("events.follow", {
    session_id = self.session.session_id,
    poll_interval_ms = 150,
  }, function(err, res)
    if self.session.closed then
      return
    end
    if err then
      vim.notify("Specio follow failed: " .. protocol.format_error(err), vim.log.levels.ERROR)
      if cb then
        cb(err, nil)
      end
      return
    end
    self.session.source_revision = res.source_revision
    self.session.view_revision = res.view_revision
    self.session.events_meta = res.events_meta
    local total = self:event_count()
    if total > 0 then
      local body_h = self:_metrics()
      self.cursor_idx = total - 1
      self.row_offset = math.max(0, total - body_h)
    end
    if self.session.is_visible and not self.session:is_visible() then
      self:on_hide()
    elseif not self:in_event_workspace() then
      self:on_deactivate()
    else
      self:paint_current()
      if self.session.active_view == "events" then self:ensure_viewport_loaded() end
    end
    if cb then
      cb(nil, res)
    end
  end)
end

function EventsView:pause_follow(opts, cb)
  opts = opts or {}
  if not opts.internal then
    self.follow_suspended_on_hide = false
    self.follow_suspended_on_view_switch = false
  end
  if not self:is_following() or self:is_paused() then
    if cb then
      cb(nil, nil)
    end
    return
  end

  -- Update local state immediately so rapid upward scroll doesn't re-trigger pause RPCs.
  if self.session.events_meta then
    self.session.events_meta.paused = true
  end
  if not opts.internal then
    self:paint_current()
  end

  self.session.client:request("events.pause", {
    session_id = self.session.session_id,
  }, function(err, res)
    if self.session.closed then
      return
    end
    if err then
      if not opts.silent then
        vim.notify("Specio pause failed: " .. protocol.format_error(err), vim.log.levels.ERROR)
      end
      if cb then
        cb(err, nil)
      end
      return
    end
    -- If the workspace became visible again and resumed while pause was in flight, don't clobber active state.
    if opts.internal and self.session.is_visible and self.session:is_visible() and self:in_event_workspace() and not self.follow_suspended_on_hide then
      if cb then
        cb(nil, res)
      end
      return
    end
    self.session.events_meta = res.events_meta
    if not opts.internal then
      self:paint_current()
    end
    if cb then
      cb(nil, res)
    end
  end)
end

function EventsView:resume_follow(cb)
  self.follow_suspended_on_hide = false
  self.follow_suspended_on_view_switch = false
  self.session.client:request("events.resume", {
    session_id = self.session.session_id,
    poll_interval_ms = 150,
  }, function(err, res)
    if self.session.closed then
      return
    end
    if err then
      vim.notify("Specio resume failed: " .. protocol.format_error(err), vim.log.levels.ERROR)
      if cb then
        cb(err, nil)
      end
      return
    end
    self.session.source_revision = res.source_revision
    self.session.view_revision = res.view_revision
    self.session.events_meta = res.events_meta
    self:invalidate_cache()
    local total = self:event_count()
    if total > 0 then
      local body_h = self:_metrics()
      self.cursor_idx = total - 1
      self.row_offset = math.max(0, total - body_h)
    end
    if self.session.is_visible and not self.session:is_visible() then
      self:on_hide()
    elseif not self:in_event_workspace() then
      self:on_deactivate()
    else
      self:paint_current()
      if self.session.active_view == "events" then self:ensure_viewport_loaded() end
    end
    if cb then
      cb(nil, res)
    end
  end)
end

function EventsView:toggle_follow(cb)
  if not self:is_following() then
    self:start_follow(cb)
  elseif self:is_paused() then
    self:resume_follow(cb)
  else
    self:pause_follow({}, cb)
  end
end

-- === Navigation ===

function EventsView:move(delta)
  local total = self:event_count()
  if total == 0 then
    return
  end
  if delta < 0 and self:is_following() and not self:is_paused() then
    self:pause_follow({ silent = true })
  end
  self.cursor_idx = math.max(0, math.min(total - 1, self.cursor_idx + delta))
  self:clamp_cursor()
  self:render()
  self:ensure_viewport_loaded()
end

function EventsView:scroll_page(factor)
  local body_h = self:_metrics()
  local step = math.max(1, math.floor(body_h * math.abs(factor)))
  if factor < 0 then
    step = -step
  end
  self:move(step)
end

function EventsView:jump_to_row(target_idx, opts)
  opts = opts or {}
  local total = self:event_count()
  if total == 0 then
    return
  end
  local clamped = math.max(0, math.min(total - 1, target_idx))
  if clamped < total - 1 and self:is_following() and not self:is_paused() then
    self:pause_follow({ silent = true })
  elseif opts.resume_if_tail and clamped == total - 1 and self:is_following() and self:is_paused() then
    self:resume_follow()
    return
  end
  local body_h = self:_metrics()
  self.cursor_idx = clamped
  if self.cursor_idx < self.row_offset or self.cursor_idx >= self.row_offset + body_h then
    local centered = math.max(0, self.cursor_idx - math.floor(body_h / 3))
    self.row_offset = math.min(math.max(0, total - body_h), centered)
  end
  self:clamp_cursor()
  self:render()
  self:ensure_viewport_loaded()
end

function EventsView:prompt_goto_row()
  local total = self:event_count()
  if total == 0 then
    return
  end
  modal.input({
    prompt = string.format("Go to event (1..%s): ", text.format_int(total)),
  }, function(input)
    if not input or vim.trim(input) == "" then
      return
    end
    local num = tonumber((vim.trim(input):gsub(",", "")))
    if not num or num ~= math.floor(num) or num < 1 then
      vim.notify("Specio: enter a valid positive event number", vim.log.levels.WARN)
      return
    end
    self:jump_to_row(num - 1)
  end)
end

-- === Severity Jumps (`]e`/`[e`, `]w`/`[w`) ===

function EventsView:jump_severity(severities, forward, label, cb)
  if self:event_count() == 0 then
    return
  end
  self.session.client:request("events.jump_severity", {
    session_id = self.session.session_id,
    from_view_index = self.cursor_idx,
    forward = forward == true,
    severities = severities,
  }, function(err, res)
    if self.session.closed then
      return
    end
    if err then
      vim.notify("Specio jump error: " .. protocol.format_error(err), vim.log.levels.ERROR)
      if cb then
        cb(err, nil)
      end
      return
    end
    if res and res.found and res.view_index ~= nil and res.view_index ~= vim.NIL then
      self:jump_to_row(res.view_index)
    else
      vim.notify("Specio: no " .. (label or "matching") .. " events in current view", vim.log.levels.INFO)
    end
    if cb then
      cb(nil, res)
    end
  end)
end

-- === Filtering ===

function EventsView:set_filter(spec, cb)
  self.loading_message = "Filtering..."
  self:paint_current()

  self.session.client:request("events.set_filter", {
    session_id = self.session.session_id,
    severities = spec.severities or {},
    query = spec.query,
    mode = spec.mode or "plain",
    case_sensitive = spec.case_sensitive == true,
    time_range = spec.time_range,
    hour = spec.hour,
    facets = spec.facets,
    numeric = spec.numeric,
  }, function(err, res)
    self.loading_message = nil
    if self.session.closed then
      return
    end
    if err then
      vim.notify("Specio filter error: " .. protocol.format_error(err), vim.log.levels.ERROR)
      self:paint_current()
      if cb then
        cb(err, nil)
      end
      return
    end
    self.session.source_revision = res.source_revision
    self.session.view_revision = res.view_revision
    self.session.events_meta = res.events_meta
    self.session.active_event_filter = res.active_event_filter or { severities = {} }
    self:invalidate_cache()
    self:clear_search()
    self.cursor_idx = 0
    self.row_offset = 0
    self:clamp_cursor()
    self:paint_current()
    if self.session.active_view == "events" then
      self:ensure_viewport_loaded(function()
        if cb then cb(nil, res) end
      end)
    elseif cb then
      cb(nil, res)
    end
  end)
end

function EventsView:clear_filter(cb)
  self:set_filter({ severities = {}, query = nil, mode = "plain", case_sensitive = false }, cb)
end

function EventsView:open_filter_builder()
  local cur = self.session.active_event_filter or { severities = {} }
  local function levels(severities, query)
    local spec = vim.deepcopy(cur)
    spec.severities = severities
    if query then
      spec.query = query.query ~= "" and query.query or nil
      spec.mode = query.mode
      spec.case_sensitive = query.case_sensitive
    end
    self:set_filter(spec)
  end
  local choices = {
    { id = "errors", label = "Errors & Fatal only (ERROR, FATAL)" },
    { id = "warn_up", label = "Warnings & above (WARN, ERROR, FATAL)" },
    { id = "info_up", label = "Info & above (INFO, WARN, ERROR, FATAL)" },
    { id = "custom_sev", label = "Custom severities (trace, debug, info, warn, error, fatal)..." },
    { id = "query", label = "Filter by text / regex query (prefix re:, cs:)..." },
    { id = "clear", label = "Clear all event filters" },
  }

  modal.select(choices, {
    title = "Filter events",
    icon = "filter",
    format_item = function(item)
      return item.label
    end,
  }, function(choice)
    if not choice then
      return
    end
    if choice.id == "errors" then
      levels({ "error", "fatal" })
    elseif choice.id == "warn_up" then
      levels({ "warn", "error", "fatal" })
    elseif choice.id == "info_up" then
      levels({ "info", "warn", "error", "fatal" })
    elseif choice.id == "custom_sev" then
      local existing = table.concat(cur.severities or {}, ",")
      modal.input({
        title = "Filter by severity",
        icon = "filter",
        hint = "Separate severities with commas. Leave empty for all levels.",
        default = existing,
      }, function(input)
        if input == nil then
          return
        end
        local sevs = M.parse_severity_list(input)
        levels(sevs)
      end)
    elseif choice.id == "query" then
      local default_q = ""
      if cur.query and cur.query ~= vim.NIL and cur.query ~= "" then
        default_q = (cur.mode == "regex" and "re:" or "")
          .. (cur.case_sensitive and "cs:" or "")
          .. cur.query
      end
      modal.input({
        title = "Filter events by text",
        icon = "filter",
        hint = "re: regex   cs: case-sensitive   Empty clears the text filter",
        default = default_q,
      }, function(input)
        if input == nil then
          return
        end
        local parsed = M.parse_search_input(input)
        levels(cur.severities or {}, parsed)
      end)
    elseif choice.id == "clear" then
      self:clear_filter()
    end
  end)
end

-- === Search ===

function EventsView:prompt_search()
  modal.input({
    title = "Search events",
    icon = "search",
    hint = "re: regex   cs: case-sensitive",
    default = self.last_search_input or "",
  }, function(input)
    if input == nil then
      return
    end
    self:run_search_input(input)
  end)
end

function EventsView:run_search_input(input, cb)
  self.last_search_input = input
  if vim.trim(input) == "" then
    self:clear_search()
    self:render()
    if cb then
      cb(nil, nil)
    end
    return
  end
  local parsed = M.parse_search_input(input)
  self:search(parsed, cb)
end

function EventsView:search(opts, cb)
  self.loading_message = "Searching..."
  self:render()

  local expected_src_rev = self.session.source_revision
  local expected_view_rev = self.session.view_revision

  self.session.client:request("events.search", {
    session_id = self.session.session_id,
    query = opts.query,
    mode = opts.mode or "plain",
    case_sensitive = opts.case_sensitive == true,
    max_matches = opts.max_matches or 5000,
  }, function(err, res)
    self.loading_message = nil
    if self.session.closed then
      return
    end
    if err then
      vim.notify("Specio event search error: " .. protocol.format_error(err), vim.log.levels.ERROR)
      self:render()
      if cb then
        cb(err, nil)
      end
      return
    end
    if
      res.source_revision ~= expected_src_rev
      or res.view_revision ~= expected_view_rev
    then
      return
    end

    self.search_query = opts
    self.search_matches = res.matches or {}
    self.search_total = res.total_matches or #self.search_matches
    self.search_truncated = res.truncated == true
    self.search_match_map = {}
    for i, m in ipairs(self.search_matches) do
      self.search_match_map[m.view_index] = i
    end

    if #self.search_matches > 0 then
      self:jump_to_match(1)
    else
      self.current_match_idx = nil
      vim.notify("Specio: no matches for '" .. opts.query .. "'", vim.log.levels.INFO)
      self:render()
    end
    if cb then
      cb(nil, res)
    end
  end)
end

function EventsView:jump_to_match(idx)
  if #self.search_matches == 0 then
    return
  end
  local wrapped = ((idx - 1) % #self.search_matches) + 1
  self.current_match_idx = wrapped
  local m = self.search_matches[wrapped]
  self:jump_to_row(m.view_index)
end

function EventsView:next_match(step)
  if #self.search_matches == 0 then
    vim.notify("Specio: no active search matches", vim.log.levels.INFO)
    return
  end
  local base = self.current_match_idx or 0
  self:jump_to_match(base + step)
end

-- === Inspect, Copy & Jump to Source ===

function EventsView:inspect_current(cb)
  if self:event_count() == 0 then
    return
  end
  self.session.client:request("events.inspect", {
    session_id = self.session.session_id,
    view_index = self.cursor_idx,
  }, function(err, res)
    if self.session.closed then
      return
    end
    if err then
      vim.notify("Specio inspect failed: " .. protocol.format_error(err), vim.log.levels.ERROR)
      if cb then
        cb(err, nil)
      end
      return
    end
    if not self.session.is_visible or self.session:is_visible() then
      inspector.open_event(self.session, res.inspection)
    end
    if cb then
      cb(nil, res)
    end
  end)
end

function EventsView:yank_current(cb)
  if self:event_count() == 0 then
    return
  end
  self.session.client:request("events.inspect", {
    session_id = self.session.session_id,
    view_index = self.cursor_idx,
  }, function(err, res)
    if self.session.closed then
      return
    end
    if err then
      vim.notify("Specio copy failed: " .. protocol.format_error(err), vim.log.levels.ERROR)
      if cb then
        cb(err, nil)
      end
      return
    end
    local raw = (res.inspection and res.inspection.raw_text) or ""
    vim.fn.setreg('"', raw)
    pcall(vim.fn.setreg, "+", raw)
    vim.notify(string.format("Specio: copied raw event (%d bytes)", #raw), vim.log.levels.INFO)
    if cb then
      cb(nil, raw)
    end
  end)
end

function EventsView:goto_source()
  if self:event_count() == 0 then
    return
  end
  self.session.client:request("events.inspect", {
    session_id = self.session.session_id,
    view_index = self.cursor_idx,
  }, function(err, res)
    if self.session.closed or (self.session.is_visible and not self.session:is_visible()) then
      return
    end
    if err then
      vim.notify("Specio source jump failed: " .. protocol.format_error(err), vim.log.levels.ERROR)
      return
    end
    if res and res.inspection and res.inspection.source then
      self.session:jump_to_source(res.inspection.source)
    end
  end)
end

-- === Rendering ===

function EventsView:render()
  local ws = self.session.workspace
  if not ws or not ws.buf or not vim.api.nvim_buf_is_valid(ws.buf) then
    return
  end
  if self.session.is_visible and not self.session:is_visible() then
    self.session.render_dirty = true
    return
  end

  local cfg = config.get()
  local g = text.glyphs(cfg.ui.icons)
  local active_win = self.session.active_window and self.session:active_window() or ws.win
  local win_w_dim, win_h_dim = layout.window_dimensions(active_win)
  if self.session.note_rendered_size then
    self.session:note_rendered_size(win_w_dim, win_h_dim)
  end
  local body_h, win_w, header_lines = self:_metrics()
  local rule = text.rule(g.rule, win_w)

  local meta = self.session.events_meta
  local total = self:event_count()
  local total_all = (meta and meta.total_events) or 0
  local counts = (meta and meta.counts) or {}

  local lines = {}
  local marks = {}
  local function add_mark(line_idx, s, e, hl, prio)
    if e > s then
      table.insert(marks, { line = line_idx, s = s, e = e, hl = hl, prio = prio or 100 })
    end
  end

  local state
  if self:is_paused() then
    state = { icons.get("paused") .. " PAUSED", "SpecioWarning" }
  elseif self:is_following() then
    state = { icons.get("live") .. " LIVE", "SpecioLiveBadge" }
  end
  chrome.header(lines, add_mark, self.session, "events", self.loading_message, win_w, g, state)
  local count_label = total == total_all and text.format_int(total) .. " events"
    or string.format("%s of %s events", text.format_int(total), text.format_int(total_all))
  local summary = { { count_label, "SpecioText" } }
  local filter_badge = M.format_filter_badge(self.session.active_event_filter)
  if filter_badge then
    summary[#summary + 1] = { g.filter .. " " .. filter_badge, "SpecioFilter" }
  end
  local errors, warnings = (counts.error or 0) + (counts.fatal or 0), counts.warn or 0
  if errors > 0 then
    summary[#summary + 1] = { text.format_int(errors) .. " errors", "SpecioLevelError" }
  end
  if warnings > 0 then
    summary[#summary + 1] = { text.format_int(warnings) .. " warnings", "SpecioLevelWarn" }
  end
  chrome.status(lines, add_mark, summary, win_w, g)

  -- Column geometry
  local line_w = math.max(4, #text.format_int(math.max(1, total_all)))
  local show_time = win_w >= 54
  local time_w = show_time and 8 or 0
  local sev_w = 5

  local hdr_parts = { " " .. text.fit_cell("LINE", line_w, "right", g.ellipsis, false) }
  if show_time then
    table.insert(hdr_parts, "  " .. text.fit_cell("TIME", time_w, "left", g.ellipsis, false))
  end
  table.insert(hdr_parts, "  " .. text.fit_cell("LEVEL", sev_w, "left", g.ellipsis, false))
  table.insert(hdr_parts, "  MESSAGE")
  local header = table.concat(hdr_parts)
  local hdr_line = text.fit_cell(header, win_w, "left", g.ellipsis, false)
  table.insert(lines, hdr_line)
  add_mark(2, 0, #hdr_line, "SpecioColumnBar", 85)
  add_mark(2, 0, math.min(#header, #hdr_line), "SpecioHeader", 110)

  table.insert(lines, rule)
  add_mark(3, 0, #rule, "SpecioSeparator", 100)

  -- Body rows
  if self.error_message then
    table.insert(lines, " Error: " .. self.error_message)
    add_mark(#lines - 1, 0, #lines[#lines], "SpecioError", 130)
    for _ = 2, body_h do
      table.insert(lines, "")
    end
  elseif not meta then
    table.insert(lines, " Loading event stream...")
    add_mark(#lines - 1, 0, #lines[#lines], "SpecioLoading", 110)
    for _ = 2, body_h do
      table.insert(lines, "")
    end
  elseif total == 0 then
    local empty_msg = filter_badge and " (No events match active filter)"
      or " (Log source is empty)"
    table.insert(lines, empty_msg)
    add_mark(#lines - 1, 0, #lines[#lines], "SpecioStatus", 110)
    for _ = 2, body_h do
      table.insert(lines, "")
    end
  else
    local prefix_disp_w = 1 + line_w + (show_time and (2 + time_w) or 0) + 2 + sev_w + 2
    local msg_max = math.max(1, win_w - prefix_disp_w)
    local edge = icons.get("selection")
    if vim.api.nvim_strwidth(edge) ~= 1 then edge = "!" end

    for i = 0, body_h - 1 do
      local view_idx = self.row_offset + i
      local lnum = #lines
      if view_idx >= total then
        table.insert(lines, "")
      else
        local ev = self:get_cached_event(view_idx)
        local is_active = (view_idx == self.cursor_idx)
        if not ev then
          local ph = " " .. text.fit_cell(g.ellipsis, line_w, "right", g.ellipsis, false) .. "  loading..."
          table.insert(lines, ph)
          add_mark(lnum, 0, #ph, "SpecioLoading", 105)
          if is_active then
            add_mark(lnum, 0, #ph, "SpecioRowActive", 95)
          end
        else
          local segs = {}
          local bpos = 0
          local function append(str, hl, prio)
            table.insert(segs, str)
            local s = bpos
            bpos = bpos + #str
            if hl then
              add_mark(lnum, s, bpos, hl, prio or 115)
            end
            return s, bpos
          end

          local diagnostic = (ev.severity == "error" or ev.severity == "fatal")
          append(diagnostic and edge or " ", "SpecioLevelError", 120)
          local line_str = text.fit_cell(tostring(ev.start_line or (view_idx + 1)), line_w, "right", g.ellipsis, false)
          append(line_str, is_active and "SpecioRowHeaderActive" or "SpecioRowNumber", 115)

          if show_time then
            append("  ", nil)
            local ts_raw = (ev.timestamp and ev.timestamp ~= vim.NIL and ev.timestamp ~= "") and tostring(ev.timestamp)
              or nil
            local ts_cell = text.fit_cell(ts_raw or (icons.unicode(cfg.ui.icons) and "—" or "-"), time_w, "left", g.ellipsis, false)
            append(ts_cell, ts_raw and "SpecioTypeDate" or "SpecioTypeNull", 115)
          end

          append("  ", nil)
          local sev_label = text.fit_cell(ev.severity_label or "LOG", sev_w, "left", g.ellipsis, false)
          local sev_hl = highlights.for_severity(ev.severity)
          append(sev_label, sev_hl, 120)

          append("  ", nil)
          local extra_lines = (ev.line_count and ev.line_count > 1) and (ev.line_count - 1) or 0
          local multiline_badge = extra_lines > 0
              and string.format(" %s %d more", g.collapsed, extra_lines)
            or ""
          if vim.api.nvim_strwidth(multiline_badge) >= msg_max then
            multiline_badge = text.truncate_display(" +" .. extra_lines, msg_max - 1, g.ellipsis)
          end
          local remaining = msg_max - vim.api.nvim_strwidth(multiline_badge)
          local fields_badge = ev.has_fields and remaining >= 8 and " {+}" or ""
          local badges_w = vim.api.nvim_strwidth(multiline_badge) + #fields_badge

          local msg_fit, was_trunc = text.truncate_display(
            ev.message_preview or "",
            math.max(1, msg_max - badges_w),
            g.ellipsis
          )
          if ev.truncated and not was_trunc then
            was_trunc = true
          end
          local msg_s, msg_e = append(msg_fit, "SpecioEventMessage", 110)
          if was_trunc and vim.endswith(msg_fit, g.ellipsis) then
            add_mark(lnum, msg_e - #g.ellipsis, msg_e, "SpecioTruncated", 120)
          end
          if multiline_badge ~= "" then
            append(multiline_badge, "SpecioTreeToggle", 120)
          end
          if fields_badge ~= "" then
            append(fields_badge, "SpecioTreePath", 115)
          end

          local full_line = table.concat(segs)
          table.insert(lines, full_line)

          local match_idx = self.search_match_map[view_idx]
          if match_idx then
            local mhl = (match_idx == self.current_match_idx) and "SpecioMatchCurrent" or "SpecioMatch"
            add_mark(lnum, msg_s, msg_e, mhl, 130)
          end

          if is_active then
            add_mark(lnum, 0, #full_line, "SpecioRowActive", 95)
          end
        end
      end
    end
  end

  -- Footer
  if cfg.ui.show_status or chrome.show_hints() then
    table.insert(lines, rule)
    add_mark(#lines - 1, 0, #rule, "SpecioSeparator", 100)

    if cfg.ui.show_status then
      local status_parts = {
        { string.format("Event %s / %s", text.format_int(total > 0 and (self.cursor_idx + 1) or 0),
          text.format_int(total)), "SpecioText" },
      }
      if meta and meta.detected_format then
        table.insert(status_parts, meta.detected_format)
      end

      if self.search_query then
        table.insert(
          status_parts,
          string.format(
            "Match %d/%d%s",
            self.current_match_idx or 0,
            self.search_total,
            self.search_truncated and "+" or ""
          )
        )
      end

      local notice = meta and meta.notice
      if type(notice) == "string" and notice ~= "" then
        table.insert(status_parts, { notice, "SpecioWarning" })
      end
      chrome.status(lines, add_mark, status_parts, win_w, g)
    end

    if chrome.show_hints() then
      chrome.footer(lines, add_mark, "events", self, win_w, g)
    end
  end

  vim.bo[ws.buf].modifiable = true
  vim.api.nvim_buf_set_lines(ws.buf, 0, -1, false, lines)
  vim.bo[ws.buf].modifiable = false

  vim.api.nvim_buf_clear_namespace(ws.buf, NS, 0, -1)
  for _, m in ipairs(marks) do
    pcall(vim.api.nvim_buf_set_extmark, ws.buf, NS, m.line, m.s, {
      end_col = m.e,
      hl_group = m.hl,
      priority = m.prio,
    })
  end

  local target_line = math.min(#lines, header_lines + (self.cursor_idx - self.row_offset) + 1)
  if self.session.sync_cursor_in_windows then
    self.session:sync_cursor_in_windows(math.max(1, target_line), 0)
  elseif ws.win and vim.api.nvim_win_is_valid(ws.win) then
    layout.set_cursor_locked(ws.win, math.max(1, target_line), 0, ws.buf)
  end
end

-- === Activation & Keymaps ===

function EventsView:activate_follow()
  if self.session.closed or self.session.backend_lost
      or (self.session.is_visible and not self.session:is_visible()) then return end
  if self.follow_suspended_on_view_switch or self.follow_suspended_on_hide then
    self:resume_follow()
  elseif not self.auto_follow_initialized and config.get().logs.follow == true
      and self.session.source_info and self.session.source_info.kind == "file"
      and not self:is_following() then
    self.auto_follow_initialized = true
    self:start_follow()
  end
end

function EventsView:activate()
  self:bind_keymaps()
  self:clamp_cursor()
  self:render()
  if self.follow_suspended_on_view_switch then
    self:activate_follow()
    return
  end
  self:ensure_viewport_loaded(function() self:activate_follow() end)
end

function EventsView:bind_keymaps()
  local ws = self.session.workspace
  if not ws or not ws.buf or not vim.api.nvim_buf_is_valid(ws.buf) then
    return
  end
  local cfg = config.get()
  if not cfg.keymaps.enabled then
    return
  end

  local buf = ws.buf
  local function map(lhs, rhs, desc)
    if type(lhs) == "string" and lhs ~= "" then
      vim.keymap.set("n", lhs, rhs, { buffer = buf, silent = true, nowait = true, desc = desc })
    end
  end

  -- Navigation + Shift+Arrows pagination + count jumps
  map("j", function() self:move(math.max(1, vim.v.count)) end, "Specio Events: next event")
  map("<Down>", function() self:move(math.max(1, vim.v.count)) end, "Specio Events: next event")
  map("k", function() self:move(-math.max(1, vim.v.count)) end, "Specio Events: previous event")
  map("<Up>", function() self:move(-math.max(1, vim.v.count)) end, "Specio Events: previous event")
  map("<S-Down>", function() self:scroll_page(1.0) end, "Specio Events: next page")
  map("<PageDown>", function() self:scroll_page(1.0) end, "Specio Events: next page")
  map("<S-Up>", function() self:scroll_page(-1.0) end, "Specio Events: previous page")
  map("<PageUp>", function() self:scroll_page(-1.0) end, "Specio Events: previous page")
  map("<C-d>", function() self:scroll_page(0.5) end, "Specio Events: half page down")
  map("<C-u>", function() self:scroll_page(-0.5) end, "Specio Events: half page up")
  map("gg", function()
    if vim.v.count > 0 then
      self:jump_to_row(vim.v.count - 1)
    else
      self:jump_to_row(0)
    end
  end, "Specio Events: first event or [count]")
  map("G", function()
    if vim.v.count > 0 then
      self:jump_to_row(vim.v.count - 1)
    else
      self:jump_to_row(math.max(0, self:event_count() - 1), { resume_if_tail = true })
    end
  end, "Specio Events: last event (resumes follow) or [count]")
  actions.bind(action_context.for_view(self.session, "events", self))
end

return M
