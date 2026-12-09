local config = require("specio.config")
local help_ui = require("specio.ui.help")
local highlights = require("specio.ui.highlights")
local inspector = require("specio.ui.inspector")
local layout = require("specio.ui.layout")
local picker = require("specio.ui.picker")
local protocol = require("specio.core.protocol")
local text = require("specio.utils.text")

local M = {}

local NS = vim.api.nvim_create_namespace("specio_table_view")
local PAGE_SIZE = 100
local MAX_CACHED_PAGES = 24
-- Columns per viewport request; must not exceed specio-core's MAX_VIEWPORT_COLS (500).
-- A page caches whole rows, filled one column window at a time.
local COL_WINDOW = 500
local COL_GAP = "  "

local TableView = {}
TableView.__index = TableView

---@param session table
---@return table
function M.new(session)
  local self = setmetatable({
    session = session,
    -- Navigation & viewport state (all 0-based)
    cursor_row = 0,
    cursor_vis_col = 0,
    row_offset = 0,
    vis_col_offset = 0,
    -- Column customization (persisted across renders & refreshes)
    col_order = {}, -- list of 0-based actual col indices
    hidden_cols = {}, -- [actual_col_idx] = true
    col_widths = {}, -- [actual_col_idx] = integer display width
    -- Range selection: nil or { anchor_row, anchor_vis_col }
    selection = nil,
    -- Search state
    last_search_input = "",
    search_query = nil,
    search_matches = {}, -- list of { view_row, col_index }
    search_match_map = {}, -- ["row:col"] = index in search_matches
    search_total = 0,
    search_truncated = false,
    current_match_idx = nil,
    -- Bounded LRU page cache keyed by page_idx (0-based, PAGE_SIZE rows each)
    cache_rev_key = "",
    page_cache = {},
    page_order = {},
    in_flight_pages = {},
    -- UI state
    loading_message = nil,
    error_message = nil,
    keymaps_bound = false,
  }, TableView)

  self:sync_columns_from_meta()
  return self
end

function TableView:sync_columns_from_meta()
  local meta = self.session.table_meta
  if not meta or not meta.columns then
    self.col_order = {}
    return
  end

  local cfg = config.get()
  local existing = {}
  local new_order = {}

  -- Keep valid existing column ordering
  for _, idx in ipairs(self.col_order) do
    if idx >= 0 and idx < #meta.columns then
      table.insert(new_order, idx)
      existing[idx] = true
    end
  end

  -- Append any new columns
  for _, col in ipairs(meta.columns) do
    if not existing[col.index] then
      table.insert(new_order, col.index)
    end
    if not self.col_widths[col.index] then
      local w = col.suggested_width or cfg.table.min_column_width
      w = math.max(cfg.table.min_column_width, math.min(cfg.table.max_column_width, w))
      self.col_widths[col.index] = w
    end
  end

  self.col_order = new_order
  self:clamp_cursor()
end

---@return integer[] list of visible 0-based actual column indices
function TableView:visible_columns()
  local out = {}
  for _, idx in ipairs(self.col_order) do
    if not self.hidden_cols[idx] then
      table.insert(out, idx)
    end
  end
  return out
end

---@return integer|nil actual 0-based column index under cursor
function TableView:current_actual_col()
  local vis = self:visible_columns()
  return vis[self.cursor_vis_col + 1]
end

---@return integer filtered row count
function TableView:row_count()
  local meta = self.session.table_meta
  return (meta and meta.filtered_rows) or 0
end

---@return integer total (unfiltered) row count
function TableView:total_row_count()
  local meta = self.session.table_meta
  return (meta and meta.total_rows) or 0
end

function TableView:invalidate_cache()
  self.page_cache = {}
  self.page_order = {}
  self.in_flight_pages = {}
  self.cache_rev_key = string.format(
    "%d:%d",
    self.session.source_revision or 0,
    self.session.view_revision or 0
  )
end

---@return integer body_height, integer win_width, integer header_lines, integer footer_lines
function TableView:_layout_metrics()
  local cfg = config.get()
  local win_w, win_h = layout.window_dimensions(self.session.workspace and self.session.workspace.win)
  local header_lines = cfg.table.freeze_header and 4 or 2
  local footer_lines = 0
  if cfg.ui.show_status or cfg.ui.show_help then
    footer_lines = 1 -- separator
    if cfg.ui.show_status then
      footer_lines = footer_lines + 1
    end
    if cfg.ui.show_help then
      footer_lines = footer_lines + 1
    end
  end
  local body_h = math.max(1, win_h - header_lines - footer_lines)
  return body_h, win_w, header_lines, footer_lines
end

