local config = require("specio.config")
local help_ui = require("specio.ui.help")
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
  if not spec then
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
  if cfg.ui.show_status or cfg.ui.show_help then
    footer_lines = 1 + (cfg.ui.show_status and 1 or 0) + (cfg.ui.show_help and 1 or 0)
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
  else
    self.session.render_dirty = true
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
    and self.session.active_view == "events"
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
    elseif self.session.active_view ~= "events" then
      self:on_deactivate()
    else
      self:render()
      self:ensure_viewport_loaded()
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
    self:render()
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
    if opts.internal and self.session.is_visible and self.session:is_visible() and self.session.active_view == "events" and not self.follow_suspended_on_hide then
      if cb then
        cb(nil, res)
      end
      return
    end
    self.session.events_meta = res.events_meta
    if not opts.internal then
      self:render()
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
    elseif self.session.active_view ~= "events" then
      self:on_deactivate()
    else
      self:render()
      self:ensure_viewport_loaded()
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
  vim.ui.input({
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
  self:render()

  self.session.client:request("events.set_filter", {
    session_id = self.session.session_id,
    severities = spec.severities or {},
    query = spec.query,
    mode = spec.mode or "plain",
    case_sensitive = spec.case_sensitive == true,
  }, function(err, res)
    self.loading_message = nil
    if self.session.closed then
      return
    end
    if err then
      vim.notify("Specio filter error: " .. protocol.format_error(err), vim.log.levels.ERROR)
      self:render()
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
    self:render()
    self:ensure_viewport_loaded(function()
      if cb then
        cb(nil, res)
      end
    end)
  end)
end

function EventsView:clear_filter(cb)
  self:set_filter({ severities = {}, query = nil, mode = "plain", case_sensitive = false }, cb)
end

function EventsView:open_filter_builder()
  local cur = self.session.active_event_filter or { severities = {} }
  local choices = {
    { id = "errors", label = "Errors & Fatal only (ERROR, FATAL)" },
    { id = "warn_up", label = "Warnings & above (WARN, ERROR, FATAL)" },
    { id = "info_up", label = "Info & above (INFO, WARN, ERROR, FATAL)" },
    { id = "custom_sev", label = "Custom severities (trace, debug, info, warn, error, fatal)..." },
    { id = "query", label = "Filter by text / regex query (prefix re:, cs:)..." },
    { id = "clear", label = "Clear all event filters" },
  }

  vim.ui.select(choices, {
    prompt = "Event Stream Filter:",
    format_item = function(item)
      return item.label
    end,
  }, function(choice)
    if not choice then
      return
    end
    if choice.id == "errors" then
      self:set_filter({
        severities = { "error", "fatal" },
        query = cur.query,
        mode = cur.mode,
        case_sensitive = cur.case_sensitive,
      })
    elseif choice.id == "warn_up" then
      self:set_filter({
        severities = { "warn", "error", "fatal" },
        query = cur.query,
        mode = cur.mode,
        case_sensitive = cur.case_sensitive,
      })
    elseif choice.id == "info_up" then
      self:set_filter({
        severities = { "info", "warn", "error", "fatal" },
        query = cur.query,
        mode = cur.mode,
        case_sensitive = cur.case_sensitive,
      })
    elseif choice.id == "custom_sev" then
      local existing = table.concat(cur.severities or {}, ",")
      vim.ui.input({
        prompt = "Severities (comma-separated, empty = all): ",
        default = existing,
      }, function(input)
        if input == nil then
          return
        end
        local sevs = M.parse_severity_list(input)
        self:set_filter({
          severities = sevs,
          query = cur.query,
          mode = cur.mode,
          case_sensitive = cur.case_sensitive,
        })
      end)
    elseif choice.id == "query" then
      local default_q = ""
      if cur.query and cur.query ~= vim.NIL and cur.query ~= "" then
        default_q = (cur.mode == "regex" and "re:" or "")
          .. (cur.case_sensitive and "cs:" or "")
          .. cur.query
      end
      vim.ui.input({
        prompt = "Filter query (prefix re: regex, cs: case; empty clears query): ",
        default = default_q,
      }, function(input)
        if input == nil then
          return
        end
        local parsed = M.parse_search_input(input)
        self:set_filter({
          severities = cur.severities or {},
          query = parsed.query ~= "" and parsed.query or nil,
          mode = parsed.mode,
          case_sensitive = parsed.case_sensitive,
        })
      end)
    elseif choice.id == "clear" then
      self:clear_filter()
    end
  end)
end

-- === Search ===

function EventsView:prompt_search()
  vim.ui.input({
    prompt = "Event Search (prefix re: regex, cs: case): ",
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

  -- Title bar
  local left_title = " Specio / " .. (self.session.name or "Untitled")
  local right_tokens = {}
  if self.session.stale then
    table.insert(right_tokens, { text = g.stale, hl = "SpecioStale" })
  end
  if self.loading_message then
    table.insert(right_tokens, { text = self.loading_message, hl = "SpecioLoading" })
  end
  local filter_badge = M.format_filter_badge(self.session.active_event_filter)
  if filter_badge then
    table.insert(right_tokens, { text = g.filter .. " " .. filter_badge, hl = "SpecioWarning" })
  end

  local mode_badge_text, mode_badge_hl
  if self:is_following() and not self:is_paused() then
    mode_badge_text = (cfg.ui.icons and "● " or "* ") .. "LIVE"
    mode_badge_hl = "SpecioLiveBadge"
  elseif self:is_following() and self:is_paused() then
    mode_badge_text = (cfg.ui.icons and "⏸ " or "|| ") .. "PAUSED"
    mode_badge_hl = "SpecioWarning"
  else
    mode_badge_text = "EVENTS"
    mode_badge_hl = "SpecioBadge"
  end
  table.insert(right_tokens, { text = mode_badge_text, hl = mode_badge_hl })

  local right_str_parts = {}
  for _, tok in ipairs(right_tokens) do
    table.insert(right_str_parts, tok.text)
  end
  local right_str = table.concat(right_str_parts, "  ") .. " "

  local lw = vim.api.nvim_strwidth(left_title)
  local rw = vim.api.nvim_strwidth(right_str)
  if lw + rw + 2 > win_w then
    left_title = text.truncate_display(left_title, math.max(10, win_w - rw - 2), g.ellipsis)
    lw = vim.api.nvim_strwidth(left_title)
  end
  local title_gap = string.rep(" ", math.max(1, win_w - lw - rw))
  local title_line = left_title .. title_gap .. right_str
  table.insert(lines, title_line)
  add_mark(0, 0, #left_title, "SpecioTitle", 110)

  local rb_pos = #left_title + #title_gap
  for idx, tok in ipairs(right_tokens) do
    if idx > 1 then
      rb_pos = rb_pos + 2
    end
    add_mark(0, rb_pos, rb_pos + #tok.text, tok.hl, 120)
    rb_pos = rb_pos + #tok.text
  end

  table.insert(lines, rule)
  add_mark(1, 0, #rule, "SpecioSeparator", 100)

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
  local hdr_line = table.concat(hdr_parts)
  table.insert(lines, hdr_line)
  add_mark(2, 0, #hdr_line, "SpecioHeader", 110)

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
    local empty_msg = filter_badge and " (No events match active filter — press F to clear)"
      or " (Log source is empty)"
    table.insert(lines, empty_msg)
    add_mark(#lines - 1, 0, #lines[#lines], "SpecioStatus", 110)
    for _ = 2, body_h do
      table.insert(lines, "")
    end
  else
    local prefix_disp_w = 1 + line_w + (show_time and (2 + time_w) or 0) + 2 + sev_w + 2
    local msg_max = math.max(12, win_w - prefix_disp_w)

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

          append(" ", nil)
          local line_str = text.fit_cell(tostring(ev.start_line or (view_idx + 1)), line_w, "right", g.ellipsis, false)
          append(line_str, "SpecioRowNumber", 115)

          if show_time then
            append("  ", nil)
            local ts_raw = (ev.timestamp and ev.timestamp ~= vim.NIL and ev.timestamp ~= "") and tostring(ev.timestamp)
              or nil
            local ts_cell = text.fit_cell(ts_raw or (cfg.ui.icons and "—" or "-"), time_w, "left", g.ellipsis, false)
            append(ts_cell, ts_raw and "SpecioTypeDate" or "SpecioTypeNull", 115)
          end

          append("  ", nil)
          local sev_label = text.fit_cell(ev.severity_label or "LOG", sev_w, "left", g.ellipsis, false)
          local sev_hl = highlights.for_severity(ev.severity)
          local sev_s, sev_e = append(sev_label, sev_hl, 120)

          append("  ", nil)
          local extra_lines = (ev.line_count and ev.line_count > 1) and (ev.line_count - 1) or 0
          local multiline_badge = extra_lines > 0
              and string.format(" (+%d line%s)", extra_lines, extra_lines == 1 and "" or "s")
            or ""
          local fields_badge = ev.has_fields and " {+}" or ""
          local badges_w = vim.api.nvim_strwidth(multiline_badge) + vim.api.nvim_strwidth(fields_badge)

          local msg_fit, was_trunc = text.truncate_display(
            ev.message_preview or "",
            math.max(8, msg_max - badges_w),
            g.ellipsis
          )
          if ev.truncated and not was_trunc then
            was_trunc = true
          end
          local msg_s, msg_e = append(msg_fit, "SpecioEventMessage", 110)
          if was_trunc and #msg_fit >= #g.ellipsis then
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
            add_mark(lnum, sev_s, sev_e, "SpecioCellActive", 145)
          end
        end
      end
    end
  end

  -- Footer
  if cfg.ui.show_status or cfg.ui.show_help then
    table.insert(lines, rule)
    add_mark(#lines - 1, 0, #rule, "SpecioSeparator", 100)

    if cfg.ui.show_status then
      local status_parts = {}
      if total ~= total_all then
        table.insert(
          status_parts,
          string.format(
            "%s / %s filtered (%s total)",
            text.format_int(total > 0 and (self.cursor_idx + 1) or 0),
            text.format_int(total),
            text.format_int(total_all)
          )
        )
      else
        table.insert(
          status_parts,
          string.format(
            "%s / %s events",
            text.format_int(total > 0 and (self.cursor_idx + 1) or 0),
            text.format_int(total)
          )
        )
      end

      local err_count = (counts.error or 0) + (counts.fatal or 0)
      local warn_count = counts.warn or 0
      table.insert(status_parts, string.format("%s errors", text.format_int(err_count)))
      table.insert(status_parts, string.format("%s warnings", text.format_int(warn_count)))

      if meta and meta.detected_format then
        table.insert(status_parts, "Format: " .. meta.detected_format)
      end

      local follow_label = "OFF"
      if self:is_following() then
        follow_label = self:is_paused() and "PAUSED" or "ON"
      end
      table.insert(status_parts, "Follow: " .. follow_label)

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

      local status_text = " " .. table.concat(status_parts, g.sep)
      local notice = meta and meta.notice and meta.notice ~= vim.NIL and meta.notice or nil
      if notice and notice ~= "" then
        status_text = status_text .. g.sep .. notice
      end
      local status_line = text.truncate_display(status_text, win_w, g.ellipsis)
      local slnum = #lines
      table.insert(lines, status_line)
      add_mark(slnum, 0, #status_line, notice and "SpecioWarning" or "SpecioStatus", 110)
    end

    if cfg.ui.show_help then
      local hints = {
        { "Space", self:is_following() and (self:is_paused() and "Resume" or "Pause") or "Follow" },
        { "f", "Filter" },
        { "]e/[e", "Error" },
        { "Enter", "Inspect" },
        { "/", "Search" },
        { "y", "Copy" },
        { "gd", "Source" },
      }
      if vim.tbl_contains(self.session.available_views, "table") then
        table.insert(hints, { "T", "Table" })
      end
      table.insert(hints, { "R", "Raw" })
      table.insert(hints, { "?", "Help" })

      local hparts = { " " }
      local hline_idx = #lines
      local bpos = 1
      local dpos = 1
      for idx, item in ipairs(hints) do
        local sep = idx > 1 and "  " or ""
        local k = item[1]
        local d = " " .. item[2]
        local item_w = #sep + vim.api.nvim_strwidth(k) + vim.api.nvim_strwidth(d)
        if dpos + item_w > win_w then
          break
        end
        if sep ~= "" then
          table.insert(hparts, sep)
          bpos = bpos + #sep
          dpos = dpos + #sep
        end
        table.insert(hparts, k)
        add_mark(hline_idx, bpos, bpos + #k, "SpecioHintKey", 110)
        bpos = bpos + #k
        dpos = dpos + vim.api.nvim_strwidth(k)
        table.insert(hparts, d)
        add_mark(hline_idx, bpos, bpos + #d, "SpecioHintDesc", 110)
        bpos = bpos + #d
        dpos = dpos + vim.api.nvim_strwidth(d)
      end
      table.insert(lines, table.concat(hparts))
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

function EventsView:activate()
  self:bind_keymaps()
  self:clamp_cursor()
  self:render()
  if
    self.follow_suspended_on_view_switch
    and not self.session.closed
    and not self.session.backend_lost
    and (not self.session.is_visible or self.session:is_visible())
  then
    self.follow_suspended_on_view_switch = false
    self:resume_follow()
    return
  end
  self:ensure_viewport_loaded(function()
    if
      not self.auto_follow_initialized
      and not self.session.closed
      and config.get().logs.follow == true
      and self.session.source_info
      and self.session.source_info.kind == "file"
      and not self:is_following()
    then
      self.auto_follow_initialized = true
      self:start_follow()
    end
  end)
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
  local km = cfg.keymaps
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
  map(km.goto_row, function() self:prompt_goto_row() end, "Specio Events: jump to event")

  -- Follow, Filter, Severity Jumps
  map("<Space>", function() self:toggle_follow() end, "Specio Events: toggle live follow/pause")
  map(km.filter, function() self:open_filter_builder() end, "Specio Events: filter builder")
  map(km.clear_filters, function() self:clear_filter() end, "Specio Events: clear filters")
  map("]e", function() self:jump_severity({ "error", "fatal" }, true, "error/fatal") end, "Specio Events: next error")
  map("[e", function() self:jump_severity({ "error", "fatal" }, false, "error/fatal") end, "Specio Events: prev error")
  map("]w", function() self:jump_severity({ "warn" }, true, "warning") end, "Specio Events: next warning")
  map("[w", function() self:jump_severity({ "warn" }, false, "warning") end, "Specio Events: prev warning")

  -- Inspect, Search, Copy, Source Jump
  map(km.inspect, function() self:inspect_current() end, "Specio Events: inspect full event")
  map(km.search, function() self:prompt_search() end, "Specio Events: search")
  map(km.next_match, function() self:next_match(1) end, "Specio Events: next match")
  map(km.prev_match, function() self:next_match(-1) end, "Specio Events: previous match")
  map("<Esc>", function()
    if self.search_query then
      self:clear_search()
      self:render()
    end
  end, "Specio Events: clear search")
  map(km.yank, function() self:yank_current() end, "Specio Events: copy raw event")
  map(km.goto_source, function() self:goto_source() end, "Specio Events: jump to source")

  -- View switching & lifecycle
  map("T", function()
    local ok, reason = self.session:switch_view("table")
    if not ok then
      vim.notify("Specio: " .. reason, vim.log.levels.INFO)
    end
  end, "Specio Events: switch to Table view")
  map(km.raw, function() self.session:switch_view("raw") end, "Specio Events: raw view")
  map(km.workspaces, function() require("specio.ui.switcher").open() end, "Specio Events: switch workspace")
  map(km.refresh, function() self.session:refresh() end, "Specio Events: refresh")
  map(km.help, function() help_ui.open("events") end, "Specio Events: help")
  map(km.close, function() self.session:close() end, "Specio Events: close")
end

return M