function TableView:clamp_cursor()
  local rows = self:row_count()
  local vis_cols = self:visible_columns()

  if rows == 0 then
    self.cursor_row = 0
    self.row_offset = 0
  else
    self.cursor_row = math.max(0, math.min(rows - 1, self.cursor_row))
    local body_h = self:_layout_metrics()
    if self.cursor_row < self.row_offset then
      self.row_offset = self.cursor_row
    elseif self.cursor_row >= self.row_offset + body_h then
      self.row_offset = self.cursor_row - body_h + 1
    end
    self.row_offset = math.max(0, math.min(math.max(0, rows - body_h), self.row_offset))
  end

  if #vis_cols == 0 then
    self.cursor_vis_col = 0
    self.vis_col_offset = 0
  else
    self.cursor_vis_col = math.max(0, math.min(#vis_cols - 1, self.cursor_vis_col))
    if self.cursor_vis_col < self.vis_col_offset then
      self.vis_col_offset = self.cursor_vis_col
    end
    -- Ensure cursor_vis_col fits within current window width starting from vis_col_offset
    self:_ensure_cursor_col_visible(vis_cols)
  end
end

---@param vis_cols integer[]
function TableView:_ensure_cursor_col_visible(vis_cols)
  local _, win_w = self:_layout_metrics()
  local row_num_w = self:_row_number_width()
  local avail = math.max(10, win_w - 2 - row_num_w)

  while self.vis_col_offset < self.cursor_vis_col do
    local used = 0
    local fits = false
    for i = self.vis_col_offset + 1, #vis_cols do
      local col_w = self.col_widths[vis_cols[i]] or 10
      local need = (i == self.vis_col_offset + 1) and col_w or (#COL_GAP + col_w)
      if used + need > avail and i > self.vis_col_offset + 1 then
        break
      end
      used = used + need
      if i - 1 == self.cursor_vis_col then
        fits = true
        break
      end
    end
    if fits then
      break
    end
    self.vis_col_offset = self.vis_col_offset + 1
  end
end

---@return integer total prefix width reserved for frozen row numbers (0 if disabled)
function TableView:_row_number_width()
  if not config.get().table.row_numbers then
    return 0
  end
  local max_row = math.max(1, self:total_row_count())
  local digits = math.max(3, #text.format_int(max_row))
  return digits + #COL_GAP
end

---Retrieve a cached row by 0-based `view_row`, or nil if its page hasn't arrived yet.
---@param view_row integer
---@return table|nil
function TableView:_get_cached_row(view_row)
  local page_idx = math.floor(view_row / PAGE_SIZE)
  local page = self.page_cache[page_idx]
  if not page then
    return nil
  end
  return page.rows[(view_row - page.row_offset) + 1]
end

---Merge one column window of a viewport response into the cached row page `page_idx`.
---Cells are stored at their 1-based actual column index, whichever window arrives first, so
---`row.cells[actual_col + 1]` is valid for every loaded window.
---@param page_idx integer
---@param page_data table
function TableView:_put_page(page_idx, page_data)
  local col_off = page_data.col_offset or 0
  local page = self.page_cache[page_idx]
  if not page then
    page = { row_offset = page_data.row_offset, rows = {}, loaded_windows = {} }
    self.page_cache[page_idx] = page
  end
  for i, row in ipairs(page_data.rows or {}) do
    local target = page.rows[i]
    if not target then
      target = {
        view_index = row.view_index,
        record_index = row.record_index,
        source_line = row.source_line,
        cells = {},
      }
      page.rows[i] = target
    end
    for j, cell in ipairs(row.cells or {}) do
      target.cells[col_off + j] = cell
    end
  end
  page.loaded_windows[math.floor(col_off / COL_WINDOW)] = true

  for i = #self.page_order, 1, -1 do
    if self.page_order[i] == page_idx then
      table.remove(self.page_order, i)
      break
    end
  end
  table.insert(self.page_order, page_idx)
  while #self.page_order > MAX_CACHED_PAGES do
    local oldest = table.remove(self.page_order, 1)
    self.page_cache[oldest] = nil
  end
end

---@return boolean true when the column window holding `actual_col` is cached for `view_row`'s page
function TableView:_is_window_loaded(view_row, actual_col)
  local page = self.page_cache[math.floor(view_row / PAGE_SIZE)]
  return page ~= nil and page.loaded_windows[math.floor(actual_col / COL_WINDOW)] == true
end

---@return integer[] sorted column windows holding the columns the viewport can show
function TableView:_visible_col_windows()
  local vis = self:visible_columns()
  local _, win_w = self:_layout_metrics()
  -- Every shown column takes at least one terminal cell, so `win_w` visible columns past
  -- `vis_col_offset` bound what one render can show.
  local last = math.min(#vis, math.max(self.cursor_vis_col + 1, self.vis_col_offset + win_w))
  local seen, windows = {}, {}
  for i = self.vis_col_offset + 1, last do
    local w = math.floor(vis[i] / COL_WINDOW)
    if not seen[w] then
      seen[w] = true
      windows[#windows + 1] = w
    end
  end
  if #windows == 0 then
    windows[1] = 0
  end
  table.sort(windows)
  return windows
end

---Drop cached column windows outside `keep` (a set of window indices). Each page then holds
---only the windows the viewport shows, so horizontal scrolling across a very wide sheet keeps
---memory bounded by the window size, as row paging does for height.
---@param keep table<integer, boolean>
function TableView:_prune_col_windows(keep)
  for _, page in pairs(self.page_cache) do
    for w in pairs(page.loaded_windows) do
      if not keep[w] then
        page.loaded_windows[w] = nil
        for _, row in ipairs(page.rows) do
          for c = w * COL_WINDOW + 1, (w + 1) * COL_WINDOW do
            row.cells[c] = nil
          end
        end
      end
    end
  end
end

---Ensure visible rows + overscan pages are requested asynchronously from `specio-core`.
function TableView:ensure_viewport_loaded()
  local total = self:row_count()
  if total == 0 then
    self:render()
    return
  end

  local cfg = config.get()
  local body_h = self:_layout_metrics()
  local overscan = cfg.table.overscan or 20
  local min_row = math.max(0, self.row_offset - overscan)
  local max_row = math.min(total - 1, self.row_offset + body_h - 1 + overscan)

  local first_page = math.floor(min_row / PAGE_SIZE)
  local last_page = math.floor(max_row / PAGE_SIZE)

  local expected_src_rev = self.session.source_revision
  local expected_view_rev = self.session.view_revision
  local total_cols = (self.session.table_meta and self.session.table_meta.total_cols) or 0
  local windows = self:_visible_col_windows()
  local keep = {}
  for _, window in ipairs(windows) do
    keep[window] = true
  end
  self:_prune_col_windows(keep)

  for page_idx = first_page, last_page do
    for _, window in ipairs(windows) do
      local page = self.page_cache[page_idx]
      local key = string.format("%d:%d", page_idx, window)
      if not (page and page.loaded_windows[window]) and not self.in_flight_pages[key] then
        self.in_flight_pages[key] = true
        self:_request_page(page_idx, window, total_cols, expected_src_rev, expected_view_rev)
      end
    end
  end
end

---Request one column window of one row page; the response is merged by `_put_page`.
function TableView:_request_page(page_idx, window, total_cols, src_rev, view_rev)
  local cfg = config.get()
  local key = string.format("%d:%d", page_idx, window)
  local col_offset = window * COL_WINDOW
  self.session.client:request("table.viewport", {
    session_id = self.session.session_id,
    row_offset = page_idx * PAGE_SIZE,
    row_limit = PAGE_SIZE,
    col_offset = col_offset,
    col_limit = math.min(COL_WINDOW, math.max(1, total_cols - col_offset)),
    max_cell_chars = cfg.table.max_cell_chars,
  }, function(err, res)
    self.in_flight_pages[key] = nil
    if self.session.closed then
      return
    end
    if err then
      self.error_message = protocol.format_error(err)
      self:render()
      return
    end
    -- Reject stale responses deterministically via revision numbers!
    if
      res.session_id ~= self.session.session_id
      or res.source_revision ~= src_rev
      or res.view_revision ~= view_rev
    then
      return
    end

    self.error_message = nil
    self.session.stale = res.stale == true
    self:_put_page(page_idx, res)
    if self.session.active_view == "table" then
      self:render()
    end
  end)
end

---Return normalized selection rectangle in view coordinates, or nil.
---@return table|nil { r1, r2, c1, c2 }
function TableView:selection_bounds()
  if not self.selection then
    return nil
  end
  return {
    r1 = math.min(self.selection.anchor_row, self.cursor_row),
    r2 = math.max(self.selection.anchor_row, self.cursor_row),
    c1 = math.min(self.selection.anchor_vis_col, self.cursor_vis_col),
    c2 = math.max(self.selection.anchor_vis_col, self.cursor_vis_col),
  }
end

---@param actual_col integer
---@return string|nil sort_indicator
function TableView:_sort_indicator_for(actual_col, glyphs)
  for idx, key in ipairs(self.session.active_sort or {}) do
    if key.column == actual_col then
      local arrow = key.direction == "desc" and glyphs.sort_desc or glyphs.sort_asc
      if #(self.session.active_sort or {}) > 1 then
        return arrow .. tostring(idx)
      end
      return arrow
    end
  end
  return nil
end

---@param actual_col integer
---@return boolean
function TableView:_is_col_filtered(actual_col)
  local af = self.session.active_filters
  if not af or not af.filters then
    return false
  end
  for _, cond in ipairs(af.filters) do
    if cond.column == actual_col then
      return true
    end
  end
  return false
end

function TableView:render()
  local ws = self.session.workspace
  if not ws or not ws.buf or not vim.api.nvim_buf_is_valid(ws.buf) then
    return
  end

  local cfg = config.get()
  local g = text.glyphs(cfg.ui.icons)
  local body_h, win_w, header_lines = self:_layout_metrics()
  local meta = self.session.table_meta or { columns = {}, total_rows = 0, filtered_rows = 0, total_cols = 0 }
  local vis_cols = self:visible_columns()

  -- Determine which visible columns fit horizontally inside `win_w` starting at `vis_col_offset`
  local row_num_digits = cfg.table.row_numbers
      and math.max(3, #text.format_int(math.max(1, self:total_row_count())))
    or 0
  local row_num_prefix_w = cfg.table.row_numbers and (row_num_digits + #COL_GAP) or 0
  local avail_w = math.max(10, win_w - 2 - row_num_prefix_w)

  local shown_cols = {} -- list of { vis_idx (0-based), actual_idx (0-based), width, schema }
  local used_w = 0
  for i = self.vis_col_offset + 1, #vis_cols do
    local actual_idx = vis_cols[i]
    local col_w = self.col_widths[actual_idx] or cfg.table.min_column_width
    local gap_w = (#shown_cols == 0) and 0 or #COL_GAP
    if #shown_cols > 0 and used_w + gap_w + col_w > avail_w then
      break
    end
    local fitted_w = math.min(col_w, math.max(cfg.table.min_column_width, avail_w - used_w - gap_w))
    table.insert(shown_cols, {
      vis_idx = i - 1,
      actual_idx = actual_idx,
      width = fitted_w,
      schema = meta.columns[actual_idx + 1],
    })
    used_w = used_w + gap_w + fitted_w
  end

  local lines = {}
  local marks = {}

  local function add_mark(line_idx, col_start, col_end, hl_group, priority)
    if col_end > col_start then
      table.insert(marks, {
        line = line_idx,
        col_start = col_start,
        col_end = col_end,
        hl = hl_group,
        priority = priority or 100,
      })
    end
  end

  -- Line 0: Contextual Title Bar
  local left_title = " Specio / " .. (self.session.name or "Untitled")
  local right_parts = {}
  if self.session.stale then
    table.insert(right_parts, g.stale)
  end
  if self.loading_message then
    table.insert(right_parts, self.loading_message)
  end
  table.insert(right_parts, "TABLE")
  local right_badge = table.concat(right_parts, "  ") .. " "

  local left_w = vim.fn.strdisplaywidth(left_title)
  local right_w = vim.fn.strdisplaywidth(right_badge)
  if left_w + right_w + 2 > win_w then
    left_title = text.truncate_display(left_title, math.max(10, win_w - right_w - 2), g.ellipsis)
    left_w = vim.fn.strdisplaywidth(left_title)
  end
  local title_gap = string.rep(" ", math.max(1, win_w - left_w - right_w))
  local title_line = left_title .. title_gap .. right_badge
  table.insert(lines, title_line)
  add_mark(0, 0, #left_title, "SpecioTitle", 110)
  if self.session.stale then
    local stale_start = #left_title + #title_gap
    add_mark(0, stale_start, stale_start + #g.stale, "SpecioStale", 120)
  end
  local badge_start = #title_line - #"TABLE "
  add_mark(0, badge_start, #title_line, "SpecioBadge", 120)

  -- Line 1: Top separator rule
  local rule_line = text.rule(g.rule, win_w)
  table.insert(lines, rule_line)
  add_mark(1, 0, #rule_line, "SpecioSeparator", 100)

  -- Lines 2..3: Frozen column headers
  if cfg.table.freeze_header then
    local hdr_parts = {}
    local hdr_line_idx = #lines
    local byte_pos = 1 -- leading space
    table.insert(hdr_parts, " ")

    if cfg.table.row_numbers then
      local num_hdr = text.fit_cell("#", row_num_digits, "right", g.ellipsis, false)
      table.insert(hdr_parts, num_hdr)
      add_mark(hdr_line_idx, byte_pos, byte_pos + #num_hdr, "SpecioRowNumber", 110)
      byte_pos = byte_pos + #num_hdr
      table.insert(hdr_parts, COL_GAP)
      byte_pos = byte_pos + #COL_GAP
    end

    for idx, col in ipairs(shown_cols) do
      if idx > 1 then
        table.insert(hdr_parts, COL_GAP)
        byte_pos = byte_pos + #COL_GAP
      end
      local name = (col.schema and col.schema.name) or ("col_" .. (col.actual_idx + 1))
      local suffix = ""
      local sort_ind = self:_sort_indicator_for(col.actual_idx, g)
      if sort_ind then
        suffix = suffix .. " " .. sort_ind
      end
      if self:_is_col_filtered(col.actual_idx) then
        suffix = suffix .. " " .. g.filter
      end
      local align = (col.schema and (col.schema.inferred_type == "integer" or col.schema.inferred_type == "float"))
          and "right"
        or "left"
      local label = name .. suffix
      local fitted = text.fit_cell(label, col.width, align, g.ellipsis, false)
      table.insert(hdr_parts, fitted)
      local hl = (col.vis_idx == self.cursor_vis_col) and "SpecioHeaderActive" or "SpecioHeader"
      add_mark(hdr_line_idx, byte_pos, byte_pos + #fitted, hl, 115)
      byte_pos = byte_pos + #fitted
    end

    -- Overflow indicator when hidden columns exist to the right
    if #shown_cols > 0 and shown_cols[#shown_cols].vis_idx < #vis_cols - 1 then
      local ind = " " .. g.more_right
      table.insert(hdr_parts, ind)
      add_mark(hdr_line_idx, byte_pos, byte_pos + #ind, "SpecioStatus", 110)
    end

    table.insert(lines, table.concat(hdr_parts))
    table.insert(lines, rule_line)
    add_mark(#lines - 1, 0, #rule_line, "SpecioSeparator", 100)
  end

  -- Body rows (virtualized to exact `body_h` lines!)
  local filtered_rows = self:row_count()
  local sel = self:selection_bounds()
  local active_cell_byte_col = 1

  if self.error_message then
    table.insert(lines, " Error: " .. self.error_message)
    add_mark(#lines - 1, 0, #lines[#lines], "SpecioError", 130)
    table.insert(lines, " Press `r` to retry, `R` to open Raw view, or `q` to close.")
    add_mark(#lines - 1, 0, #lines[#lines], "SpecioStatus", 110)
    for _ = 3, body_h do
      table.insert(lines, "")
    end
  elseif filtered_rows == 0 then
    local empty_msg
    if self:total_row_count() == 0 then
      empty_msg = " (No data rows in source)"
    else
      empty_msg = " (No rows match active filters — press `F` to clear filters)"
    end
    table.insert(lines, empty_msg)
    add_mark(#lines - 1, 0, #empty_msg, "SpecioStatus", 115)
    for _ = 2, body_h do
      table.insert(lines, "")
    end
  else
    for offset = 0, body_h - 1 do
      local view_row = self.row_offset + offset
      local line_idx = #lines
      if view_row >= filtered_rows then
        table.insert(lines, "")
      else
        local row_data = self:_get_cached_row(view_row)
        local is_active_row = (view_row == self.cursor_row)
        local row_parts = { " " }
        local byte_pos = 1

        if cfg.table.row_numbers then
          local num_str = text.fit_cell(
            text.format_int(view_row + 1),
            row_num_digits,
            "right",
            g.ellipsis,
            false
          )
          table.insert(row_parts, num_str)
          add_mark(line_idx, byte_pos, byte_pos + #num_str, "SpecioRowNumber", 105)
          byte_pos = byte_pos + #num_str
          table.insert(row_parts, COL_GAP)
          byte_pos = byte_pos + #COL_GAP
        end

        if not row_data then
          local loading_txt = "Loading rows..."
          table.insert(row_parts, loading_txt)
          add_mark(line_idx, byte_pos, byte_pos + #loading_txt, "SpecioLoading", 110)
          table.insert(lines, table.concat(row_parts))
        else
          for idx, col in ipairs(shown_cols) do
            if idx > 1 then
              table.insert(row_parts, COL_GAP)
              byte_pos = byte_pos + #COL_GAP
            end

            local cell = row_data.cells and row_data.cells[col.actual_idx + 1]
            local kind = (cell and cell.kind) or "missing"
            local raw_display = (cell and cell.display) or ""
            local cell_trunc = (cell and cell.truncated) == true
            local window_pending = cell == nil
              and not self:_is_window_loaded(view_row, col.actual_idx)

            local display_str = raw_display
            if window_pending then
              -- This column window has not arrived yet: never present unknown cells as missing.
              display_str = g.ellipsis
            elseif kind == "null" then
              display_str = "null"
            elseif kind == "empty" then
              display_str = g.empty
            elseif kind == "missing" then
              display_str = g.missing
            elseif kind == "blank" then
              display_str = ""
            end

            local align = (kind == "integer" or kind == "float") and "right" or "left"
            local fitted, was_trunc = text.fit_cell(display_str, col.width, align, g.ellipsis, cell_trunc)
            local cell_start = byte_pos
            local cell_end = byte_pos + #fitted
            table.insert(row_parts, fitted)

            local is_active_cell = is_active_row and (col.vis_idx == self.cursor_vis_col)
            if is_active_cell then
              active_cell_byte_col = cell_start
            end

            local match_key = string.format("%d:%d", view_row, col.actual_idx)
            local match_idx = self.search_match_map[match_key]
            local in_sel = sel
              and view_row >= sel.r1
              and view_row <= sel.r2
              and col.vis_idx >= sel.c1
              and col.vis_idx <= sel.c2

            -- Layer highlights cleanly by priority: row < type < match < selection < active cell
            local cell_hl = window_pending and "SpecioLoading"
              or highlights.for_value(kind, display_str)
            add_mark(line_idx, cell_start, cell_end, cell_hl, 110)
            if was_trunc and #fitted >= #g.ellipsis then
              add_mark(line_idx, cell_end - #g.ellipsis, cell_end, "SpecioTruncated", 115)
            end
            if match_idx then
              local mhl = (match_idx == self.current_match_idx) and "SpecioMatchCurrent" or "SpecioMatch"
              add_mark(line_idx, cell_start, cell_end, mhl, 130)
            end
            if in_sel then
              add_mark(line_idx, cell_start, cell_end, "SpecioSelection", 140)
            end
            if is_active_cell then
              add_mark(line_idx, cell_start, cell_end, "SpecioCellActive", 150)
            end

            byte_pos = cell_end
          end

          local full_line = table.concat(row_parts)
          table.insert(lines, full_line)
          if is_active_row then
            add_mark(line_idx, 0, #full_line, "SpecioRowActive", 90)
          end
        end
      end
    end
  end

  -- Footer: separator + status + contextual hints
  if cfg.ui.show_status or cfg.ui.show_help then
    table.insert(lines, rule_line)
    add_mark(#lines - 1, 0, #rule_line, "SpecioSeparator", 100)

    if cfg.ui.show_status then
      local parts = {}
      if filtered_rows == self:total_row_count() then
        table.insert(
          parts,
          string.format(
            "Row %s / %s",
            text.format_int(filtered_rows > 0 and (self.cursor_row + 1) or 0),
            text.format_int(filtered_rows)
          )
        )
      else
        table.insert(
          parts,
          string.format(
            "Row %s / %s (of %s)",
            text.format_int(filtered_rows > 0 and (self.cursor_row + 1) or 0),
            text.format_int(filtered_rows),
            text.format_int(self:total_row_count())
          )
        )
      end

      local cur_actual = self:current_actual_col()
      local cur_schema = cur_actual ~= nil and meta.columns[cur_actual + 1] or nil
      if cur_schema then
        table.insert(
          parts,
          string.format(
            "Col %d/%d (%s:%s)",
            self.cursor_vis_col + 1,
            #vis_cols,
            cur_schema.name,
            cur_schema.inferred_type or "string"
          )
        )
      else
        table.insert(parts, string.format("%d columns", #vis_cols))
      end

      local filter_count = (self.session.active_filters and #(self.session.active_filters.filters or {})) or 0
      if filter_count > 0 then
        local comb = (self.session.active_filters.combinator or "and"):upper()
        table.insert(parts, string.format("Filters: %d (%s)", filter_count, comb))
      else
        table.insert(parts, "No filters")
      end

      local sort_count = #(self.session.active_sort or {})
      if sort_count > 0 then
        local sort_labels = {}
        for _, sk in ipairs(self.session.active_sort) do
          local cname = (meta.columns[sk.column + 1] and meta.columns[sk.column + 1].name) or tostring(sk.column + 1)
          table.insert(sort_labels, cname .. (sk.direction == "desc" and g.sort_desc or g.sort_asc))
        end
        table.insert(parts, "Sort: " .. table.concat(sort_labels, ", "))
      end

      if self.search_query then
        local m_str = string.format(
          "Match %d/%d%s",
          self.current_match_idx or 0,
          self.search_total,
          self.search_truncated and "+" or ""
        )
        table.insert(parts, m_str)
      end

      if sel then
        table.insert(
          parts,
          string.format("Sel %dx%d", sel.r2 - sel.r1 + 1, sel.c2 - sel.c1 + 1)
        )
      end

      local status_line = " " .. table.concat(parts, g.sep)
      table.insert(lines, status_line)
      add_mark(#lines - 1, 0, #status_line, "SpecioStatus", 110)
    end

    if cfg.ui.show_help then
      local km = cfg.keymaps
      local hints = {
        { km.search, "Search" },
        { km.filter, "Filter" },
        { km.sort, "Sort" },
        { "Enter", "Inspect" },
        { km.select, "Select" },
        { km.yank, "Copy" },
        { km.goto_source, "Source" },
      }
      if vim.tbl_contains(self.session.available_views, "tree") then
        table.insert(hints, { "T", "Tree" })
      end
      if vim.tbl_contains(self.session.available_views, "workbook") then
        table.insert(hints, { "W", "Workbook" })
      end
      table.insert(hints, { km.help, "Help" })
      local hparts = { " " }
      local hline_idx = #lines
      local bpos = 1
      for idx, item in ipairs(hints) do
        if idx > 1 then
          table.insert(hparts, "  ")
          bpos = bpos + 2
        end
        local k = item[1]
        local d = " " .. item[2]
        table.insert(hparts, k)
        add_mark(hline_idx, bpos, bpos + #k, "SpecioHintKey", 110)
        bpos = bpos + #k
        table.insert(hparts, d)
        add_mark(hline_idx, bpos, bpos + #d, "SpecioHintDesc", 110)
        bpos = bpos + #d
      end
      table.insert(lines, table.concat(hparts))
    end
  end

  vim.bo[ws.buf].modifiable = true
  vim.api.nvim_buf_set_lines(ws.buf, 0, -1, false, lines)
  vim.bo[ws.buf].modifiable = false

  vim.api.nvim_buf_clear_namespace(ws.buf, NS, 0, -1)
  for _, m in ipairs(marks) do
    pcall(vim.api.nvim_buf_set_extmark, ws.buf, NS, m.line, m.col_start, {
      end_col = m.col_end,
      hl_group = m.hl,
      priority = m.priority,
    })
  end

  -- Position Neovim cursor on the active data row & active column while locking viewport leftcol = 0
  if ws.win and vim.api.nvim_win_is_valid(ws.win) and filtered_rows > 0 then
    local target_line = math.min(#lines, header_lines + (self.cursor_row - self.row_offset) + 1)
    local line_len = #(lines[target_line] or "")
    local target_col = math.max(0, math.min(math.max(0, line_len - 1), active_cell_byte_col))
    layout.set_cursor_locked(ws.win, target_line, target_col)
  end
end

-- === Navigation ===

function TableView:move_rows(delta)
  local rows = self:row_count()
  if rows == 0 then
    return
  end
  self.cursor_row = math.max(0, math.min(rows - 1, self.cursor_row + delta))
  self:clamp_cursor()
  self:render()
  self:ensure_viewport_loaded()
end

function TableView:jump_to_row(row_idx)
  local rows = self:row_count()
  if rows == 0 then
    return
  end
  self.cursor_row = math.max(0, math.min(rows - 1, row_idx))
  self:clamp_cursor()
  self:render()
  self:ensure_viewport_loaded()
end

function TableView:move_cols(delta)
  local vis = self:visible_columns()
  if #vis == 0 then
    return
  end
  self.cursor_vis_col = math.max(0, math.min(#vis - 1, self.cursor_vis_col + delta))
  self:clamp_cursor()
  self:render()
  self:ensure_viewport_loaded()
end

function TableView:jump_to_vis_col(col_idx)
  local vis = self:visible_columns()
  if #vis == 0 then
    return
  end
  self.cursor_vis_col = math.max(0, math.min(#vis - 1, col_idx))
  self:clamp_cursor()
  self:render()
  self:ensure_viewport_loaded()
end

function TableView:scroll_page(factor)
  local body_h = self:_layout_metrics()
  local mag = math.max(1, math.floor(body_h * math.abs(factor)))
  local step = factor < 0 and -mag or mag
  self:move_rows(step)
end

---Scroll horizontally by approximately one visible screenful of columns.
---@param direction integer 1 for right, -1 for left
function TableView:scroll_cols_page(direction)
  local vis = self:visible_columns()
  if #vis == 0 then
    return
  end
  local _, win_w = self:_layout_metrics()
  local row_num_w = self:_row_number_width()
  local avail = math.max(10, win_w - 2 - row_num_w)

  if direction > 0 then
    local used = 0
    local next_col = self.vis_col_offset
    for i = self.vis_col_offset + 1, #vis do
      local col_w = self.col_widths[vis[i]] or 10
      local need = (i == self.vis_col_offset + 1) and col_w or (#COL_GAP + col_w)
      if i > self.vis_col_offset + 1 and used + need > avail then
        next_col = i - 1
        break
      end
      used = used + need
      next_col = i - 1
    end
    if next_col <= self.cursor_vis_col then
      next_col = math.min(#vis - 1, self.cursor_vis_col + 1)
    end
    self.cursor_vis_col = next_col
    self.vis_col_offset = math.min(next_col, self.vis_col_offset + math.max(1, next_col - self.vis_col_offset))
  else
    local used = 0
    local prev_col = math.max(0, self.vis_col_offset - 1)
    for i = self.vis_col_offset, 1, -1 do
      local col_w = self.col_widths[vis[i]] or 10
      local need = (i == self.vis_col_offset) and col_w or (#COL_GAP + col_w)
      if i < self.vis_col_offset and used + need > avail then
        break
      end
      used = used + need
      prev_col = i - 1
    end
    self.vis_col_offset = prev_col
    self.cursor_vis_col = prev_col
  end

  self:clamp_cursor()
  self:render()
  self:ensure_viewport_loaded()
end

function TableView:prompt_goto_row()
  local total = self:row_count()
  if total == 0 then
    vim.notify("Specio: table has no rows", vim.log.levels.INFO)
    return
  end
  vim.ui.input({
    prompt = string.format("Go to row (1..%s): ", text.format_int(total)),
  }, function(input)
    if not input or vim.trim(input) == "" then
      return
    end
    local cleaned = vim.trim(input):gsub(",", "")
    local num = tonumber(cleaned)
    if not num or num ~= math.floor(num) or num < 1 then
      vim.notify("Specio: enter a valid positive row number", vim.log.levels.WARN)
      return
    end
    self:jump_to_row(math.min(total - 1, num - 1))
  end)
end

-- === Column manipulation ===

function TableView:resize_current_column(delta)
  local actual = self:current_actual_col()
  if actual == nil then
    return
  end
  local cfg = config.get()
  local cur = self.col_widths[actual] or cfg.table.min_column_width
  self.col_widths[actual] = math.max(cfg.table.min_column_width, math.min(120, cur + delta))
  self:clamp_cursor()
  self:render()
  self:ensure_viewport_loaded()
end

function TableView:toggle_column_visibility(actual_col)
  local vis = self:visible_columns()
  if not self.hidden_cols[actual_col] and #vis <= 1 then
    vim.notify("Specio: at least one column must remain visible", vim.log.levels.WARN)
    return
  end
  if self.hidden_cols[actual_col] then
    self.hidden_cols[actual_col] = nil
  else
    self.hidden_cols[actual_col] = true
  end
  self:clamp_cursor()
  self:render()
  self:ensure_viewport_loaded()
end

function TableView:move_current_column(delta)
  local vis = self:visible_columns()
  local cur_actual = vis[self.cursor_vis_col + 1]
  local target_vis = self.cursor_vis_col + delta
  if cur_actual == nil or target_vis < 0 or target_vis >= #vis then
    return
  end
  local swap_actual = vis[target_vis + 1]
  local pos_a, pos_b
  for i, idx in ipairs(self.col_order) do
    if idx == cur_actual then
      pos_a = i
    elseif idx == swap_actual then
      pos_b = i
    end
  end
  if pos_a and pos_b then
    self.col_order[pos_a], self.col_order[pos_b] = self.col_order[pos_b], self.col_order[pos_a]
    self.cursor_vis_col = target_vis
    self:clamp_cursor()
    self:render()
    self:ensure_viewport_loaded()
  end
end

function TableView:reset_columns()
  self.col_order = {}
  self.hidden_cols = {}
  self.col_widths = {}
  self:sync_columns_from_meta()
  self:render()
end

-- === Selection, Inspection, Copy, Source Jump, Export ===

function TableView:toggle_selection()
  if self.selection then
    self.selection = nil
  else
    self.selection = {
      anchor_row = self.cursor_row,
      anchor_vis_col = self.cursor_vis_col,
    }
  end
  self:render()
end

function TableView:clear_selection()
  if self.selection then
    self.selection = nil
    self:render()
  end
end

function TableView:inspect_current_cell(cb)
  local actual_col = self:current_actual_col()
  if actual_col == nil or self:row_count() == 0 then
    return
  end
  self.session.client:request("table.inspect_cell", {
    session_id = self.session.session_id,
    view_row = self.cursor_row,
    col_index = actual_col,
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
    inspector.open(self.session, res)
    if cb then
      cb(nil, res)
    end
  end)
end

function TableView:yank_selection(cb)
  if self:row_count() == 0 then
    return
  end
  local sel = self:selection_bounds()
  if sel then
    local vis = self:visible_columns()
    local cols = {}
    for c = sel.c1, sel.c2 do
      if vis[c + 1] ~= nil then
        table.insert(cols, vis[c + 1])
      end
    end
    self.session.client:request("table.export", {
      session_id = self.session.session_id,
      format = "tsv",
      row_start = sel.r1,
      row_end = sel.r2,
      cols = cols,
      include_header = false,
      destination = nil,
    }, function(err, res)
      if err then
        vim.notify("Specio copy failed: " .. protocol.format_error(err), vim.log.levels.ERROR)
        if cb then
          cb(err, nil)
        end
        return
      end
      local content = (res and res.content) or ""
      vim.fn.setreg('"', content)
      pcall(vim.fn.setreg, "+", content)
      vim.notify(
        string.format(
          "Specio: copied %dx%d range (%d bytes)",
          sel.r2 - sel.r1 + 1,
          #cols,
          #content
        ),
        vim.log.levels.INFO
      )
      if cb then
        cb(nil, content)
      end
    end)
  else
    local actual_col = self:current_actual_col()
    if actual_col == nil then
      return
    end
    self.session.client:request("table.inspect_cell", {
      session_id = self.session.session_id,
      view_row = self.cursor_row,
      col_index = actual_col,
    }, function(err, res)
      if err then
        vim.notify("Specio copy failed: " .. protocol.format_error(err), vim.log.levels.ERROR)
        if cb then
          cb(err, nil)
        end
        return
      end
      local val = (res and res.cell and res.cell.raw) or ""
      vim.fn.setreg('"', val)
      pcall(vim.fn.setreg, "+", val)
      vim.notify(string.format("Specio: copied cell value (%d bytes)", #val), vim.log.levels.INFO)
      if cb then
        cb(nil, val)
      end
    end)
  end
end

function TableView:goto_source()
  local actual_col = self:current_actual_col()
  if actual_col == nil or self:row_count() == 0 then
    return
  end
  self.session.client:request("table.inspect_cell", {
    session_id = self.session.session_id,
    view_row = self.cursor_row,
    col_index = actual_col,
  }, function(err, res)
    if err or not res or not res.source then
      vim.notify("Specio: unable to locate original source position", vim.log.levels.WARN)
      return
    end
    self.session:jump_to_source(res.source)
  end)
end

function TableView:export_data(format, scope, destination, cb)
  if self:row_count() == 0 then
    vim.notify("Specio: no rows to export", vim.log.levels.WARN)
    return
  end
  local vis = self:visible_columns()
  local row_start, row_end, cols

  if scope == "all_filtered" then
    row_start = 0
    row_end = self:row_count() - 1
    cols = vis
  else
    local sel = self:selection_bounds()
    if sel then
      row_start = sel.r1
      row_end = sel.r2
      cols = {}
      for c = sel.c1, sel.c2 do
        if vis[c + 1] ~= nil then
          table.insert(cols, vis[c + 1])
        end
      end
    else
      row_start = self.cursor_row
      row_end = self.cursor_row
      cols = vis
    end
  end

  self.session.client:request("table.export", {
    session_id = self.session.session_id,
    format = format,
    row_start = row_start,
    row_end = row_end,
    cols = cols,
    include_header = true,
    destination = destination,
  }, function(err, res)
    if err then
      vim.notify("Specio export failed: " .. protocol.format_error(err), vim.log.levels.ERROR)
      if cb then
        cb(err, nil)
      end
      return
    end
    if destination then
      vim.notify(
        string.format("Specio: exported %d row(s) to %s", res.row_count or 0, destination),
        vim.log.levels.INFO
      )
    else
      local content = res.content or ""
      vim.fn.setreg('"', content)
      pcall(vim.fn.setreg, "+", content)
      vim.notify(
        string.format("Specio: copied %s export (%d rows, %d bytes)", format:upper(), res.row_count or 0, #content),
        vim.log.levels.INFO
      )
    end
    if cb then
      cb(nil, res)
    end
  end)
end

-- === Filter, Sort, Search ===

function TableView:set_filters(filter_spec, cb)
  self.loading_message = "Filtering..."
  self:render()

  self.session.client:request("table.set_filters", {
    session_id = self.session.session_id,
    combinator = filter_spec.combinator or "and",
    filters = filter_spec.filters or {},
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
    self.session.active_filters = res.active_filters
    if self.session.table_meta then
      self.session.table_meta.filtered_rows = res.filtered_rows
      self.session.table_meta.total_rows = res.total_rows
    end
    self.selection = nil
    self:clear_search()
    self.cursor_row = 0
    self.row_offset = 0
    self:invalidate_cache()
    self:clamp_cursor()
    self:render()
    self:ensure_viewport_loaded()
    if cb then
      cb(nil, res)
    end
  end)
end

function TableView:set_sort(sort_keys, cb)
  self.loading_message = "Sorting..."
  self:render()

  self.session.client:request("table.set_sort", {
    session_id = self.session.session_id,
    sort = sort_keys or {},
  }, function(err, res)
    self.loading_message = nil
    if self.session.closed then
      return
    end
    if err then
      vim.notify("Specio sort error: " .. protocol.format_error(err), vim.log.levels.ERROR)
      self:render()
      if cb then
        cb(err, nil)
      end
      return
    end

    self.session.source_revision = res.source_revision
    self.session.view_revision = res.view_revision
    self.session.active_sort = res.active_sort or {}
    self.selection = nil
    self:clear_search()
    self.cursor_row = 0
    self.row_offset = 0
    self:invalidate_cache()
    self:clamp_cursor()
    self:render()
    self:ensure_viewport_loaded()
    if cb then
      cb(nil, res)
    end
  end)
end

function TableView:clear_search()
  self.search_query = nil
  self.search_matches = {}
  self.search_match_map = {}
  self.search_total = 0
  self.search_truncated = false
  self.current_match_idx = nil
end

---Parse optional prefixes (`re:`, `cs:`, `col:`) from interactive search prompt.
---@param input string
---@return table parsed
function M.parse_search_input(input, current_col)
  local mode = "plain"
  local case_sensitive = false
  local column = nil
  local rest = input

  while true do
    if vim.startswith(rest, "re:") then
      mode = "regex"
      rest = rest:sub(4)
    elseif vim.startswith(rest, "cs:") then
      case_sensitive = true
      rest = rest:sub(4)
    elseif vim.startswith(rest, "col:") then
      column = current_col
      rest = rest:sub(5)
    else
      break
    end
  end

  return {
    query = rest,
    mode = mode,
    case_sensitive = case_sensitive,
    column = column,
  }
end

function TableView:run_search_input(input, cb)
  self.last_search_input = input
  if vim.trim(input) == "" then
    self:clear_search()
    self:render()
    if cb then
      cb(nil, nil)
    end
    return
  end

  local parsed = M.parse_search_input(input, self:current_actual_col())
  self:search(parsed, cb)
end

function TableView:search(opts, cb)
  self.loading_message = "Searching..."
  self:render()

  local expected_src_rev = self.session.source_revision
  local expected_view_rev = self.session.view_revision

  self.session.client:request("table.search", {
    session_id = self.session.session_id,
    query = opts.query,
    mode = opts.mode or "plain",
    case_sensitive = opts.case_sensitive == true,
    column = opts.column,
    max_matches = opts.max_matches or 10000,
  }, function(err, res)
    self.loading_message = nil
    if self.session.closed then
      return
    end
    if err then
      vim.notify("Specio search error: " .. protocol.format_error(err), vim.log.levels.ERROR)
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
    for idx, m in ipairs(self.search_matches) do
      self.search_match_map[string.format("%d:%d", m.view_row, m.col_index)] = idx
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

function TableView:jump_to_match(idx)
  if #self.search_matches == 0 then
    return
  end
  local wrapped = ((idx - 1) % #self.search_matches) + 1
  self.current_match_idx = wrapped
  local m = self.search_matches[wrapped]
  self.cursor_row = m.view_row

  -- Locate matching visible column
  local vis = self:visible_columns()
  for vidx, actual in ipairs(vis) do
    if actual == m.col_index then
      self.cursor_vis_col = vidx - 1
      break
    end
  end

  self:clamp_cursor()
  self:render()
  self:ensure_viewport_loaded()
end

function TableView:next_match(step)
  if #self.search_matches == 0 then
    vim.notify("Specio: no active search matches", vim.log.levels.INFO)
    return
  end
  local base = self.current_match_idx or 0
  self:jump_to_match(base + step)
end

-- === Activation & Buffer-local Keymaps ===

function TableView:activate()
  self:bind_keymaps()
  self:sync_columns_from_meta()
  self:clamp_cursor()
  self:render()
  self:ensure_viewport_loaded()
end

function TableView:bind_keymaps()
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

  -- Standard Vim navigation + Shift+Arrows pagination + count-prefixed jump
  map("j", function() self:move_rows(math.max(1, vim.v.count)) end, "Specio: next row")
  map("<Down>", function() self:move_rows(math.max(1, vim.v.count)) end, "Specio: next row")
  map("k", function() self:move_rows(-math.max(1, vim.v.count)) end, "Specio: previous row")
  map("<Up>", function() self:move_rows(-math.max(1, vim.v.count)) end, "Specio: previous row")
  map("l", function() self:move_cols(math.max(1, vim.v.count)) end, "Specio: next column")
  map("<Right>", function() self:move_cols(math.max(1, vim.v.count)) end, "Specio: next column")
  map("<Tab>", function() self:move_cols(1) end, "Specio: next column")
  map("h", function() self:move_cols(-math.max(1, vim.v.count)) end, "Specio: previous column")
  map("<Left>", function() self:move_cols(-math.max(1, vim.v.count)) end, "Specio: previous column")
  map("<S-Tab>", function() self:move_cols(-1) end, "Specio: previous column")
  map("<S-Down>", function() self:scroll_page(1.0) end, "Specio: next page")
  map("<PageDown>", function() self:scroll_page(1.0) end, "Specio: next page")
  map("<S-Up>", function() self:scroll_page(-1.0) end, "Specio: previous page")
  map("<PageUp>", function() self:scroll_page(-1.0) end, "Specio: previous page")
  map("<S-Right>", function() self:scroll_cols_page(1) end, "Specio: next column page")
  map("<S-Left>", function() self:scroll_cols_page(-1) end, "Specio: previous column page")
  map("gg", function()
    if vim.v.count > 0 then
      self:jump_to_row(vim.v.count - 1)
    else
      self:jump_to_row(0)
    end
  end, "Specio: first row or [count] row")
  map("G", function()
    if vim.v.count > 0 then
      self:jump_to_row(vim.v.count - 1)
    else
      self:jump_to_row(self:row_count() - 1)
    end
  end, "Specio: last row or [count] row")
  map("0", function() self:jump_to_vis_col(0) end, "Specio: first column")
  map("$", function() self:jump_to_vis_col(#self:visible_columns() - 1) end, "Specio: last column")
  map("<C-d>", function() self:scroll_page(0.5) end, "Specio: half page down")
  map("<C-u>", function() self:scroll_page(-0.5) end, "Specio: half page up")
  map("<C-f>", function() self:scroll_page(1.0) end, "Specio: full page down")
  map("<C-b>", function() self:scroll_page(-1.0) end, "Specio: full page up")
  map(km.goto_row, function() self:prompt_goto_row() end, "Specio: jump to row")

  -- Interactive exploration actions
  map(km.inspect, function() self:inspect_current_cell() end, "Specio: inspect cell")
  map(km.search, function() picker.open_search_prompt(self) end, "Specio: search")
  map(km.next_match, function() self:next_match(1) end, "Specio: next match")
  map(km.prev_match, function() self:next_match(-1) end, "Specio: previous match")
  map(km.filter, function() picker.open_filter_builder(self) end, "Specio: filter builder")
  map(km.clear_filters, function() self:set_filters({ combinator = "and", filters = {} }) end, "Specio: clear filters")
  map(km.sort, function() picker.open_sort_builder(self) end, "Specio: sort options")
  map(km.clear_sort, function() self:set_sort({}) end, "Specio: reset sort")
  map(km.select, function() self:toggle_selection() end, "Specio: toggle range selection")
  map("<Esc>", function()
    if self.selection then
      self:clear_selection()
    elseif self.search_query then
      self:clear_search()
      self:render()
    end
  end, "Specio: clear selection/search")
  map(km.yank, function() self:yank_selection() end, "Specio: copy cell or range")
  map(km.export, function() picker.open_export_builder(self) end, "Specio: export")
  map(km.columns, function() picker.open_column_manager(self) end, "Specio: column controls")
  map(km.resize_wider, function() self:resize_current_column(4) end, "Specio: widen column")
  map(km.resize_narrower, function() self:resize_current_column(-4) end, "Specio: narrow column")
  map(km.goto_source, function() self:goto_source() end, "Specio: jump to source")
  map(km.tree, function()
    local ok, reason = self.session:switch_view("tree")
    if not ok then
      vim.notify("Specio: " .. reason, vim.log.levels.INFO)
    end
  end, "Specio: tree view")
  map("W", function()
    local ok, reason = self.session:switch_view("workbook")
    if not ok then
      vim.notify("Specio: " .. reason, vim.log.levels.INFO)
    end
  end, "Specio: workbook view")
  map("E", function()
    local ok, reason = self.session:switch_view("events")
    if not ok then
      vim.notify("Specio: " .. reason, vim.log.levels.INFO)
    end
  end, "Specio: event stream view")
  map(km.raw, function()
    local ok, reason = self.session:switch_view("raw")
    if not ok then
      vim.notify("Specio: " .. reason, vim.log.levels.INFO)
    end
  end, "Specio: raw view")
  map(km.refresh, function() self.session:refresh() end, "Specio: refresh")
  map(km.help, function() help_ui.open("table") end, "Specio: help")
  map(km.close, function() self.session:close() end, "Specio: close")
end

return M
