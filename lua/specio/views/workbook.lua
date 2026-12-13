local axis = require("specio.ui.grid.axis")
local borders = require("specio.ui.grid.borders")
local compose = require("specio.ui.grid.compose")
local grid_style = require("specio.ui.grid.style")
local grid_wrap = require("specio.ui.grid.wrap")
local config = require("specio.config")
local help_ui = require("specio.ui.help")
local highlights = require("specio.ui.highlights")
local inspector = require("specio.ui.inspector")
local layout = require("specio.ui.layout")
local pages_mod = require("specio.ui.grid.pages")
local protocol = require("specio.core.protocol")
local text = require("specio.utils.text")

local M = {}

local NS = vim.api.nvim_create_namespace("specio_workbook_view")
local PAGE_SIZE = 100
local MAX_CACHED_PAGES = 20
-- Columns per viewport request; must not exceed specio-core's MAX_VIEWPORT_COLS (500).
-- A page caches whole rows, filled one column window at a time. 64 keeps a page of a wide
-- sheet small (design §10): source view fetches only the windows its columns fall in.
local COL_WINDOW = 64
local COL_GAP = "  "

local WorkbookView = {}
WorkbookView.__index = WorkbookView

---@param col integer 0-based Excel column index
---@return string
function M.col_letters(col)
  local chars = {}
  local c = col
  while true do
    local rem = c % 26
    table.insert(chars, 1, string.char(65 + rem))
    if c < 26 then
      break
    end
    c = math.floor(c / 26) - 1
  end
  return table.concat(chars)
end

---@param ref string
---@return integer|nil abs_row, integer|nil abs_col
function M.parse_cell_ref(ref)
  local cleaned = vim.trim(ref or ""):gsub("%$", "")
  local col_str, row_str = cleaned:match("^([A-Za-z]+)(%d+)$")
  if not col_str or not row_str then
    return nil, nil
  end
  local col = 0
  for i = 1, #col_str do
    col = col * 26 + (string.byte(col_str:upper(), i) - 64)
  end
  local row = tonumber(row_str)
  if not row or row < 1 then
    return nil, nil
  end
  return row - 1, col - 1
end

---@param session table
---@return table
function M.new(session)
  return setmetatable({
    session = session,
    -- Relative 0-based offsets inside active worksheet's used bounding box
    cursor_rel_row = 0,
    cursor_rel_col = 0,
    row_offset = 0,
    col_offset = 0,
    -- Column width overrides keyed by abs_col
    col_widths = {},
    -- Selection in relative coords: nil or { anchor_row, anchor_col }
    selection = nil,
    -- Search state
    last_search_input = "",
    search_query = nil,
    search_matches = {},
    search_match_map = {}, -- ["abs_row:abs_col"] = idx
    search_total = 0,
    search_truncated = false,
    current_match_idx = nil,
    -- Bounded page cache for the active worksheet: rows x 500-column windows
    pages = pages_mod.new({
      page_size = PAGE_SIZE,
      window = COL_WINDOW,
      max_pages = MAX_CACHED_PAGES,
    }),
    columns = {}, -- WorkbookColumnDto[] from viewport
    loading_message = nil,
    error_message = nil,
    -- Source presentation (ADR-008). `source` and `compact` address the sheet from A1 using the
    -- result of `workbook.sheet_layout`; `semantic` keeps the used-range view.
    sheet_layout = nil,
    layout_gen = 0,
    layout_inflight = false,
    styles = {}, -- registry style id -> PresentationStyle, from viewport responses
    color_styles = {}, -- "<style id>:<#RRGGBB>" -> style with a number-format [Color]
    presentation_override = nil,
  }, WorkbookView)
end

local MAX_EXCEL_ROWS = 1048576
local MAX_EXCEL_COLS = 16384

---Binary search the sorted, non-overlapping `<col>` ranges of a sheet layout.
---@param specs table[] ColumnSpec[] { start_col, end_col, width?, hidden? }
---@param abs_col integer
---@return table|nil
local function find_col_spec(specs, abs_col)
  local lo, hi = 1, #specs
  while lo <= hi do
    local mid = math.floor((lo + hi) / 2)
    local spec = specs[mid]
    if abs_col < spec.start_col then
      hi = mid - 1
    elseif abs_col > spec.end_col then
      lo = mid + 1
    else
      return spec
    end
  end
  return nil
end
M._find_col_spec = find_col_spec

---Terminal cells for an Excel column width in character units (design §7.1).
---Rounded to whole terminal cells without subtracting Excel's 0.71 padding, so monospace
---columns do not clip proportional-font text or integer widths written by scripts.
---@param width number
---@return integer
function M.width_to_cells(width)
  if width <= 0 then
    return 0
  end
  return math.max(1, math.floor(width + 0.5))
end

---@return table|nil active SheetSummary
function WorkbookView:active_sheet_summary()
  local meta = self.session.workbook_meta
  if not meta or not meta.sheets then
    return nil
  end
  return meta.sheets[(meta.active_sheet_index or 0) + 1]
end

function WorkbookView:invalidate_cache()
  self.pages:clear()
  self.columns = {}
  self:_invalidate_heights()
end

---Release resources shared across sessions (generated source-style groups).
function WorkbookView:destroy()
  if self.style_acquired then
    self.style_acquired = false
    grid_style.release()
  end
end

---Active presentation: a viewer override, else `workbook.presentation`. A core without
---source presentation support always gets `semantic`.
---@return "source"|"compact"|"semantic"
function WorkbookView:presentation()
  local mode = self.presentation_override or config.get().workbook.presentation
  if mode ~= "semantic" and not self:_core_has_presentation() then
    return "semantic"
  end
  return mode
end

---@return boolean
function WorkbookView:_core_has_presentation()
  local client = self.session.client
  local caps = client and client.handshake_info and client.handshake_info.capabilities
  return type(caps) == "table" and (tonumber(caps.presentation_version) or 0) >= 1
end

---True when the sheet is addressed from A1 with its source layout (`source`, `compact`).
---@return boolean
function WorkbookView:_absolute()
  return self:presentation() ~= "semantic"
end

---Absolute coordinates of relative (0, 0): A1 in source layouts, the used range's corner in
---`semantic`. Cursor, offsets and selection are relative to this origin.
---@return integer row, integer col
function WorkbookView:_origin()
  if self:_absolute() then
    return 0, 0
  end
  local s = self:active_sheet_summary()
  return (s and s.start_row) or 0, (s and s.start_col) or 0
end

---Locale for number formats: `workbook.locale`, else Neovim's `v:lc_time` (design §15, Q8).
---@return string
function WorkbookView:locale()
  local configured = config.get().workbook.locale
  if type(configured) == "string" and configured ~= "" then
    return configured
  end
  local lc = vim.v.lc_time
  return (type(lc) == "string" and lc ~= "") and lc or "C"
end

local COMMA_DECIMAL = { pt = true, es = true, fr = true, de = true, it = true }

---Decimal mark of the locale, for General numbers (formatted ones come from the core).
---@return string
function WorkbookView:_decimal_mark()
  local lang = self:locale():lower():match("^(%a%a)")
  return (lang and COMMA_DECIMAL[lang]) and "," or "."
end

---@return boolean
function WorkbookView:_reveal_hidden()
  if self.reveal_hidden_override ~= nil then
    return self.reveal_hidden_override
  end
  return config.get().workbook.reveal_hidden
end

---The source's hidden-row run holding `r`, as `{ first, last }`, whether or not hidden rows
---are revealed. Binary search over the runs `workbook.sheet_layout` sent.
---@param r integer
---@return integer[]|nil
function WorkbookView:_source_hidden_run(r)
  local runs = self.sheet_layout and self.sheet_layout.hidden_rows
  if type(runs) ~= "table" then
    return nil
  end
  local lo, hi = 1, #runs
  while lo <= hi do
    local mid = math.floor((lo + hi) / 2)
    local run = runs[mid]
    if r < run[1] then
      hi = mid - 1
    elseif r > run[2] then
      lo = mid + 1
    else
      return run
    end
  end
  return nil
end

---Whether row `r` is hidden in the source (runs, or the row's own flag once loaded).
function WorkbookView:_row_hidden_in_source(r)
  if self:_source_hidden_run(r) then
    return true
  end
  local row = self.pages:row(r)
  return row ~= nil and row.hidden == true
end

---Whether row `r` is hidden on screen: hidden in the source, in a source layout, and not
---revealed (design §7.7).
function WorkbookView:_row_hidden(r)
  return self:_absolute() and not self:_reveal_hidden() and self:_row_hidden_in_source(r)
end

---Whether column `c` is hidden in the source (flagged, or zero wide).
function WorkbookView:_col_hidden_in_source(c)
  local lay = self.sheet_layout and self.sheet_layout.layout
  local spec = lay and find_col_spec(lay.columns or {}, c)
  return spec ~= nil and (spec.hidden == true or (tonumber(spec.width) or 1) <= 0)
end

---The next shown row from `r` in direction `step` (+1 or -1), skipping hidden runs whole,
---or nil past the sheet's edge.
function WorkbookView:_next_shown_row(r, step)
  local rows = self:row_count()
  local hiding = self:_absolute() and not self:_reveal_hidden()
  local nr = r + step
  while nr >= 0 and nr < rows do
    local run = hiding and self:_source_hidden_run(nr)
    if run then
      nr = (step > 0) and (run[2] + 1) or (run[1] - 1)
    elseif hiding and self:_row_hidden_in_source(nr) then
      nr = nr + step
    else
      return nr
    end
  end
  return nil
end

---`r` if it is shown, else the next shown row after it, else the one before.
function WorkbookView:_shown_row(r)
  if not self:_row_hidden(r) then
    return r
  end
  return self:_next_shown_row(r, 1) or self:_next_shown_row(r, -1) or r
end

---Rows from `from` that hold `lines` shown rows, hidden runs skipped (at least `lines`).
function WorkbookView:_rows_spanning(from, lines)
  local rows = self:row_count()
  local r, n = from, 0
  local hiding = self:_absolute() and not self:_reveal_hidden()
  while n < lines and r < rows do
    local run = hiding and self:_source_hidden_run(r)
    if run then
      r = run[2] + 1
    else
      n = n + 1
      r = r + 1
    end
  end
  return math.max(lines, r - from)
end

---Rows and columns hidden in the source inside absolute bounds `b`.
---@return integer rows, integer cols
function WorkbookView:_hidden_in(b)
  if not self:_absolute() then
    return 0, 0
  end
  local rows = 0
  for _, run in ipairs((self.sheet_layout and self.sheet_layout.hidden_rows) or {}) do
    local lo, hi = math.max(run[1], b.r1), math.min(run[2], b.r2)
    if hi >= lo then
      rows = rows + (hi - lo + 1)
    end
  end
  local cols = 0
  for c = b.c1, math.min(b.c2, b.c1 + MAX_EXCEL_COLS - 1) do
    if self:_col_hidden_in_source(c) then
      cols = cols + 1
    end
  end
  return rows, cols
end

---Show or hide the source's hidden rows and columns (a viewer override, design §7.7).
---@param reveal? boolean default: the opposite of now
function WorkbookView:toggle_reveal_hidden(reveal)
  if reveal == nil then
    reveal = not self:_reveal_hidden()
  end
  self.reveal_hidden_override = reveal
  self:_invalidate_heights()
  self:clamp_cursor()
  self:render()
  self:ensure_viewport_loaded()
end

---Reveal hidden rows and columns when `abs_r`, `abs_c` is in one, so a jump lands where asked.
function WorkbookView:_reveal_for(abs_r, abs_c)
  if not self:_absolute() or self:_reveal_hidden() then
    return
  end
  if self:_row_hidden_in_source(abs_r) or self:_col_hidden_in_source(abs_c) then
    self.reveal_hidden_override = true
    self:_invalidate_heights()
    vim.notify(
      string.format("Specio: showing hidden rows and columns to reach %s%d", M.col_letters(abs_c), abs_r + 1),
      vim.log.levels.INFO
    )
  end
end

---Terminal cells of the sheet's default column (design §7.1).
---@return integer
function WorkbookView:_default_col_cells()
  local lay = self.sheet_layout and self.sheet_layout.layout
  if lay and lay.default_col_width then
    return math.max(1, M.width_to_cells(lay.default_col_width))
  end
  if lay and lay.base_col_width then
    return math.max(1, math.floor(lay.base_col_width + 0.5))
  end
  return 8
end

---Width of an absolute column in source layouts: a viewer override, else the source width
---converted from Excel character units, else the sheet default. Hidden columns are 0 wide.
---@param abs_col integer
---@return integer
function WorkbookView:_source_col_width(abs_col)
  local override = self.col_widths[abs_col]
  if override then
    return override
  end
  local lay = self.sheet_layout and self.sheet_layout.layout
  local spec = lay and find_col_spec(lay.columns or {}, abs_col)
  local reveal = self:_reveal_hidden()
  if spec and spec.hidden and not reveal then
    return 0
  end
  local width = spec and spec.width
  if width == nil or width == vim.NIL then
    return self:_default_col_cells()
  end
  local cells = M.width_to_cells(width)
  if cells == 0 then
    return reveal and self:_default_col_cells() or 0
  end
  return cells
end

---Digits of the row-number gutter in source layouts: enough for every row on screen, padding
---rows past the used range included.
---@return integer
function WorkbookView:_source_gutter_digits()
  local body_h = self:_metrics()
  return math.max(3, #tostring(math.max(self:row_count(), self.row_offset + body_h)))
end

---Load the active sheet's layout, then its pages. Responses for an older sheet are dropped.
function WorkbookView:_load_layout()
  if self.layout_inflight then
    return
  end
  self.layout_inflight = true
  local gen = self.layout_gen
  self.session.client:request("workbook.sheet_layout", {
    session_id = self.session.session_id,
  }, function(err, res)
    self.layout_inflight = false
    if self.session.closed then
      return
    end
    if gen ~= self.layout_gen then
      self:ensure_viewport_loaded()
      return
    end
    if err then
      self.error_message = protocol.format_error(err)
      self:render()
      return
    end
    if res.source_revision ~= self.session.source_revision then
      return
    end
    self.sheet_layout = res
    self:_apply_initial_scroll()
    self:clamp_cursor()
    if self.session.active_view == "workbook" then
      self:render()
    end
    self:ensure_viewport_loaded()
  end)
end

---Open the sheet where its author left it: the view's top-left cell (design §15, Q1), or with
---frozen panes, the first cell of the scrolling pane (`pane@topLeftCell`).
function WorkbookView:_apply_initial_scroll()
  local pane = self.sheet_layout and self.sheet_layout.layout and self.sheet_layout.layout.pane
  if not pane then
    return
  end
  local r, c = pane.origin_row or 0, pane.origin_col or 0
  local fz = self:_freeze()
  if fz then
    r = math.max(fz.r1, pane.scroll_row or 0)
    c = math.max(fz.c1, pane.scroll_col or 0)
    self._last_freeze_rows_end = fz.r1
    self._last_freeze_cols_end = fz.c1
  else
    self._last_freeze_rows_end = nil
    self._last_freeze_cols_end = nil
  end
  self.cursor_rel_row, self.cursor_rel_col = r, c
  self.row_offset, self.col_offset = r, c
end

---Frozen band of the sheet in source layouts (design §7.6): rows `r0`..`r1 - 1` and columns
---`c0`..`c1 - 1` stay on screen. Nil without a freeze, in `semantic` view, or while suspended.
---@return { r0: integer, r1: integer, c0: integer, c1: integer }|nil
function WorkbookView:_freeze()
  if not self:_absolute() or self.freeze_suspended then
    return nil
  end
  local ov = self.freeze_override
  if ov == false then
    return nil
  elseif type(ov) == "table" then
    return ov
  end
  local pane = self.sheet_layout and self.sheet_layout.layout and self.sheet_layout.layout.pane
  if not pane or pane.kind ~= "frozen" then
    return nil
  end
  local fr, fc = tonumber(pane.frozen_rows) or 0, tonumber(pane.frozen_cols) or 0
  if fr <= 0 and fc <= 0 then
    return nil
  end
  local r0, c0 = pane.origin_row or 0, pane.origin_col or 0
  return { r0 = r0, r1 = r0 + fr, c0 = c0, c1 = c0 + fc }
end

---Frozen columns as drawn. On a narrow window they may take at most
---`W - max(12, ceil(0.4 W))` cells; the rest of the band then scrolls with the body.
---@param win_w integer
---@param full_axis? table the whole-width column axis
---@return { tracks: table[], used: integer, cols_end: integer, reduced: boolean }
function WorkbookView:_freeze_cols(win_w, full_axis)
  local fz = self:_freeze()
  local none = { tracks = {}, used = 0, cols_end = fz and fz.c0 or 0, reduced = false }
  if not fz or fz.c1 <= fz.c0 then
    return none
  end
  local base = full_axis or self:_col_axis(win_w, true)
  local W = base.avail
  local limit = W - math.max(12, math.ceil(0.4 * W))
  if limit < 1 then
    none.reduced = true
    return none
  end
  local tracks = axis.visible({ count = fz.c1, size = base.size, gap = 1, avail = limit, min_size = 1 }, fz.c0)
  local used, reduced = -1, false
  for _, t in ipairs(tracks) do
    used = used + t.size + 1
    reduced = reduced or t.size < base.size(t.index)
  end
  local cols_end = tracks[#tracks] and (tracks[#tracks].index + 1) or fz.c0
  for c = cols_end, fz.c1 - 1 do
    if base.size(c) > 0 then
      reduced = true
      break
    end
  end
  if not reduced then
    cols_end = fz.c1
  end
  return { tracks = tracks, used = math.max(0, used), cols_end = cols_end, reduced = reduced }
end

---Lines the frozen rows take. On a short window they may take at most
---`H - max(3, ceil(0.4 H))` lines; rows past that scroll with the body.
---@param body_h integer
---@return { lines: integer, rows_end: integer, reduced: boolean }
function WorkbookView:_freeze_rows(body_h)
  local fz = self:_freeze()
  if not fz or fz.r1 <= fz.r0 then
    return { lines = 0, rows_end = fz and fz.r0 or 0, reduced = false }
  end
  local limit = body_h - math.max(3, math.ceil(0.4 * body_h))
  if limit < 1 then
    return { lines = 0, rows_end = fz.r0, reduced = true }
  end
  local total = 0
  for r = fz.r0, fz.r1 - 1 do
    if total >= limit then
      return { lines = limit, rows_end = r, reduced = true }
    end
    total = total + self:_row_lines(r)
  end
  if total > limit then
    return { lines = limit, rows_end = fz.r1, reduced = true }
  end
  return { lines = total, rows_end = fz.r1, reduced = false }
end

function WorkbookView:reset_for_sheet_change()
  self.freeze_suspended = nil
  self.freeze_override = nil
  self._last_freeze_rows_end = nil
  self._last_freeze_cols_end = nil
  self.reveal_hidden_override = nil
  self.cursor_rel_row = 0
  self.cursor_rel_col = 0
  self.row_offset = 0
  self.col_offset = 0
  self.col_widths = {}
  self.selection = nil
  self:clear_search()
  self:invalidate_cache()
  self.error_message = nil
  self.sheet_layout = nil
  self.styles = {}
  self.has_hborders = false
  self.color_styles = {}
  self.layout_gen = self.layout_gen + 1
end

function WorkbookView:clear_search()
  self.search_query = nil
  self.search_matches = {}
  self.search_match_map = {}
  self.search_total = 0
  self.search_truncated = false
  self.current_match_idx = nil
end

---@return integer body_h, integer win_w, integer header_lines
function WorkbookView:_metrics()
  local cfg = config.get()
  local win = self.session.active_window and self.session:active_window()
    or (self.session.workspace and self.session.workspace.win)
  local win_w, win_h = layout.window_dimensions(win)
  -- Title + (optional formula bar) + top sep + Excel col letters + header sep
  local header_lines = (cfg.workbook.show_formula_bar and 5 or 4)
  -- Footer: sep + sheet tab bar + optional status + optional help
  local footer_lines = 2 + (cfg.ui.show_status and 1 or 0) + (cfg.ui.show_help and 1 or 0)
  local body_h = math.max(1, win_h - header_lines - footer_lines)
  return body_h, win_w, header_lines
end

---@return integer
function WorkbookView:row_count()
  if self:_absolute() then
    return (self.sheet_layout and self.sheet_layout.extent_rows) or 0
  end
  local s = self:active_sheet_summary()
  return (s and not s.is_empty and s.row_count) or 0
end

---@return integer
function WorkbookView:col_count()
  if self:_absolute() then
    return (self.sheet_layout and self.sheet_layout.extent_cols) or 0
  end
  local s = self:active_sheet_summary()
  return (s and not s.is_empty and s.col_count) or 0
end

---@return integer abs_row, integer abs_col
function WorkbookView:current_abs_coords()
  local sr, sc = self:_origin()
  return sr + self.cursor_rel_row, sc + self.cursor_rel_col
end

---@return integer gutter width for original Excel row numbers
function WorkbookView:_row_gutter_width()
  local s = self:active_sheet_summary()
  local max_excel_row = (s and not s.is_empty) and (s.end_row + 1) or 1
  return math.max(4, #tostring(max_excel_row)) + #COL_GAP
end

---@param abs_col integer
---@return integer
function WorkbookView:_col_width(abs_col, suggested)
  local cfg = config.get()
  if self.col_widths[abs_col] then
    return self.col_widths[abs_col]
  end
  local w = suggested or 10
  return math.max(cfg.table.min_column_width, math.min(cfg.table.max_column_width, w))
end

---@param win_w? integer window width, when the caller already has it
---@return specio.grid.Axis the active sheet's columns, indexed relative to its used range
---@param win_w? integer
---@param full? boolean the whole width, ignoring frozen columns
function WorkbookView:_col_axis(win_w, full)
  if not win_w then
    win_w = select(2, self:_metrics())
  end
  if self:_absolute() then
    local compact = self:presentation() == "compact"
    local ax = {
      count = self:col_count(),
      size = function(c)
        local source = self:_source_col_width(c)
        if not compact or source == 0 then
          return source
        end
        local col_dto = self.columns[c + 1]
        return self:_col_width(c, col_dto and col_dto.suggested_width or 10)
      end,
      gap = 1,
      -- Gutter, the boundary left of the first column and the one right of the last.
      avail = math.max(4, win_w - (self:_source_gutter_digits() + 2) - 2),
      min_size = 1,
    }
    if not full then
      -- Scrolling columns share the width with the frozen ones and their separator.
      local fg = self:_freeze_cols(win_w, ax)
      if fg.used > 0 then
        ax.avail = math.max(1, ax.avail - fg.used - 1)
      end
    end
    return ax
  end
  local s = self:active_sheet_summary()
  local start_col = (s and s.start_col) or 0
  return {
    count = self:col_count(),
    size = function(c_rel)
      local col_dto = self.columns[c_rel + 1]
      return self:_col_width(start_col + c_rel, col_dto and col_dto.suggested_width or 10)
    end,
    gap = #COL_GAP,
    avail = math.max(10, win_w - 2 - self:_row_gutter_width()),
    min_size = config.get().table.min_column_width,
  }
end

function WorkbookView:clamp_cursor()
  local body_h, win_w = self:_metrics()
  local fz = self:_freeze()
  if
    fz
    and (
      (fz.r1 > fz.r0 and self.cursor_rel_row < fz.r0)
      or (fz.c1 > fz.c0 and self.cursor_rel_col < fz.c0)
    )
  then
    -- Excel cannot reach cells before a freeze; Specio keeps them reachable by suspending
    -- it, as a viewer override (design §7.6).
    self.freeze_suspended = true
    fz = nil
  end
  if fz then
    self:_clamp_frozen(fz, body_h, win_w)
    return
  end
  self._last_freeze_rows_end = nil
  self._last_freeze_cols_end = nil
  if self:_absolute() then
    -- Rows differ in height and hidden rows take none; the cursor rests on a shown row.
    self.cursor_rel_row = self:_shown_row(self.cursor_rel_row)
    self.cursor_rel_row, self.row_offset = axis.follow_variable(
      self:row_count(),
      self.cursor_rel_row,
      self.row_offset,
      body_h,
      function(r)
        return self:_row_lines(r)
      end,
      function(r)
        return self:_next_shown_row(r, -1) or -1
      end
    )
  else
    self.cursor_rel_row, self.row_offset =
      axis.follow_uniform(self:row_count(), self.cursor_rel_row, self.row_offset, body_h)
  end
  local cols = self:_col_axis(win_w)
  if self:_absolute() then
    -- Hidden columns are zero wide; the cursor rests on the nearest shown one.
    self.cursor_rel_col = axis.nearest_shown(cols, self.cursor_rel_col)
  end
  self.cursor_rel_col, self.col_offset = axis.follow(cols, self.cursor_rel_col, self.col_offset)
end

---`clamp_cursor` with a frozen band: the cursor moves freely, the body scrolls only for
---cursors past the band, and never shows frozen rows or columns a second time.
function WorkbookView:_clamp_frozen(fz, body_h, win_w)
  local rows = self:row_count()
  local band = self:_freeze_rows(body_h)
  local lo_r = band.rows_end
  -- When a smaller window drops rows from the frozen band, pull an unscrolled body back to
  -- meet the new edge so the dropped rows appear right below it instead of vanishing.
  if
    self._last_freeze_rows_end
    and lo_r < self._last_freeze_rows_end
    and self.row_offset == self._last_freeze_rows_end
  then
    self.row_offset = lo_r
  end
  self._last_freeze_rows_end = lo_r
  self.cursor_rel_row = math.max(0, math.min(math.max(0, rows - 1), self.cursor_rel_row))
  self.cursor_rel_row = self:_shown_row(self.cursor_rel_row)
  self.row_offset = math.max(lo_r, self.row_offset)
  if self.cursor_rel_row >= lo_r then
    self.cursor_rel_row, self.row_offset = axis.follow_variable(
      math.max(rows, lo_r + 1),
      self.cursor_rel_row,
      self.row_offset,
      math.max(1, body_h - band.lines),
      function(r)
        return self:_row_lines(r)
      end,
      function(r)
        return self:_next_shown_row(r, -1) or -1
      end
    )
    self.row_offset = math.max(lo_r, self.row_offset)
  end

  local cols = self:_col_axis(win_w)
  self.cursor_rel_col = axis.nearest_shown(cols, self.cursor_rel_col)
  local lo_c = self:_freeze_cols(win_w).cols_end
  if
    self._last_freeze_cols_end
    and lo_c < self._last_freeze_cols_end
    and self.col_offset == self._last_freeze_cols_end
  then
    self.col_offset = lo_c
  end
  self._last_freeze_cols_end = lo_c
  self.col_offset = math.max(lo_c, self.col_offset)
  if self.cursor_rel_col >= lo_c then
    self.cursor_rel_col, self.col_offset = axis.follow(cols, self.cursor_rel_col, self.col_offset)
    self.col_offset = math.max(lo_c, self.col_offset)
  end
end

function WorkbookView:_get_cached_row(rel_row)
  return self.pages:row(rel_row)
end

---Formula bar of the source and compact views (design §7.9). It shows the cell reference,
---then the stored value, or the formula with its stored result, then how the cell displays
---it. It is viewer chrome, and nothing in it is recalculated.
---@param lines string[]
---@param add_mark fun(lnum: integer, s: integer, e: integer, hl: string, prio: integer)
---@param win_w integer
---@param g table glyphs
---@param sheet table|nil sheet metadata
function WorkbookView:_source_formula_bar(lines, add_mark, win_w, g, sheet)
  local unicode = borders.unicode_ok(config.get().ui.icons)
  local abs_r, abs_c = self:current_abs_coords()
  local ref = M.col_letters(abs_c) .. tostring(abs_r + 1)
  local segs = {}
  local function seg(str, hl)
    segs[#segs + 1] = { str, hl }
  end
  local function value(kind, disp)
    if kind == "blank" then
      seg("(blank)", "SpecioTypeNull")
    elseif kind == "empty" then
      seg('""', "SpecioTypeEmpty")
      seg("  (empty string)", "SpecioStatus")
    elseif kind == "invalid" then
      seg(disp, "SpecioTypeInvalid")
      seg("  (error)", "SpecioStatus")
    else
      seg(disp, nil)
    end
  end

  if sheet and sheet.is_empty then
    seg("Sheet is empty", "SpecioStatus")
  elseif self.cursor_rel_row >= self:row_count() or self.cursor_rel_col >= self:col_count() then
    seg("(blank)", "SpecioTypeNull")
  else
    local wc = self:_get_cached_cell(self.cursor_rel_row, self.cursor_rel_col)
    if not wc then
      seg("Loading" .. g.ellipsis, "SpecioLoading")
    else
      local cell = wc.cell or {}
      local kind = cell.kind or "blank"
      local disp = cell.display or ""
      local merge = (wc.merge and wc.merge ~= vim.NIL) and wc.merge or nil
      local formatted = (wc.formatted and wc.formatted ~= vim.NIL) and wc.formatted or nil
      local formula = (wc.formula_preview and wc.formula_preview ~= vim.NIL) and wc.formula_preview or nil
      if merge and not merge.is_anchor then
        local anchor = (merge.anchor_preview and merge.anchor_preview ~= vim.NIL) and merge.anchor_preview or nil
        local arrow = unicode and " → " or " -> "
        seg("in merge " .. merge.range_ref .. arrow .. "anchor " .. merge.anchor_ref .. ": ", "SpecioStatus")
        if anchor then
          seg('"' .. anchor .. '"', nil)
        else
          seg("(blank)", "SpecioTypeNull")
        end
        formatted = nil
      elseif wc.has_formula and formula then
        if formula:sub(1, 1) ~= "=" then
          formula = "=" .. formula
        end
        seg("fx ", "SpecioFormula")
        seg(formula, "SpecioFormula")
        if kind == "blank" then
          seg("  no cached value", "SpecioWarning")
        else
          seg("  cached ", "SpecioStatus")
          value(kind, disp)
        end
      else
        value(kind, disp)
      end
      if formatted and formatted ~= disp and kind ~= "blank" then
        seg("  (shown as ", "SpecioStatus")
        seg(formatted, nil)
        seg(")", "SpecioStatus")
      end
      if merge and merge.is_anchor then
        seg("  merges " .. merge.range_ref, "SpecioStatus")
      end
    end
  end

  local head = " " .. ref .. string.rep(" ", math.max(0, 4 - #ref)) .. " "
  local sep = unicode and "│" or "|"
  local parts = { head, sep, " " }
  local marks = { { 1, 1 + #ref, "SpecioTitle" }, { #head, #head + #sep, "SpecioSeparator" } }
  local pos = #head + #sep + 1
  for _, sg in ipairs(segs) do
    parts[#parts + 1] = sg[1]
    if sg[2] then
      marks[#marks + 1] = { pos, pos + #sg[1], sg[2] }
    end
    pos = pos + #sg[1]
  end
  local line = table.concat(parts)
  if vim.api.nvim_strwidth(line) > win_w - 1 then
    line = text.truncate_display(line, math.max(1, win_w - 1), g.ellipsis)
  end
  local lnum = #lines
  table.insert(lines, line)
  for _, m in ipairs(marks) do
    local e = math.min(m[2], #line)
    if e > m[1] then
      add_mark(lnum, m[1], e, m[3], 115)
    end
  end
end

---Presentation facts for the Inspector (design §7.9): what the source states, effective
---defaults (marked `default`), and viewer overrides (marked `viewer`). Source and compact
---views only.
---@param abs_r integer
---@param abs_c integer
---@return { [1]: string, [2]: string }[]|nil
function WorkbookView:presentation_facts(abs_r, abs_c)
  if not self:_absolute() then
    return nil
  end
  local facts = {}
  local function fact(label, value)
    facts[#facts + 1] = { label, value }
  end
  local row_dto = self:_get_cached_row(abs_r)
  local wc = row_dto and row_dto.cells and row_dto.cells[abs_c + 1]
  local id = wc and tonumber(wc.style_id) or 0
  local st = id ~= 0 and self.styles[id] or nil
  local function get(k)
    local v = st and st[k]
    if v == vim.NIL then
      return nil
    end
    return v
  end

  fact("Style", st and ("id " .. id) or "none (workbook default)")

  local code = get("num_fmt")
  local fmt_id = get("num_fmt_id")
  if code or (fmt_id and fmt_id ~= 0) then
    fact("Number format", (code or "built-in") .. (fmt_id and string.format(" (id %d)", fmt_id) or ""))
    local formatted = wc and wc.formatted ~= vim.NIL and wc.formatted or nil
    if formatted then
      fact("Shown as", formatted)
    end
    local configured = config.get().workbook.locale
    fact("Locale", self:locale() .. ((configured and configured ~= "") and " (workbook.locale)" or " (v:lc_time)"))
  else
    fact("Number format", "General (default)")
  end

  local font = {}
  for _, a in ipairs({ "bold", "italic" }) do
    if get(a) then
      font[#font + 1] = a
    end
  end
  if get("underline") then
    font[#font + 1] = "underline " .. get("underline")
  end
  if get("strike") then
    font[#font + 1] = "strikethrough"
  end
  fact("Font", #font > 0 and table.concat(font, ", ") or "regular (default)")
  if get("font_name") or get("font_size") then
    local name = get("font_name") or "default"
    local size = get("font_size") and string.format(" %g pt", get("font_size")) or ""
    fact("Typeface", name .. size .. " (not shown in a terminal)")
  end
  local fg, bg = get("fg"), get("bg")
  if fg then
    local shown = bg and fg or grid_style.lift(fg, grid_style.terminal_bg())
    fact("Font color", fg .. ((shown and shown:upper() ~= fg:upper()) and (" (shown as " .. shown .. " for contrast)") or ""))
  else
    fact("Font color", "automatic (default)")
  end
  if bg then
    local pattern = get("pattern")
    local note = ""
    if pattern == "pattern" then
      -- The core names the patterns calamine distinguishes; the rest arrive as "pattern".
      note = " (patterned, shown solid)"
    elseif pattern and pattern ~= "solid" then
      note = " (" .. pattern .. " pattern, shown solid)"
    end
    fact("Fill", bg .. note)
  else
    fact("Fill", "none (default)")
  end

  fact("Horizontal", get("halign") or "general (default)")
  fact("Vertical", get("valign") or "bottom (default)")
  fact("Wrap", get("wrap") and "on" or "off (default)")
  if (get("indent") or 0) > 0 then
    fact("Indent", tostring(get("indent")))
  end
  if get("shrink") then
    fact("Shrink to fit", "on (not shown in a terminal)")
  end
  if get("rotation") then
    fact("Rotation", tostring(get("rotation")) .. " (not shown in a terminal)")
  end

  local edges = {}
  for _, side in ipairs({ "top", "bottom", "left", "right" }) do
    local e = get("border_" .. side)
    if e and e ~= vim.NIL then
      local color = (e.color and e.color ~= vim.NIL) and (" " .. e.color) or ""
      edges[#edges + 1] = side .. " " .. e.style .. color
    end
  end
  fact("Borders", #edges > 0 and table.concat(edges, ", ") or "none")
  local diag = get("border_diagonal")
  if diag and diag ~= vim.NIL then
    fact("Diagonal border", diag.style .. " (not shown in a terminal)")
  end

  local lay = self.sheet_layout and self.sheet_layout.layout
  local spec = lay and find_col_spec(lay.columns or {}, abs_c)
  local cells = self:_source_col_width(abs_c)
  local plural = cells == 1 and " cell" or " cells"
  if self.col_widths[abs_c] then
    fact("Column width", cells .. plural .. " (viewer)")
  elseif spec and (spec.hidden or (tonumber(spec.width) or 1) <= 0) then
    local why = spec.hidden and "hidden" or "hidden (width 0)"
    fact("Column width", why .. (self:_reveal_hidden() and string.format(", revealed as %d%s", cells, plural) or ""))
  elseif spec and spec.width ~= nil and spec.width ~= vim.NIL then
    fact("Column width", string.format("%g characters, %d%s", spec.width, cells, plural))
  else
    fact("Column width", string.format("%d%s (default)", cells, plural))
  end

  local lines_n = self:_row_lines(abs_r)
  local lplural = lines_n == 1 and " line" or " lines"
  local ht = row_dto and row_dto.height_pt ~= vim.NIL and row_dto.height_pt or nil
  if row_dto and row_dto.hidden then
    fact("Row height", "hidden")
  elseif ht then
    fact("Row height", string.format("%g pt, %d%s", ht, lines_n, lplural))
  elseif lines_n > 1 then
    fact("Row height", string.format("fits wrapped text, %d%s", lines_n, lplural))
  else
    fact("Row height", "1 line (default)")
  end
  return facts
end

---Source style of a cached cell, or nil (blank, unstyled, padding or not loaded).
---@param row_dto table|nil
---@param r integer
---@param c integer
---@return table|nil
function WorkbookView:_style_at(row_dto, r, c)
  if not row_dto or r < 0 then
    return nil
  end
  -- Called twice per cell per render: use the counts the render fixed, when there is one.
  local rc = self._render_counts
  local rows, cols
  if rc then
    rows, cols = rc[1], rc[2]
  else
    rows, cols = self:row_count(), self:col_count()
  end
  if r >= rows or c >= cols then
    return nil
  end
  local wc = row_dto.cells and row_dto.cells[c + 1]
  local id = wc and tonumber(wc.style_id)
  return (id and id ~= 0) and self.styles[id] or nil
end

---Forget computed row heights and wrapped lines (data, widths or mode changed).
function WorkbookView:_invalidate_heights()
  self._heights = {}
  self._wrap_memo = {}
  self._wrap_memo_size = 0
end

---Wrapped lines of a cell, memoized by text and width.
---@return string[]
function WorkbookView:_wrapped(cell, width, max_lines)
  local src = cell.wrap_text or cell.text
  local key = width .. ":" .. max_lines .. ":" .. src
  local memo = self._wrap_memo or {}
  local hit = memo[key]
  if hit then
    return hit
  end
  if (self._wrap_memo_size or 0) > 4096 then
    memo, self._wrap_memo_size = {}, 0
  end
  hit = grid_wrap.lines(src, width, max_lines)
  memo[key] = hit
  self._wrap_memo = memo
  self._wrap_memo_size = (self._wrap_memo_size or 0) + 1
  return hit
end

---Lines a row occupies in `source` view (design §7.1, §7.4): its source height when the file
---states one, else what its wrapped cells need, capped by `workbook.max_row_lines`. Rows not
---loaded yet count as one line.
---@param r integer absolute row
---@return integer
function WorkbookView:_row_lines(r)
  if not self:_absolute() then
    return 1
  end
  if self:_row_hidden(r) then
    return 0
  end
  local source = self:presentation() == "source"
  local wrapping = self:_wrapping()
  if not source and not wrapping then
    return 1
  end
  local cache = self._heights
  if not cache then
    self:_invalidate_heights()
    cache = self._heights
  end
  local hit = cache[r]
  if hit then
    return hit
  end
  local row = self:_get_cached_row(r)
  if not row then
    return 1
  end
  local cap = config.get().workbook.max_row_lines
  local lines = 1
  local ht = source and row.height_pt ~= vim.NIL and row.height_pt or nil
  if ht then
    local lay = self.sheet_layout and self.sheet_layout.layout
    local default = (lay and lay.default_row_height ~= vim.NIL and lay.default_row_height) or 15
    lines = math.floor(ht / math.max(1, default) + 0.5)
  elseif wrapping then
    for _, wc in ipairs(row.cells or {}) do
      local st = wc.style_id and self.styles[tonumber(wc.style_id)]
      local merged = wc.merge and wc.merge ~= vim.NIL
      -- Excel does not fit row heights to merged cells.
      if st and st.wrap and not merged and wc.text and wc.text ~= vim.NIL then
        local width = self:_source_col_width(wc.abs_col) - (st.indent or 0)
        if width > 0 then
          lines = math.max(lines, #self:_wrapped({ wrap_text = wc.text }, width, cap + 1))
        end
      end
    end
  end
  lines = math.max(1, math.min(cap, lines))
  cache[r] = lines
  return lines
end

function WorkbookView:_get_cached_cell(rel_row, rel_col)
  return self.pages:cell(rel_row, rel_col)
end

---@return boolean true when the column window holding `rel_col` is cached for `rel_row`'s page
function WorkbookView:_is_window_loaded(rel_row, rel_col)
  return self.pages:is_loaded(rel_row, rel_col)
end

---@return integer[] column windows the viewport can show
function WorkbookView:_visible_col_windows()
  local _, win_w = self:_metrics()
  local reach
  if self:presentation() == "source" and self.sheet_layout then
    -- Source widths come with the layout, before any cell: fetch just the columns on screen.
    local tracks = axis.visible(self:_col_axis(win_w), self.col_offset)
    local last = tracks[#tracks]
    reach = math.max(self.cursor_rel_col, last and last.index or self.col_offset)
  else
    -- Content-fit widths need the cells first. Every shown column takes at least one
    -- terminal cell, so `win_w` columns past `col_offset` bound the visible range.
    reach = math.max(self.cursor_rel_col, self.col_offset + win_w)
  end
  local last_col = math.max(0, math.min(self:col_count() - 1, reach))
  local windows, seen = {}, {}
  local function add(w)
    if not seen[w] then
      seen[w] = true
      windows[#windows + 1] = w
    end
  end
  local fz = self:_freeze()
  if fz and fz.c1 > fz.c0 then
    -- Frozen columns stay on screen whatever the scroll position.
    local last_frozen = math.min(fz.c1 - 1, fz.c0 + win_w, math.max(0, self:col_count() - 1))
    for w = self.pages:window_of(fz.c0), self.pages:window_of(math.max(fz.c0, last_frozen)) do
      add(w)
    end
  end
  for w = self.pages:window_of(self.col_offset), self.pages:window_of(last_col) do
    add(w)
  end
  return windows
end

function WorkbookView:ensure_viewport_loaded()
  if self.session.closed or self.session.backend_lost then
    return
  end
  if self.session.is_visible and not self.session:is_visible() then
    return
  end
  if self:_absolute() and not self.sheet_layout then
    self:_load_layout()
    self:render()
    return
  end
  local total = self:row_count()
  if total == 0 then
    self:render()
    return
  end

  local cfg = config.get()
  local body_h = self:_metrics()
  -- Hidden rows take no lines, so the screen can reach past `body_h` rows.
  local span_rows = self:_absolute() and self:_rows_spanning(self.row_offset, body_h) or body_h
  local first_row, last_row =
    axis.overscan_range(total, self.row_offset, span_rows, cfg.table.overscan or 20)
  local src_rev = self.session.source_revision
  local view_rev = self.session.view_revision

  local windows = self:_visible_col_windows()
  local absolute = self:_absolute()
  local function fetch(req, done)
    local params = {
      session_id = self.session.session_id,
      row_limit = req.row_limit,
      col_limit = req.col_limit,
      max_cell_chars = cfg.table.max_cell_chars,
    }
    if absolute then
      -- Source layouts address the sheet from A1, so relative offsets are absolute.
      params.abs_row_offset = req.row_offset
      params.abs_col_offset = req.col_offset
      params.locale = self:locale()
    else
      params.row_offset = req.row_offset
      params.col_offset = req.col_offset
    end
    self.session.client:request("workbook.viewport", params, function(err, res)
      if self.session.closed then
        return
      end
      if err then
        if done(nil) then
          self.error_message = protocol.format_error(err)
          self:render()
        end
        return
      end
      if
        res.session_id ~= self.session.session_id
        or res.source_revision ~= src_rev
        or res.view_revision ~= view_rev
      then
        done(nil)
        return
      end
      local vp = res.viewport
      if absolute then
        vp.row_offset = vp.abs_row_offset or vp.row_offset
        vp.col_offset = vp.abs_col_offset or vp.col_offset
      end
      if not done(vp) then
        return
      end
      for j, col in ipairs(vp.columns or {}) do
        self.columns[(vp.col_offset or 0) + j] = col
      end
      if type(vp.styles) == "table" then
        for id, style in pairs(vp.styles) do
          self.styles[tonumber(id)] = style
          local top, bottom = style.border_top, style.border_bottom
          if (top and top ~= vim.NIL) or (bottom and bottom ~= vim.NIL) then
            -- Rows are scanned for horizontal borders only once a style has one.
            self.has_hborders = true
          end
        end
      end
      -- New rows and styles can change row heights.
      self:_invalidate_heights()
      self.error_message = nil
      self.session.stale = res.stale == true
      if self.session.active_view == "workbook" then
        self:render()
      end
    end)
  end
  local fz = self:_freeze()
  if fz and fz.r1 > fz.r0 then
    -- Frozen rows stay on screen whatever the scroll position: load and pin their pages.
    local last_frozen = math.min(fz.r1 - 1, fz.r0 + body_h, total - 1)
    self.pages:pin(fz.r0, last_frozen)
    if last_frozen >= fz.r0 then
      self.pages:ensure(fz.r0, last_frozen, windows, self:col_count(), fetch)
    end
  else
    self.pages:pin(nil, nil)
  end
  self.pages:ensure(first_row, last_row, windows, self:col_count(), fetch)
end

function WorkbookView:selection_bounds_rel()
  if not self.selection then
    return nil
  end
  return {
    r1 = math.min(self.selection.anchor_row, self.cursor_rel_row),
    r2 = math.max(self.selection.anchor_row, self.cursor_rel_row),
    c1 = math.min(self.selection.anchor_col, self.cursor_rel_col),
    c2 = math.max(self.selection.anchor_col, self.cursor_rel_col),
  }
end

function WorkbookView:selection_bounds_abs()
  local sr, sc = self:_origin()
  local sel = self:selection_bounds_rel()
  if not sel then
    return nil
  end
  return {
    r1 = sr + sel.r1,
    r2 = sr + sel.r2,
    c1 = sc + sel.c1,
    c2 = sc + sel.c2,
  }
end

-- === Rendering ===

function WorkbookView:render()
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
  local sheet = self:active_sheet_summary()
  local wb_meta = self.session.workbook_meta or { sheets = {}, active_sheet_index = 0 }

  local lines = {}
  local marks = {}
  local function add_mark(line_idx, s, e, hl, prio)
    if e > s then
      table.insert(marks, { line = line_idx, s = s, e = e, hl = hl, prio = prio or 100 })
    end
  end

  -- Line 0: Title Bar
  local left_title = " Specio / " .. (self.session.name or "Workbook")
  local right_parts = {}
  if self.session.stale then
    table.insert(right_parts, g.stale)
  end
  if self.loading_message then
    table.insert(right_parts, self.loading_message)
  end
  table.insert(right_parts, "WORKBOOK")
  local right_badge = table.concat(right_parts, "  ") .. " "

  local lw = vim.api.nvim_strwidth(left_title)
  local rw = vim.api.nvim_strwidth(right_badge)
  if lw + rw + 2 > win_w then
    left_title = text.truncate_display(left_title, math.max(10, win_w - rw - 2), g.ellipsis)
    lw = vim.api.nvim_strwidth(left_title)
  end
  local title_gap = string.rep(" ", math.max(1, win_w - lw - rw))
  local title_line = left_title .. title_gap .. right_badge
  table.insert(lines, title_line)
  add_mark(0, 0, #left_title, "SpecioTitle", 110)
  add_mark(0, #title_line - #"WORKBOOK ", #title_line, "SpecioBadge", 120)

  -- Optional Formula Bar (Line 1)
  if cfg.workbook.show_formula_bar and self:_absolute() then
    self:_source_formula_bar(lines, add_mark, win_w, g, sheet)
  elseif cfg.workbook.show_formula_bar then
    local abs_r, abs_c = self:current_abs_coords()
    local ref = M.col_letters(abs_c) .. tostring(abs_r + 1)
    local cur_cell_dto = self:_get_cached_cell(self.cursor_rel_row, self.cursor_rel_col)
    local fb_line
    local fb_idx = #lines

    if sheet and sheet.is_empty then
      fb_line = " Sheet is empty"
      table.insert(lines, fb_line)
      add_mark(fb_idx, 0, #fb_line, "SpecioStatus", 110)
    elseif cur_cell_dto then
      local kind = cur_cell_dto.cell and cur_cell_dto.cell.kind or "blank"
      local disp = cur_cell_dto.cell and cur_cell_dto.cell.display or ""
      local merge = (cur_cell_dto.merge and cur_cell_dto.merge ~= vim.NIL) and cur_cell_dto.merge or nil
      local merge_tag = ""
      if merge then
        if merge.is_anchor then
          merge_tag = string.format(" [merged %s]", merge.range_ref)
        else
          merge_tag = string.format(" [merged -> %s in %s]", merge.anchor_ref, merge.range_ref)
        end
      end
      local prefix = string.format(" Cell: %s (%s)%s  ", ref, kind, merge_tag)
      local rest, rest_hl
      local max_rest = math.max(10, win_w - vim.api.nvim_strwidth(prefix) - 1)
      if cur_cell_dto.has_formula and cur_cell_dto.formula_preview then
        local fx_str = "fx: " .. cur_cell_dto.formula_preview
        local cached_str = kind ~= "blank" and ("  [cached: " .. disp .. "]") or "  [no cached value]"
        local combined = text.truncate_display(fx_str .. cached_str, max_rest, g.ellipsis)
        fb_line = prefix .. combined
        table.insert(lines, fb_line)
        add_mark(fb_idx, 1, 7 + #ref, "SpecioTitle", 115)
        add_mark(fb_idx, 7 + #ref, #prefix, "SpecioStatus", 110)
        local fx_end = math.min(#fb_line, #prefix + #fx_str)
        add_mark(fb_idx, #prefix, fx_end, "SpecioFormula", 115)
        if fx_end < #fb_line then
          local val_hl = kind == "invalid" and "SpecioTypeInvalid" or "SpecioStatus"
          add_mark(fb_idx, fx_end, #fb_line, val_hl, 115)
        end
      elseif merge and not merge.is_anchor then
        local anchor_val = (merge.anchor_preview and merge.anchor_preview ~= vim.NIL) and merge.anchor_preview
          or "(blank anchor)"
        rest = text.truncate_display(anchor_val, max_rest, g.ellipsis)
        fb_line = prefix .. rest
        table.insert(lines, fb_line)
        add_mark(fb_idx, 1, 7 + #ref, "SpecioTitle", 115)
        add_mark(fb_idx, 7 + #ref, #prefix, "SpecioStatus", 110)
        add_mark(fb_idx, #prefix, #fb_line, "SpecioTypeNull", 115)
      else
        if kind == "blank" then
          rest = "(blank)"
          rest_hl = "SpecioTypeNull"
        elseif kind == "empty" then
          rest = '""'
          rest_hl = "SpecioTypeEmpty"
        else
          rest = disp
          rest_hl = highlights.for_value(kind, disp)
        end
        rest = text.truncate_display(rest, max_rest, g.ellipsis)
        fb_line = prefix .. rest
        table.insert(lines, fb_line)
        add_mark(fb_idx, 1, 7 + #ref, "SpecioTitle", 115)
        add_mark(fb_idx, 7 + #ref, #prefix, "SpecioStatus", 110)
        add_mark(fb_idx, #prefix, #fb_line, rest_hl, 115)
      end
    else
      fb_line = string.format(" Cell: %s", ref)
      table.insert(lines, fb_line)
      add_mark(fb_idx, 1, #fb_line, "SpecioTitle", 115)
    end
  end

  -- Top separator
  table.insert(lines, rule)
  add_mark(#lines - 1, 0, #rule, "SpecioSeparator", 100)

  local total_rows, active_byte_col, cursor_target_line = 0, 1, nil
  if self:_absolute() then
    total_rows, active_byte_col, cursor_target_line =
      self:_render_source_grid(lines, add_mark, cfg, g, body_h, win_w, rule)
  else
    if self.session.windows then
      for _, w in ipairs(self.session:windows()) do
        layout.restore_window_hl_ns(w)
      end
    end
    -- Compute visible Excel columns starting from `col_offset`
    local total_cols = self:col_count()
    local start_col = (sheet and sheet.start_col) or 0
    local row_gutter_digits = math.max(4, #tostring((sheet and not sheet.is_empty) and (sheet.end_row + 1) or 1))

    local shown_cols = {}
    for _, track in ipairs(axis.visible(self:_col_axis(win_w), self.col_offset)) do
      local abs_col = start_col + track.index
      table.insert(shown_cols, {
        rel_col = track.index,
        abs_col = abs_col,
        letters = M.col_letters(abs_col),
        width = track.size,
      })
    end

    -- Frozen Excel column header line (TRUE column letters: A, B, C... or C, D, E...)
    local hdr_parts = { " " }
    local hdr_idx = #lines
    local bpos = 1
    local corner = string.rep(" ", row_gutter_digits)
    table.insert(hdr_parts, corner)
    bpos = bpos + #corner
    table.insert(hdr_parts, COL_GAP)
    bpos = bpos + #COL_GAP

    for idx, col in ipairs(shown_cols) do
      if idx > 1 then
        table.insert(hdr_parts, COL_GAP)
        bpos = bpos + #COL_GAP
      end
      local fitted = text.fit_cell(col.letters, col.width, "center", g.ellipsis, false)
      table.insert(hdr_parts, fitted)
      local hl = (col.rel_col == self.cursor_rel_col) and "SpecioHeaderActive" or "SpecioHeader"
      add_mark(hdr_idx, bpos, bpos + #fitted, hl, 115)
      bpos = bpos + #fitted
    end
    if #shown_cols > 0 and shown_cols[#shown_cols].rel_col < total_cols - 1 then
      local ind = " " .. g.more_right
      table.insert(hdr_parts, ind)
      add_mark(hdr_idx, bpos, bpos + #ind, "SpecioStatus", 110)
    end
    table.insert(lines, table.concat(hdr_parts))

    -- Header bottom separator
    table.insert(lines, rule)
    add_mark(#lines - 1, 0, #rule, "SpecioSeparator", 100)

    -- Body rows (TRUE 1-based Excel row numbers + values)
    total_rows = self:row_count()
    local sel = self:selection_bounds_rel()

    if self.error_message then
      table.insert(lines, " Error: " .. self.error_message)
      add_mark(#lines - 1, 0, #lines[#lines], "SpecioError", 130)
      for _ = 2, body_h do
        table.insert(lines, "")
      end
    elseif total_rows == 0 then
      table.insert(lines, " (Worksheet is empty)")
      add_mark(#lines - 1, 0, #lines[#lines], "SpecioStatus", 110)
      for _ = 2, body_h do
        table.insert(lines, "")
      end
    else
      local start_row = (sheet and sheet.start_row) or 0
      for i = 0, body_h - 1 do
        local rel_row = self.row_offset + i
        local lnum = #lines
        if rel_row >= total_rows then
          table.insert(lines, "")
        else
          local abs_row = start_row + rel_row
          local excel_row = abs_row + 1
          local row_dto = self:_get_cached_row(rel_row)
          local is_active_row = (rel_row == self.cursor_rel_row)

          local rparts = { " " }
          local rbpos = 1
          local num_str = text.fit_cell(tostring(excel_row), row_gutter_digits, "right", g.ellipsis, false)
          table.insert(rparts, num_str)
          add_mark(lnum, rbpos, rbpos + #num_str, "SpecioRowNumber", 105)
          rbpos = rbpos + #num_str
          table.insert(rparts, COL_GAP)
          rbpos = rbpos + #COL_GAP

          if not row_dto then
            local load_s = "Loading rows..."
            table.insert(rparts, load_s)
            add_mark(lnum, rbpos, rbpos + #load_s, "SpecioLoading", 110)
            table.insert(lines, table.concat(rparts))
          else
            for idx, col in ipairs(shown_cols) do
              if idx > 1 then
                table.insert(rparts, COL_GAP)
                rbpos = rbpos + #COL_GAP
              end

              local wc = row_dto.cells and row_dto.cells[col.rel_col + 1]
              local cell = wc and wc.cell or { kind = "blank", display = "", truncated = false }
              local kind = cell.kind or "blank"
              local has_formula = wc and wc.has_formula == true
              local merge = (wc and wc.merge and wc.merge ~= vim.NIL) and wc.merge or nil
              local disp = cell.display or ""
              local hl_group = highlights.for_value(kind, disp)
              local window_pending = wc == nil and not self:_is_window_loaded(rel_row, col.rel_col)

              if window_pending then
                -- This column window has not arrived yet: never present unknown cells as blank.
                disp = g.ellipsis
                hl_group = "SpecioLoading"
              elseif kind == "blank" and has_formula and wc.formula_preview then
                -- Uncached formula cell: display formula clearly in SpecioFormula!
                disp = wc.formula_preview
                hl_group = "SpecioFormula"
              elseif kind == "blank" and merge and not merge.is_anchor then
                -- Covered secondary merged cell: render subtle directional continuation glyph
                if merge.role == "horizontal" then
                  disp = g.merge_h
                elseif merge.role == "vertical" then
                  disp = g.merge_v
                else
                  disp = g.merge_in
                end
                hl_group = "SpecioTypeEmpty"
              elseif kind == "empty" then
                disp = g.empty
              elseif kind == "blank" then
                disp = ""
              end

              local align = (kind == "integer" or kind == "float") and "right" or "left"
              local fitted, was_trunc = text.fit_cell(disp, col.width, align, g.ellipsis, cell.truncated)
              local cstart = rbpos
              local cend = rbpos + #fitted
              table.insert(rparts, fitted)

              local is_active_cell = is_active_row and (col.rel_col == self.cursor_rel_col)
              if is_active_cell then
                active_byte_col = cstart
              end

              local mkey = string.format("%d:%d", abs_row, col.abs_col)
              local match_idx = self.search_match_map[mkey]
              local in_sel = sel
                and rel_row >= sel.r1
                and rel_row <= sel.r2
                and col.rel_col >= sel.c1
                and col.rel_col <= sel.c2

              add_mark(lnum, cstart, cend, hl_group, 110)
              if was_trunc and #fitted >= #g.ellipsis then
                add_mark(lnum, cend - #g.ellipsis, cend, "SpecioTruncated", 115)
              end
              if match_idx then
                local mhl = (match_idx == self.current_match_idx) and "SpecioMatchCurrent" or "SpecioMatch"
                add_mark(lnum, cstart, cend, mhl, 130)
              end
              if in_sel then
                add_mark(lnum, cstart, cend, "SpecioSelection", 140)
              end
              if is_active_cell then
                add_mark(lnum, cstart, cend, "SpecioCellActive", 150)
              end

              rbpos = cend
            end

            local full_line = table.concat(rparts)
            table.insert(lines, full_line)
            if is_active_row then
              add_mark(lnum, 0, #full_line, "SpecioRowActive", 90)
            end
          end
        end
      end
    end

  end

  -- Footer: separator + worksheet tab bar + status + hints
  table.insert(lines, rule)
  add_mark(#lines - 1, 0, #rule, "SpecioSeparator", 100)

  -- Worksheet tab bar
  local tab_line, tab_marks = M.tab_bar(wb_meta, win_w, g)
  for _, m in ipairs(tab_marks) do
    add_mark(#lines, m[1], m[2], m[3], 115)
  end
  table.insert(lines, tab_line)

  if cfg.ui.show_status then
    local abs_r, abs_c = self:current_abs_coords()
    local cur_ref = M.col_letters(abs_c) .. tostring(abs_r + 1)
    local sparts = {
      string.format(
        "Sheet %d/%d (%s)",
        (wb_meta.active_sheet_index or 0) + 1,
        #(wb_meta.sheets or {}),
        (sheet and sheet.range_ref) or "(empty)"
      ),
      "Cell " .. cur_ref,
    }
    if sheet and (sheet.formula_count or 0) > 0 then
      table.insert(sparts, string.format("%s formulas", text.format_int(sheet.formula_count)))
    end
    if sheet and (sheet.merged_count or 0) > 0 then
      table.insert(sparts, string.format("%s merged", text.format_int(sheet.merged_count)))
    end
    local abs_sel = self:selection_bounds_abs()
    if abs_sel then
      local sel_txt = string.format(
        "Sel %s:%s",
        M.col_letters(abs_sel.c1) .. tostring(abs_sel.r1 + 1),
        M.col_letters(abs_sel.c2) .. tostring(abs_sel.r2 + 1)
      )
      -- Copy and export take the whole rectangle, hidden cells included: say so.
      local hr, hc = self:_hidden_in(abs_sel)
      if hr > 0 then
        sel_txt = sel_txt .. string.format(" · %d hidden row%s", hr, hr == 1 and "" or "s")
      end
      if hc > 0 then
        sel_txt = sel_txt .. string.format(" · %d hidden column%s", hc, hc == 1 and "" or "s")
      end
      table.insert(sparts, sel_txt)
    end
    if self:_absolute() and self.reveal_hidden_override == true then
      table.insert(sparts, "hidden cells shown")
    end
    if self.search_query then
      table.insert(
        sparts,
        string.format(
          "Match %d/%d%s",
          self.current_match_idx or 0,
          self.search_total,
          self.search_truncated and "+" or ""
        )
      )
    end
    local mode = self:presentation()
    local labels = { source = "Source view", compact = "Compact view" }
    if self._freeze_note and self:_absolute() then
      table.insert(sparts, self._freeze_note)
    end
    table.insert(sparts, labels[mode] or "Spreadsheet mode")
    local sline = " " .. table.concat(sparts, g.sep)
    table.insert(lines, sline)
    add_mark(#lines - 1, 0, #sline, "SpecioStatus", 110)
  end

  if cfg.ui.show_help then
    local hints = {
      { "]s/[s", "Sheet" },
      { "go", "Cell" },
      { "Enter", "Inspect" },
      { "d", "Dataset" },
      { "/", "Search" },
      { "v", "Select" },
      { "y", "Copy" },
      { "e", "Export" },
      { "?", "Help" },
    }
    local hparts = { " " }
    local hidx = #lines
    local hbpos = 1
    for idx, item in ipairs(hints) do
      if idx > 1 then
        table.insert(hparts, "  ")
        hbpos = hbpos + 2
      end
      local k = item[1]
      local d = " " .. item[2]
      table.insert(hparts, k)
      add_mark(hidx, hbpos, hbpos + #k, "SpecioHintKey", 110)
      hbpos = hbpos + #k
      table.insert(hparts, d)
      add_mark(hidx, hbpos, hbpos + #d, "SpecioHintDesc", 110)
      hbpos = hbpos + #d
    end
    table.insert(lines, table.concat(hparts))
  end

  -- Clear the old marks first: replacing lines under thousands of marks moves each one.
  vim.api.nvim_buf_clear_namespace(ws.buf, NS, 0, -1)
  vim.bo[ws.buf].modifiable = true
  vim.api.nvim_buf_set_lines(ws.buf, 0, -1, false, lines)
  vim.bo[ws.buf].modifiable = false

  for _, m in ipairs(marks) do
    pcall(vim.api.nvim_buf_set_extmark, ws.buf, NS, m.line, m.s, {
      end_col = m.e,
      hl_group = m.hl,
      priority = m.prio,
    })
  end

  if total_rows > 0 then
    local target_line = cursor_target_line
      or math.min(#lines, header_lines + (self.cursor_rel_row - self.row_offset) + 1)
    local line_len = #(lines[target_line] or "")
    local target_col = math.max(0, math.min(math.max(0, line_len - 1), active_byte_col))
    if self.session.sync_cursor_in_windows then
      self.session:sync_cursor_in_windows(target_line, target_col)
    elseif ws.win and vim.api.nvim_win_is_valid(ws.win) then
      layout.set_cursor_locked(ws.win, target_line, target_col, ws.buf)
    end
  end
end

---Cell view for the compositor from a cached row (source layouts).
---@param row_dto table
---@param r integer relative (= absolute) row
---@param c integer absolute column
---@return specio.grid.CellView|nil nil while the column window is loading
local PADDING_CELL = { text = "", kind = "blank", blank = true }

function WorkbookView:_cell_view(row_dto, r, c)
  local rc = self._render_counts
  local rows, cols
  if rc then
    rows, cols = rc[1], rc[2]
  else
    rows, cols = self:row_count(), self:col_count()
  end
  if r >= rows or c >= cols then
    -- Past the used range: the sheet holds nothing there.
    return PADDING_CELL
  end
  local wc = row_dto.cells and row_dto.cells[c + 1]
  if wc == nil then
    if not self:_is_window_loaded(r, c) then
      return nil
    end
    return { text = "", kind = "blank", blank = true }
  end
  local cell = wc.cell or {}
  local kind = cell.kind or "blank"
  local style_id = tonumber(wc.style_id) or 0
  local merge = (wc.merge and wc.merge ~= vim.NIL) and wc.merge or nil
  local style = style_id ~= 0 and self.styles[style_id] or nil
  local formatted = wc.formatted ~= vim.NIL and wc.formatted or nil
  local fmt_color = wc.formatted_color ~= vim.NIL and wc.formatted_color or nil
  if fmt_color then
    local key = style_id .. ":" .. fmt_color
    local colored = self.color_styles[key]
    if not colored then
      colored = vim.tbl_extend("force", style or {}, { fg = fmt_color })
      self.color_styles[key] = colored
    end
    style = colored
  end
  local has_format = style ~= nil and (style.num_fmt_id ~= nil or style.num_fmt ~= nil)
  if (kind == "date" or kind == "date_time") and not has_format then
    -- An ISO-looking string with no date format is text in the source.
    kind = "string"
  end
  local numeric = kind == "integer" or kind == "float" or kind == "date" or kind == "date_time"
  local view = {
    kind = kind,
    text = formatted or cell.display or "",
    style = style,
    truncated = formatted == nil and cell.truncated == true,
    numeric = numeric,
    -- General numbers adapt to the column width (design §7.3).
    general = numeric and formatted == nil and not has_format and (kind == "integer" or kind == "float"),
    -- Newlines kept, for wrap-enabled cells (B4).
    wrap_text = wc.text ~= vim.NIL and wc.text or nil,
  }
  if view.general and self._render_decimal == "," then
    view.text = view.text:gsub("%.", ",")
  end
  if kind == "blank" then
    view.text = ""
    if wc.has_formula and wc.formula_preview and wc.formula_preview ~= vim.NIL then
      -- No cached value: show the expression as a viewer annotation, never as a result.
      view.text = wc.formula_preview
      view.hl = "SpecioFormula"
    else
      view.blank = merge == nil
    end
  elseif kind == "empty" then
    view.text = ""
  end
  if merge then
    view.merged = true
    view.blank = nil
  end
  if merge and not merge.is_anchor then
    view.text = ""
    view.hl = nil
  end
  return view
end

local MERGE_EXACT_COLS = 1024
local MERGE_EXACT_ROWS = 256

---Bounds of a merged range reference (`"A1:D3"`), 0-based and memoized.
---@param ref string
---@return { r1: integer, c1: integer, r2: integer, c2: integer }|nil
function WorkbookView:_merge_bounds(ref)
  local memo = self._bounds_memo
  if not memo or (self._bounds_memo_size or 0) > 4096 then
    memo = {}
    self._bounds_memo, self._bounds_memo_size = memo, 0
  end
  local hit = memo[ref]
  if hit ~= nil then
    return hit or nil
  end
  local a, b = (ref or ""):match("^([^:]+):([^:]+)$")
  local r1, c1 = M.parse_cell_ref(a or "")
  local r2, c2 = M.parse_cell_ref(b or "")
  if r1 and c1 and r2 and c2 then
    hit = {
      r1 = math.min(r1, r2),
      c1 = math.min(c1, c2),
      r2 = math.max(r1, r2),
      c2 = math.max(c1, c2),
    }
  else
    hit = false
  end
  memo[ref] = hit
  self._bounds_memo_size = self._bounds_memo_size + 1
  return hit or nil
end

---Merged range of a cached cell, as bounds, or nil.
function WorkbookView:_merge_at(row_dto, c)
  local wc = row_dto and row_dto.cells and row_dto.cells[c + 1]
  local merge = wc and wc.merge
  if not merge or merge == vim.NIL then
    return nil
  end
  return self:_merge_bounds(merge.range_ref), merge
end

---Layout of a merged region for one render (design §7.5): the anchor's text laid out over
---the region's whole width and height, so any visible part of it shows its own slice.
---@param merge table MergeCellInfo of any cell in the region
---@param size fun(c: integer): integer column widths as drawn
---@return table|nil
function WorkbookView:_merge_layout(merge, size)
  local memo = self._merge_memo
  local hit = memo[merge.range_ref]
  if hit ~= nil then
    return hit or nil
  end
  local b = self:_merge_bounds(merge.range_ref)
  if not b then
    memo[merge.range_ref] = false
    return nil
  end
  -- Columns: offset of each from the region's left edge. Past MERGE_EXACT_COLS columns the
  -- rest count at the default width, which only matters for text that long.
  local xs, x, shown = {}, 0, false
  local last_exact = math.min(b.c2, b.c1 + MERGE_EXACT_COLS - 1)
  for c = b.c1, last_exact do
    local w = size(c)
    if w > 0 then
      x = x + (shown and 1 or 0)
      shown = true
    end
    xs[c] = x
    x = x + w
  end
  local step = self:_default_col_cells() + 1
  local width = x + (b.c2 - last_exact) * step
  local function x_of(c)
    return xs[c] or (x + 1 + (c - last_exact - 1) * step)
  end
  -- Rows: first line of each row in the region. Past MERGE_EXACT_ROWS rows count one line.
  local ys, y = {}, 0
  local source = self:presentation() == "source"
  local last_exact_r = math.min(b.r2, b.r1 + MERGE_EXACT_ROWS - 1)
  for r = b.r1, last_exact_r do
    ys[r] = y
    y = y + (source and self:_row_lines(r) or 1)
  end
  local height = y + (b.r2 - last_exact_r)
  local function y_of(r)
    return ys[r] or (y + (r - last_exact_r - 1))
  end

  -- The anchor's text and style: from its cached cell, else the preview every cell carries.
  local anchor_row = self:_get_cached_row(b.r1)
  local view = anchor_row and self:_cell_view(anchor_row, b.r1, b.c1) or nil
  if not view or view == PADDING_CELL then
    local preview = (merge.anchor_preview and merge.anchor_preview ~= vim.NIL) and merge.anchor_preview or ""
    view = { kind = "string", text = preview }
  end
  local st = view.style
  local indent = (st and st.indent) or 0
  local lines
  if st and st.wrap and view.kind == "string" and view.text ~= "" then
    lines = self:_wrapped(view, math.max(1, width - indent), height + 1)
  else
    lines = { view.text or "" }
  end
  local n = math.min(#lines, height)
  local v = st and st.valign
  local first
  if v == "top" or v == "justify" or v == "distributed" then
    first = 0
  elseif v == "center" then
    first = math.floor((height - n) / 2)
  else
    first = height - n -- Excel's default is bottom
  end
  local align = compose.align_of(view)
  local full = {}
  local function line_text(k)
    local hit_line = full[k]
    if hit_line then
      return hit_line
    end
    local t = lines[k] or ""
    local tw = t:find("[\128-\255]") and vim.api.nvim_strwidth(t) or #t
    local lead
    if align == "right" then
      lead = width - tw - indent
    elseif align == "center" then
      lead = math.floor((width - tw) / 2)
    else
      lead = indent
    end
    if lead < 0 then
      -- Too wide for the region: clip on the side the alignment grows towards.
      t = compose.slice_display(t, -lead, tw + lead)
      lead = 0
    end
    hit_line = string.rep(" ", lead) .. t
    full[k] = hit_line
    return hit_line
  end
  local empty = function(_, w)
    return string.rep(" ", w)
  end
  hit = {
    bounds = b,
    style = st,
    hl = view.hl,
    x_of = x_of,
    slice_for = function(r, line)
      local k = y_of(r) + line - first + 1
      if k < 1 or k > n then
        return empty
      end
      local str = line_text(k)
      return function(x0, w)
        return compose.slice_display(str, x0, w)
      end
    end,
  }
  memo[merge.range_ref] = hit
  return hit
end

---Header and body of the grid in source layouts (`source`, `compact`).
---@return integer total_rows, integer active_byte_col, integer|nil cursor_line 1-based
function WorkbookView:_render_source_grid(lines, add_mark, cfg, g, body_h, win_w, rule)
  local lay = self.sheet_layout
  local digits = self:_source_gutter_digits()
  local unicode = borders.unicode_ok(cfg.ui.icons)
  local abs_r, abs_c = self:current_abs_coords()

  local cols = {}
  local frozen_n = 0
  local fz = lay and self:_freeze() or nil
  local fcols = fz and self:_freeze_cols(win_w) or nil
  local sep_glyph = unicode and "┃" or "|"
  if lay then
    for _, t in ipairs(fcols and fcols.tracks or {}) do
      cols[#cols + 1] = { index = t.index, size = t.size }
    end
    frozen_n = #cols
    local col_axis = self:_col_axis(win_w)
    local used = -1
    for _, track in ipairs(axis.visible(col_axis, self.col_offset)) do
      if track.size > 0 then
        cols[#cols + 1] = { index = track.index, size = track.size }
        used = used + track.size + 1
      end
    end
    -- Like a spreadsheet, the grid goes on past the used range to the window edge. Those
    -- columns hold nothing and the cursor stays inside the used range.
    local nxt = cols[#cols] and (cols[#cols].index + 1) or math.max(self.col_offset, col_axis.count)
    while nxt < MAX_EXCEL_COLS and nxt >= col_axis.count do
      local w = self:_source_col_width(nxt)
      if w > 0 then
        if used + 1 + w > col_axis.avail then
          break
        end
        cols[#cols + 1] = { index = nxt, size = w }
        used = used + 1 + w
      end
      nxt = nxt + 1
    end
  end

  local has_left_scroll = false
  if lay then
    local full_axis = self:_col_axis(win_w, true)
    local scroll_lo = fcols and fcols.cols_end or 0
    for c = self.col_offset - 1, scroll_lo, -1 do
      if full_axis.size(c) > 0 then
        has_left_scroll = true
        break
      end
    end
  end

  local hdr, hmarks = compose.header(cols, string.rep(" ", digits + 2), M.col_letters, abs_c, {
    chrome_after = frozen_n > 0 and frozen_n or nil,
    chrome_glyph = sep_glyph,
    more_left = has_left_scroll and (unicode and g.more_left or "<") or nil,
  })
  local last = cols[#cols]
  if last and last.index < self:col_count() - 1 and vim.api.nvim_strwidth(hdr) + 2 <= win_w then
    local more = " " .. (unicode and g.more_right or ">")
    add_mark(#lines, #hdr, #hdr + #more, "SpecioStatus", 110)
    hdr = hdr .. more
  end
  if lay and self:_reveal_hidden() then
    for i, col in ipairs(cols) do
      if hmarks[i] and col.index ~= abs_c and self:_col_hidden_in_source(col.index) then
        hmarks[i].hl = "SpecioHidden" -- hidden in the source, shown on request
      end
    end
  end
  local hdr_idx = #lines
  table.insert(lines, hdr)
  for _, m in ipairs(hmarks) do
    add_mark(hdr_idx, m.s, m.e, m.hl, m.prio)
  end
  if lay and self.has_hborders and self:row_count() > 0 then
    -- A top border on the first visible row underlines the column letters above it.
    local band_rows = fz and self:_freeze_rows(body_h) or nil
    local r0 = (band_rows and band_rows.lines > 0) and fz.r0 or self.row_offset
    local first = self:_get_cached_row(r0)
    local above = r0 > 0 and self:_get_cached_row(r0 - 1) or nil
    local runs = borders.horizontal_runs(#cols, function(i)
      return self:_style_at(above, r0 - 1, cols[i].index)
    end, function(i)
      return self:_style_at(first, r0, cols[i].index)
    end, function(i)
      return hmarks[i]
    end)
    for _, run in ipairs(runs) do
      add_mark(hdr_idx, run.s, run.e, grid_style.underline_group(run.edge), 109)
    end
  end
  table.insert(lines, rule)
  add_mark(#lines - 1, 0, #rule, "SpecioSeparator", 100)

  local function fill_message(msg, hl)
    table.insert(lines, msg)
    add_mark(#lines - 1, 0, #msg, hl, 110)
    for _ = 2, body_h do
      table.insert(lines, "")
    end
  end
  if self.error_message then
    fill_message(" Error: " .. self.error_message, "SpecioError")
    return 0, 1, nil
  end
  if not lay then
    fill_message(" Loading sheet layout...", "SpecioLoading")
    return 0, 1, nil
  end

  local total_rows = self:row_count()
  self._render_counts = { total_rows, self:col_count() }
  self._render_decimal = self:_decimal_mark()
  local sel = self:selection_bounds_rel()
  local mode = self:presentation()
  local gridlines = self:_gridlines()
  if not self.style_acquired then
    self.style_acquired = true
    grid_style.acquire()
  end
  grid_style.attach(self.session.workspace.buf)
  local active_byte_col, cursor_line = 1, nil

  local function border_hl(border)
    return grid_style.border_group(border and border.color) or "SpecioGridBorder"
  end
  self._merge_memo = {}
  local size_fn = self:_col_axis(win_w, true).size
  -- The merged region holding the cursor is highlighted whole.
  local cur_row = self:_get_cached_row(self.cursor_rel_row)
  local cur_mb = cur_row and self:_merge_at(cur_row, self.cursor_rel_col) or nil
  local function in_cur_merge(r, c)
    return cur_mb ~= nil and r >= cur_mb.r1 and r <= cur_mb.r2 and c >= cur_mb.c1 and c <= cur_mb.c2
  end
  local padding_row = { cells = {} }
  local padding_cache -- composed padding row without its gutter, shared by all padding rows
  local wrapping = self:_wrapping()
  -- Draw row `r` in at most `room` lines; returns the lines used.
  local revealing = self:_reveal_hidden()
  local function emit_row(r, room)
    local lnum = #lines
    if r >= MAX_EXCEL_ROWS then
      table.insert(lines, "")
      return 1
    end
    if self:_row_hidden(r) then
      return 0
    end
    do
      local is_active_row = r == self.cursor_rel_row
      local number = text.fit_cell(tostring(r + 1), digits, "right", g.ellipsis, false)
      local gutter = " " .. number .. " "
      local gutter_hl = is_active_row and "SpecioRowHeaderActive" or "SpecioRowNumber"
      if revealing and not is_active_row and self:_row_hidden_in_source(r) then
        gutter_hl = "SpecioHidden" -- hidden in the source, shown on request
      end
      local row_dto = (r >= total_rows) and padding_row or self:_get_cached_row(r)
      local used = 1
      if row_dto == padding_row and padding_cache and not is_active_row then
        table.insert(lines, gutter .. padding_cache.rest)
        add_mark(lnum, 0, #gutter, gutter_hl, 105)
        for _, m in ipairs(padding_cache.marks) do
          add_mark(lnum, m.s, m.e, m.hl, m.prio)
        end
      elseif not row_dto then
        local load_s = "Loading rows..."
        table.insert(lines, gutter .. " " .. load_s)
        add_mark(lnum, 0, #gutter, gutter_hl, 105)
        add_mark(lnum, #gutter + 1, #gutter + 1 + #load_s, "SpecioLoading", 110)
      else
        -- A row taller than the space left is cut at the bottom of the window.
        local height = math.min(self:_row_lines(r), room)
        used = height
        local composed = compose.row({
          cols = cols,
          cell = function(c)
            return self:_cell_view(row_dto, r, c)
          end,
          height = height,
          wrap = wrapping,
          wrap_lines = function(cell, width, max_lines)
            return self:_wrapped(cell, width, max_lines)
          end,
          overflow = true,
          merge = function(c, line)
            local wc = row_dto.cells and row_dto.cells[c + 1]
            if not wc or not wc.merge or wc.merge == vim.NIL then
              return nil -- the common case, checked inline: this runs for every cell
            end
            local _, info = self:_merge_at(row_dto, c)
            if not info then
              return nil
            end
            local ml = self:_merge_layout(info, size_fn)
            if not ml then
              return nil
            end
            return { id = info.range_ref, x = ml.x_of(c), slice = ml.slice_for(r, line), style = ml.style, hl = ml.hl }
          end,
          frozen_cols = frozen_n,
          frozen_contiguous = frozen_n > 0 and not has_left_scroll,
          chrome_after = frozen_n > 0 and frozen_n or nil,
          chrome_glyph = sep_glyph,
          hash_numbers = mode == "source",
          between_blank = function(lo, hi)
            for c = lo + 1, hi - 1 do
              local v = self:_cell_view(row_dto, r, c)
              if not (v and v.blank) then
                return false
              end
            end
            return true
          end,
          gutter = gutter,
          gutter_hl = gutter_hl,
          gridlines = gridlines,
          unicode = unicode,
          ellipsis = g.ellipsis,
          loading_text = g.ellipsis,
          style_hl = grid_style.group,
          border_hl = border_hl,
          fill_hl = grid_style.fill_group,
        })
        for _, line in ipairs(composed.lines) do
          table.insert(lines, line)
        end
        for _, m in ipairs(composed.marks) do
          add_mark(lnum + m.line, m.s, m.e, m.hl, m.prio)
        end
        for li, rects in ipairs(composed.line_rects) do
          local at = lnum + li - 1
          local spans = composed.line_spans[li]
          for _, col in ipairs(cols) do
            local c = col.index
            local rect = rects[c]
            local match_idx = self.search_match_map[string.format("%d:%d", r, c)]
            if match_idx and rect then
              -- A match covers its cell's own text, overflow included.
              local span = spans[c] or rect
              local current = match_idx == self.current_match_idx
              add_mark(at, span.s, span.e, current and "SpecioMatchCurrent" or "SpecioMatch", 130)
            end
            if rect and sel and r >= sel.r1 and r <= sel.r2 and c >= sel.c1 and c <= sel.c2 then
              add_mark(at, rect.s, rect.e, "SpecioSelection", 140)
            end
            if rect and is_active_row and c == self.cursor_rel_col then
              add_mark(at, rect.s, rect.e, "SpecioCellActive", 150)
              if li == 1 then
                active_byte_col = rect.s
              end
            elseif rect and in_cur_merge(r, c) then
              add_mark(at, rect.s, rect.e, "SpecioCellActive", 150)
            end
          end
          if is_active_row then
            add_mark(at, 0, #composed.lines[li], "SpecioRowActive", 90)
          end
        end
        if self.has_hborders and height == self:_row_lines(r) then
          -- Horizontal source borders: underlines on the row's last line (design §7.2).
          local last = composed.line_rects[height]
          local below = (r + 1 < total_rows) and self:_get_cached_row(r + 1) or nil
          local function merged(dto, c)
            local wc = dto and dto.cells and dto.cells[c + 1]
            return wc and wc.merge and wc.merge ~= vim.NIL and self:_merge_at(dto, c) or nil
          end
          local runs = borders.horizontal_runs(#cols, function(i)
            local c = cols[i].index
            local mb = merged(row_dto, c)
            if mb and r < mb.r2 then
              return nil -- no border between rows inside a merged region
            end
            return self:_style_at(row_dto, r, c)
          end, function(i)
            local c = cols[i].index
            local mb = merged(below, c)
            if mb and r + 1 > mb.r1 then
              return nil
            end
            return self:_style_at(below, r + 1, c)
          end, function(i)
            return last[cols[i].index]
          end)
          for _, run in ipairs(runs) do
            local hl = grid_style.underline_group(run.edge)
            add_mark(lnum + height - 1, run.s, run.e, hl, 109)
          end
        end
        if is_active_row and active_byte_col == 1 then
          active_byte_col = composed.first_byte
        end
        if row_dto == padding_row and not is_active_row then
          -- Gutters share one width per render, so the rest of the row is reusable as is.
          local line = composed.lines[1]
          local marks = {}
          for _, m in ipairs(composed.marks) do
            if m.s >= #gutter then
              marks[#marks + 1] = m
            end
          end
          padding_cache = { rest = line:sub(#gutter + 1), marks = marks }
        end
      end
      if is_active_row then
        cursor_line = lnum + 1
      end
      return used
    end
  end

  local lines_left = body_h
  local band = fz and self:_freeze_rows(body_h) or nil
  if band and band.lines > 0 then
    -- Frozen rows first; the body below never repeats them.
    local room = band.lines
    local r = fz.r0
    while room > 0 and r < band.rows_end do
      room = room - emit_row(r, room)
      r = r + 1
    end
    lines_left = lines_left - (band.lines - room)
    -- The pane edge between rows: an underline, so no line is spent on it.
    add_mark(#lines - 1, 0, #lines[#lines], "SpecioFrozenEdge", 107)
  end
  local r = self.row_offset
  local hiding = not revealing
  while lines_left > 0 do
    local run = hiding and self:_source_hidden_run(r)
    if run then
      r = run[2] + 1 -- a hidden run is skipped whole
    else
      lines_left = lines_left - emit_row(r, lines_left)
      r = r + 1
    end
  end
  local reduced = (band and band.reduced) or (fcols and fcols.reduced)
  self._freeze_note = (reduced and "frozen pane reduced (window too small)")
    or (self.freeze_suspended and "freeze suspended")
    or (type(self.freeze_override) == "table" and "viewer freeze")
    or (self.freeze_override == false and lay.layout.pane and lay.layout.pane.kind == "frozen" and "unfrozen")
    or (lay.layout.pane and lay.layout.pane.kind == "split_unsupported" and "split panes shown as one")
    or nil
  self._render_counts = nil
  return total_rows, active_byte_col, cursor_line
end

-- === Navigation ===

function WorkbookView:move_rows(delta)
  local rows = self:row_count()
  if rows == 0 then
    return
  end
  if self:_absolute() then
    -- Step over hidden rows, a whole run at a time.
    local r = self:_shown_row(self.cursor_rel_row)
    local step = delta > 0 and 1 or -1
    for _ = 1, math.abs(delta) do
      local nr = self:_next_shown_row(r, step)
      if not nr then
        break
      end
      r = nr
    end
    self.cursor_rel_row = r
  else
    self.cursor_rel_row = math.max(0, math.min(rows - 1, self.cursor_rel_row + delta))
  end
  self:clamp_cursor()
  self:render()
  self:ensure_viewport_loaded()
end

function WorkbookView:move_cols(delta)
  local cols = self:col_count()
  if cols == 0 then
    return
  end
  if self:_absolute() then
    self.cursor_rel_col = axis.step(self:_col_axis(), self.cursor_rel_col, delta)
  else
    self.cursor_rel_col = math.max(0, math.min(cols - 1, self.cursor_rel_col + delta))
  end
  self:clamp_cursor()
  self:render()
  -- Columns past the loaded window(s) may have come into view.
  self:ensure_viewport_loaded()
end

function WorkbookView:scroll_page(factor)
  local body_h = self:_metrics()
  if self:_freeze() then
    -- A page is the scrolling part of the screen, below the frozen rows.
    body_h = math.max(1, body_h - self:_freeze_rows(body_h).lines)
  end
  local mag = math.max(1, math.floor(body_h * math.abs(factor)))
  self:move_rows(factor < 0 and -mag or mag)
end

function WorkbookView:scroll_cols_page(direction)
  if self:col_count() == 0 then
    return
  end
  local cols = self:_col_axis()
  if direction > 0 then
    self.cursor_rel_col, self.col_offset =
      axis.page_forward(cols, self.cursor_rel_col, self.col_offset)
  else
    self.cursor_rel_col, self.col_offset = axis.page_back(cols, self.col_offset)
  end
  self:clamp_cursor()
  self:render()
  -- Columns past the loaded window(s) may have come into view.
  self:ensure_viewport_loaded()
end

---Jump directly to an Excel cell coordinate (`"D5"`) OR 1-based Excel row number (`5`).
---@param target string|integer
---@return boolean ok
function WorkbookView:jump_to_ref(target)
  local s = self:active_sheet_summary()
  local absolute = self:_absolute()
  if not s or (s.is_empty and not absolute) or self:row_count() == 0 then
    return false
  end
  local origin_r, origin_c = self:_origin()

  local abs_r, abs_c
  if type(target) == "number" then
    abs_r = math.max(0, target - 1)
    abs_c = origin_c + self.cursor_rel_col
  else
    local trimmed = vim.trim(tostring(target))
    local as_num = tonumber((trimmed:gsub(",", "")))
    if as_num and as_num == math.floor(as_num) and as_num >= 1 then
      abs_r = as_num - 1
      abs_c = origin_c + self.cursor_rel_col
    else
      abs_r, abs_c = M.parse_cell_ref(trimmed)
    end
  end

  if abs_r == nil or abs_c == nil then
    vim.notify("Specio: enter a valid Excel cell (e.g. D5) or row number", vim.log.levels.WARN)
    return false
  end

  local last_r = origin_r + self:row_count() - 1
  local last_c = origin_c + self:col_count() - 1
  local clamped_r = math.max(origin_r, math.min(last_r, abs_r))
  local clamped_c = math.max(origin_c, math.min(last_c, abs_c))
  self.cursor_rel_row = clamped_r - origin_r
  self.cursor_rel_col = clamped_c - origin_c
  self:_reveal_for(clamped_r, clamped_c)
  self:clamp_cursor()
  self:render()
  self:ensure_viewport_loaded()
  return true
end

function WorkbookView:jump_to_row(zero_based_row)
  return self:jump_to_ref(zero_based_row + 1)
end

function WorkbookView:prompt_goto_row()
  local s = self:active_sheet_summary()
  if not s or s.is_empty then
    return
  end
  vim.ui.input({
    prompt = string.format("Go to cell or row (range %s, e.g. D5 or 12): ", s.range_ref),
  }, function(input)
    if input and vim.trim(input) ~= "" then
      self:jump_to_ref(input)
    end
  end)
end

function WorkbookView:resize_current_column(delta)
  local _, abs_col = self:current_abs_coords()
  local col_dto = self.columns[self.cursor_rel_col + 1]
  local cfg = config.get()
  if self:presentation() == "source" then
    -- Viewer override over the source width; source columns may be as narrow as one cell.
    local cur = self:_source_col_width(abs_col)
    self.col_widths[abs_col] = math.max(1, math.min(255, cur + delta))
  else
    local cur = self:_col_width(abs_col, col_dto and col_dto.suggested_width or 10)
    self.col_widths[abs_col] = math.max(cfg.table.min_column_width, math.min(120, cur + delta))
  end
  -- Wrapped rows reflow to the new width.
  self:_invalidate_heights()
  self:clamp_cursor()
  self:render()
  -- Columns past the loaded window(s) may have come into view.
  self:ensure_viewport_loaded()
end

-- === Viewer overrides (design §8.3): never written back, all undone by reset_view ===

---Whether source wrapping applies: on in source view unless turned off, off in compact view
---unless turned on.
function WorkbookView:_wrapping()
  local mode = self:presentation()
  if mode == "source" then
    return self.wrap_override ~= false
  end
  return mode == "compact" and self.wrap_override == true
end

---Whether gridlines are drawn: the sheet's setting in source view, none in compact view,
---unless toggled.
function WorkbookView:_gridlines()
  if self.gridlines_override ~= nil then
    return self.gridlines_override
  end
  local lay = self.sheet_layout and self.sheet_layout.layout
  return self:presentation() == "source" and lay ~= nil and lay.show_grid_lines == true
end

---Refresh after an override changed what rows and columns look like.
function WorkbookView:_after_override()
  self:_invalidate_heights()
  self:clamp_cursor()
  self:render()
  self:ensure_viewport_loaded()
end

---@param msg string
---@return boolean false
local function source_only(msg)
  vim.notify("Specio: " .. msg .. " needs the source or compact view", vim.log.levels.WARN)
  return false
end

---Freeze rows above and columns left of `ref` (default: the cursor), from the top-left cell
---on screen, as Excel's Freeze Panes does. A viewer override; the file is not changed.
---@param ref? string e.g. "B4"
---@return boolean ok
function WorkbookView:freeze_at(ref)
  if not self:_absolute() then
    return source_only("freezing")
  end
  local r, c
  if ref and ref ~= "" then
    r, c = M.parse_cell_ref(ref)
    if not r then
      vim.notify("Specio: freeze expects a cell such as B4", vim.log.levels.WARN)
      return false
    end
  else
    r, c = self:current_abs_coords()
  end
  local fz = self:_freeze()
  local r0 = fz and fz.r1 > fz.r0 and fz.r0 or self.row_offset
  local c0 = fz and fz.c1 > fz.c0 and fz.c0 or self.col_offset
  local r1, c1 = math.max(r0, r), math.max(c0, c)
  if r1 == r0 and c1 == c0 then
    self.freeze_override = false
    self._last_freeze_rows_end = nil
    self._last_freeze_cols_end = nil
  else
    self.freeze_override = { r0 = r0, r1 = r1, c0 = c0, c1 = c1 }
    self.row_offset = math.max(self.row_offset, r1)
    self.col_offset = math.max(self.col_offset, c1)
    self._last_freeze_rows_end = r1
    self._last_freeze_cols_end = c1
  end
  self.freeze_suspended = nil
  self:_after_override()
  return true
end

---Remove any freeze, the source's included, until `reset_view`.
function WorkbookView:unfreeze()
  if not self:_absolute() then
    return source_only("unfreezing")
  end
  self.freeze_override = false
  self.freeze_suspended = nil
  self:_after_override()
  return true
end

---Fit the active column, or every visible column, to the text loaded for it (at most 2,000
---cached rows; never a scan of the sheet). A viewer width override, 1 to 255 cells.
---@param all? boolean
function WorkbookView:autofit(all)
  local targets = {}
  if all then
    local _, win_w = self:_metrics()
    for _, t in ipairs(axis.visible(self:_col_axis(win_w), self.col_offset)) do
      targets[#targets + 1] = t.index
    end
    for _, t in ipairs(self:_freeze_cols(win_w).tracks) do
      targets[#targets + 1] = t.index
    end
  else
    targets[1] = select(2, self:current_abs_coords())
  end
  local widest = {}
  local seen = 0
  for _, page in pairs(self.pages.pages) do
    for i, row in ipairs(page.rows or {}) do
      if seen >= 2000 then
        break
      end
      seen = seen + 1
      local r = (page.row_offset or 0) + i - 1
      for _, c in ipairs(targets) do
        local view = row.cells and row.cells[c + 1] and self:_cell_view(row, r, c)
        if view and view ~= PADDING_CELL and not view.merged then
          local w = vim.api.nvim_strwidth(view.text or "") + ((view.style and view.style.indent) or 0)
          widest[c] = math.max(widest[c] or 0, w)
        end
      end
    end
  end
  local fitted = 0
  for _, c in ipairs(targets) do
    if widest[c] and widest[c] > 0 then
      self.col_widths[c] = math.max(1, math.min(255, widest[c]))
      fitted = fitted + 1
    end
  end
  self:_after_override()
  return fitted
end

---@param on? boolean default: toggle
function WorkbookView:toggle_wrap(on)
  if not self:_absolute() then
    return source_only("wrapping")
  end
  if on == nil then
    on = not self:_wrapping()
  end
  self.wrap_override = on
  self:_after_override()
  return true
end

---@param on? boolean default: toggle
function WorkbookView:toggle_gridlines(on)
  if not self:_absolute() then
    return source_only("gridlines")
  end
  if on == nil then
    on = not self:_gridlines()
  end
  self.gridlines_override = on
  self:_after_override()
  return true
end

---Switch between source, compact and semantic views, keeping the cursor on the same cell.
---@param mode string|nil nil returns to the configured mode
---@return boolean ok
function WorkbookView:set_presentation(mode)
  if mode ~= nil and mode ~= "source" and mode ~= "compact" and mode ~= "semantic" then
    vim.notify("Specio: presentation must be source, compact or semantic", vim.log.levels.WARN)
    return false
  end
  local was_absolute = self:_absolute()
  local abs_r, abs_c = self:current_abs_coords()
  self.presentation_override = mode
  if mode ~= nil and mode ~= "semantic" and not self:_core_has_presentation() then
    vim.notify("Specio: this specio-core has no source layouts; staying in semantic view", vim.log.levels.WARN)
  end
  if self:_absolute() ~= was_absolute then
    -- Semantic view addresses the used range, source layouts the sheet from A1.
    self:invalidate_cache()
    local origin_r, origin_c = self:_origin()
    self.cursor_rel_row = math.max(0, abs_r - origin_r)
    self.cursor_rel_col = math.max(0, abs_c - origin_c)
    self.row_offset, self.col_offset = self.cursor_rel_row, self.cursor_rel_col
  end
  self:_after_override()
  return true
end

---Drop every viewer override: widths, freezes, revealed cells, wrap, gridlines and the
---presentation mode. The source's own presentation comes back; the cursor stays.
function WorkbookView:reset_view()
  self.col_widths = {}
  self.freeze_override = nil
  self.freeze_suspended = nil
  self.reveal_hidden_override = nil
  self.wrap_override = nil
  self.gridlines_override = nil
  if self.presentation_override ~= nil then
    self:set_presentation(nil)
    return
  end
  self:_after_override()
end

-- === Worksheets ===

function WorkbookView:select_sheet(sheet_index, cb)
  local meta = self.session.workbook_meta
  if not meta or not meta.sheets or #meta.sheets == 0 then
    return
  end
  local clamped = math.max(0, math.min(#meta.sheets - 1, sheet_index))
  if clamped == meta.active_sheet_index then
    if cb then
      cb(nil, meta)
    end
    return
  end

  self.loading_message = "Loading sheet..."
  self:render()

  self.session.client:request("workbook.select_sheet", {
    session_id = self.session.session_id,
    sheet_index = clamped,
  }, function(err, snap)
    self.loading_message = nil
    if self.session.closed then
      return
    end
    if err then
      vim.notify("Specio sheet load failed: " .. protocol.format_error(err), vim.log.levels.ERROR)
      self:render()
      if cb then
        cb(err, nil)
      end
      return
    end
    self.session.source_revision = snap.source_revision
    self.session.view_revision = snap.view_revision
    self.session.workbook_meta = snap.workbook_meta
    self:reset_for_sheet_change()
    self:render()
    self:ensure_viewport_loaded()
    if cb then
      cb(nil, snap)
    end
  end)
end

function WorkbookView:step_sheet(delta)
  local meta = self.session.workbook_meta
  if not meta or not meta.sheets or #meta.sheets <= 1 then
    return
  end
  local next_idx = ((meta.active_sheet_index or 0) + delta) % #meta.sheets
  self:select_sheet(next_idx)
end

---The worksheet tab bar. Hidden sheets stay listed, dimmed and marked `(hidden)` (design §15,
---Q6). When the tabs do not fit, the bar scrolls to keep the active one in view and shows the
---`more_left` / `more_right` glyphs where tabs are cut off.
---@param wb_meta table workbook metadata (`sheets`, `active_sheet_index`)
---@param win_w integer
---@param g table glyphs
---@return string line, table marks { start_byte, end_byte, group }[]
function M.tab_bar(wb_meta, win_w, g)
  local tabs = {}
  local active = 1
  for idx, s in ipairs(wb_meta.sheets or {}) do
    local is_cur = (idx - 1) == (wb_meta.active_sheet_index or 0)
    local hidden = s.visibility == "hidden" or s.visibility == "very_hidden"
    local name = hidden and (s.name .. " (hidden)") or s.name
    local label = is_cur and ("[ " .. name .. " ]") or (" " .. name .. " ")
    tabs[#tabs + 1] = {
      label = label,
      w = vim.api.nvim_strwidth(label),
      hl = is_cur and "SpecioSheetActive" or (hidden and "SpecioSheetHidden" or "SpecioSheetInactive"),
    }
    if is_cur then
      active = idx
    end
  end
  local function span(a, b) -- display width of tabs a..b with their gaps
    local w = 0
    for i = a, b do
      w = w + tabs[i].w + (i > a and 2 or 0)
    end
    return w
  end
  local first, last = 1, #tabs
  if #tabs > 0 and 1 + span(1, #tabs) > win_w then
    -- Leading space and a marker (glyph + space) on each cut side.
    local lw, rw = vim.api.nvim_strwidth(g.more_left) + 1, vim.api.nvim_strwidth(g.more_right) + 1
    local function fits(a, b)
      return 1 + (a > 1 and lw or 0) + span(a, b) + (b < #tabs and rw or 0) <= win_w
    end
    first, last = active, active
    while first > 1 and fits(first - 1, last) do
      first = first - 1
    end
    while last < #tabs and fits(first, last + 1) do
      last = last + 1
    end
  end
  local parts, marks, pos = { " " }, {}, 1
  if first > 1 then
    parts[#parts + 1] = g.more_left .. " "
    marks[#marks + 1] = { pos, pos + #g.more_left, "SpecioStatus" }
    pos = pos + #g.more_left + 1
  end
  for i = first, last do
    if i > first then
      parts[#parts + 1] = "  "
      pos = pos + 2
    end
    parts[#parts + 1] = tabs[i].label
    marks[#marks + 1] = { pos, pos + #tabs[i].label, tabs[i].hl }
    pos = pos + #tabs[i].label
  end
  if last < #tabs then
    parts[#parts + 1] = " " .. g.more_right
    marks[#marks + 1] = { pos + 1, pos + 1 + #g.more_right, "SpecioStatus" }
  end
  return table.concat(parts), marks
end

function WorkbookView:open_sheet_picker()
  local meta = self.session.workbook_meta
  if not meta or not meta.sheets then
    return
  end
  vim.ui.select(meta.sheets, {
    prompt = "Select Worksheet:",
    format_item = function(s)
      local mark = (s.index == meta.active_sheet_index) and "* " or "  "
      local info = s.loaded and s.range_ref or "lazy"
      if s.visibility == "hidden" or s.visibility == "very_hidden" then
        info = info .. ", hidden"
      end
      return string.format("%s%d. %s (%s)", mark, s.index + 1, s.name, info)
    end,
  }, function(choice)
    if choice then
      self:select_sheet(choice.index)
    end
  end)
end

-- === Inspect, Select, Copy, Export, Dataset Mode, Search ===

function WorkbookView:inspect_current(cb)
  if self:row_count() == 0 then
    return
  end
  local abs_r, abs_c = self:current_abs_coords()
  self.session.client:request("workbook.inspect_cell", {
    session_id = self.session.session_id,
    abs_row = abs_r,
    abs_col = abs_c,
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
    res.inspection.presentation = self:presentation_facts(abs_r, abs_c)
    if not self.session.is_visible or self.session:is_visible() then
      inspector.open_workbook_cell(self.session, res.inspection)
    end
    if cb then
      cb(nil, res.inspection)
    end
  end)
end

function WorkbookView:toggle_selection()
  if self.selection then
    self.selection = nil
  else
    self.selection = {
      anchor_row = self.cursor_rel_row,
      anchor_col = self.cursor_rel_col,
    }
  end
  self:render()
end

function WorkbookView:yank_selection(cb)
  if self:row_count() == 0 then
    return
  end
  local abs_sel = self:selection_bounds_abs()
  if abs_sel then
    self.session.client:request("workbook.export", {
      session_id = self.session.session_id,
      format = "tsv",
      start_row = abs_sel.r1,
      start_col = abs_sel.c1,
      end_row = abs_sel.r2,
      end_col = abs_sel.c2,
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
      vim.notify(string.format("Specio: copied range (%d bytes)", #content), vim.log.levels.INFO)
      if cb then
        cb(nil, content)
      end
    end)
  else
    local abs_r, abs_c = self:current_abs_coords()
    self.session.client:request("workbook.inspect_cell", {
      session_id = self.session.session_id,
      abs_row = abs_r,
      abs_col = abs_c,
    }, function(err, res)
      if err then
        vim.notify("Specio copy failed: " .. protocol.format_error(err), vim.log.levels.ERROR)
        if cb then
          cb(err, nil)
        end
        return
      end
      local val = (res and res.inspection and res.inspection.cell and res.inspection.cell.raw) or ""
      vim.fn.setreg('"', val)
      pcall(vim.fn.setreg, "+", val)
      vim.notify(string.format("Specio: copied cell value (%d bytes)", #val), vim.log.levels.INFO)
      if cb then
        cb(nil, val)
      end
    end)
  end
end

function WorkbookView:open_export_prompt()
  local s = self:active_sheet_summary()
  if not s or s.is_empty then
    vim.notify("Specio: active worksheet is empty", vim.log.levels.WARN)
    return
  end
  local abs_sel = self:selection_bounds_abs()
  local bounds = abs_sel or { r1 = s.start_row, c1 = s.start_col, r2 = s.end_row, c2 = s.end_col }

  vim.ui.select({
    { id = "csv", label = "CSV (.csv)" },
    { id = "tsv", label = "TSV (.tsv)" },
    { id = "json", label = "JSON (.json)" },
  }, {
    prompt = string.format(
      "Export %s format:",
      abs_sel and "selected range" or ("sheet " .. s.range_ref)
    ),
    format_item = function(x) return x.label end,
  }, function(fmt)
    if not fmt then
      return
    end
    vim.ui.select({
      { id = "clipboard", label = "Copy to register / clipboard" },
      { id = "file", label = "Write to a new file..." },
    }, {
      prompt = "Destination:",
      format_item = function(x) return x.label end,
    }, function(dest)
      if not dest then
        return
      end
      local function run(path)
        self:export_range(fmt.id, bounds, fmt.id == "json", path)
      end
      if dest.id == "clipboard" then
        run(nil)
      else
        vim.ui.input({ prompt = "Export file path: ", completion = "file" }, function(p)
          if p and vim.trim(p) ~= "" then
            run(vim.fn.expand(vim.trim(p)))
          end
        end)
      end
    end)
  end)
end

function WorkbookView:export_range(format, bounds, include_header, destination, cb)
  self.session.client:request("workbook.export", {
    session_id = self.session.session_id,
    format = format,
    start_row = bounds.r1,
    start_col = bounds.c1,
    end_row = bounds.r2,
    end_col = bounds.c2,
    include_header = include_header == true,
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
        string.format("Specio: copied %s export (%d bytes)", format:upper(), #content),
        vim.log.levels.INFO
      )
    end
    if cb then
      cb(nil, res)
    end
  end)
end

---Enter Dataset Mode by projecting a worksheet range into a filterable/sortable Table view.
---@param opts table|nil { range_ref?, start_row?, start_col?, end_row?, end_col?, has_header? }
---@param cb fun(err: table|nil, snap: table|nil)|nil
function WorkbookView:project_dataset(opts, cb)
  opts = opts or {}
  self.loading_message = "Projecting dataset..."
  self:render()

  self.session.client:request("workbook.project_dataset", {
    session_id = self.session.session_id,
    range_ref = opts.range_ref,
    start_row = opts.start_row,
    start_col = opts.start_col,
    end_row = opts.end_row,
    end_col = opts.end_col,
    has_header = opts.has_header,
  }, function(err, snap)
    self.loading_message = nil
    if self.session.closed then
      return
    end
    if err then
      vim.notify("Specio Dataset Mode failed: " .. protocol.format_error(err), vim.log.levels.ERROR)
      self:render()
      if cb then
        cb(err, nil)
      end
      return
    end

    self.session.source_revision = snap.source_revision
    self.session.view_revision = snap.view_revision
    self.session.available_views = snap.available_views or self.session.available_views
    self.session.table_meta = snap.table_meta
    self.session.active_filters = snap.active_filters or { combinator = "and", filters = {} }
    self.session.active_sort = snap.active_sort or {}

    if self.session.views.table then
      self.session.views.table:reset_columns()
      self.session.views.table:invalidate_cache()
      self.session.views.table.cursor_row = 0
      self.session.views.table.row_offset = 0
    end

    self.session:switch_view("table")
    if cb then
      cb(nil, snap)
    end
  end)
end

function WorkbookView:open_dataset_prompt()
  local s = self:active_sheet_summary()
  if not s or s.is_empty then
    vim.notify("Specio: active worksheet is empty", vim.log.levels.WARN)
    return
  end

  local abs_sel = self:selection_bounds_abs()
  local default_range = abs_sel
      and (M.col_letters(abs_sel.c1) .. tostring(abs_sel.r1 + 1) .. ":" .. M.col_letters(abs_sel.c2) .. tostring(abs_sel.r2 + 1))
    or s.range_ref

  vim.ui.input({
    prompt = "Dataset range (e.g. A1:E20): ",
    default = default_range,
  }, function(range_input)
    if not range_input or vim.trim(range_input) == "" then
      return
    end
    vim.ui.select({
      { id = "auto", label = "Auto-detect header row", val = nil },
      { id = "yes", label = "First row is header", val = true },
      { id = "no", label = "No header row (use A, B, C...)", val = false },
    }, {
      prompt = "Dataset headers:",
      format_item = function(item) return item.label end,
    }, function(hdr)
      if not hdr then
        return
      end
      self:project_dataset({
        range_ref = vim.trim(range_input),
        has_header = hdr.val,
      })
    end)
  end)
end

-- === Search ===

function M.parse_search_input(input)
  local mode = "plain"
  local case_sensitive = false
  local include_formulas = true
  local rest = input

  while true do
    if vim.startswith(rest, "re:") then
      mode = "regex"
      rest = rest:sub(4)
    elseif vim.startswith(rest, "cs:") then
      case_sensitive = true
      rest = rest:sub(4)
    elseif vim.startswith(rest, "nofx:") then
      include_formulas = false
      rest = rest:sub(6)
    else
      break
    end
  end
  return {
    query = rest,
    mode = mode,
    case_sensitive = case_sensitive,
    include_formulas = include_formulas,
  }
end

function WorkbookView:prompt_search()
  vim.ui.input({
    prompt = "Workbook Search (prefix re:, cs:, nofx:): ",
    default = self.last_search_input or "",
  }, function(input)
    if input == nil then
      return
    end
    self:run_search_input(input)
  end)
end

function WorkbookView:run_search_input(input, cb)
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

function WorkbookView:search(opts, cb)
  self.loading_message = "Searching..."
  self:render()

  local expected_src_rev = self.session.source_revision
  local expected_view_rev = self.session.view_revision

  self.session.client:request("workbook.search", {
    session_id = self.session.session_id,
    query = opts.query,
    mode = opts.mode or "plain",
    case_sensitive = opts.case_sensitive == true,
    include_formulas = opts.include_formulas ~= false,
    max_matches = opts.max_matches or 5000,
  }, function(err, res)
    self.loading_message = nil
    if self.session.closed then
      return
    end
    if err then
      vim.notify("Specio workbook search error: " .. protocol.format_error(err), vim.log.levels.ERROR)
      self:render()
      if cb then
        cb(err, nil)
      end
      return
    end
    if res.source_revision ~= expected_src_rev or res.view_revision ~= expected_view_rev then
      return
    end

    self.search_query = opts
    self.search_matches = res.matches or {}
    self.search_total = res.total_matches or #self.search_matches
    self.search_truncated = res.truncated == true
    self.search_match_map = {}
    for idx, m in ipairs(self.search_matches) do
      self.search_match_map[string.format("%d:%d", m.abs_row, m.abs_col)] = idx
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

function WorkbookView:jump_to_match(idx)
  if #self.search_matches == 0 then
    return
  end
  local wrapped = ((idx - 1) % #self.search_matches) + 1
  self.current_match_idx = wrapped
  local m = self.search_matches[wrapped]
  local s = self:active_sheet_summary()
  if s and (not s.is_empty or self:_absolute()) then
    local origin_r, origin_c = self:_origin()
    self.cursor_rel_row = math.max(0, m.abs_row - origin_r)
    self.cursor_rel_col = math.max(0, m.abs_col - origin_c)
    -- A match in a hidden cell is still a match: show hidden cells to reach it.
    self:_reveal_for(m.abs_row, m.abs_col)
    self:clamp_cursor()
    self:render()
    self:ensure_viewport_loaded()
  end
end

function WorkbookView:next_match(step)
  if #self.search_matches == 0 then
    vim.notify("Specio: no active search matches", vim.log.levels.INFO)
    return
  end
  self:jump_to_match((self.current_match_idx or 0) + step)
end

-- === Activation & Keymaps ===

function WorkbookView:activate()
  self:bind_keymaps()
  self:clamp_cursor()
  self:render()
  self:ensure_viewport_loaded()
end

function WorkbookView:bind_keymaps()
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

  map("j", function() self:move_rows(math.max(1, vim.v.count)) end, "Specio Workbook: next row")
  map("<Down>", function() self:move_rows(math.max(1, vim.v.count)) end, "Specio Workbook: next row")
  map("k", function() self:move_rows(-math.max(1, vim.v.count)) end, "Specio Workbook: previous row")
  map("<Up>", function() self:move_rows(-math.max(1, vim.v.count)) end, "Specio Workbook: previous row")
  map("l", function() self:move_cols(math.max(1, vim.v.count)) end, "Specio Workbook: next column")
  map("<Right>", function() self:move_cols(math.max(1, vim.v.count)) end, "Specio Workbook: next column")
  map("<Tab>", function() self:move_cols(1) end, "Specio Workbook: next column")
  map("h", function() self:move_cols(-math.max(1, vim.v.count)) end, "Specio Workbook: previous column")
  map("<Left>", function() self:move_cols(-math.max(1, vim.v.count)) end, "Specio Workbook: previous column")
  map("<S-Tab>", function() self:move_cols(-1) end, "Specio Workbook: previous column")
  map("<S-Down>", function() self:scroll_page(1.0) end, "Specio Workbook: next page")
  map("<PageDown>", function() self:scroll_page(1.0) end, "Specio Workbook: next page")
  map("<S-Up>", function() self:scroll_page(-1.0) end, "Specio Workbook: previous page")
  map("<PageUp>", function() self:scroll_page(-1.0) end, "Specio Workbook: previous page")
  map("<S-Right>", function() self:scroll_cols_page(1) end, "Specio Workbook: next column page")
  map("<S-Left>", function() self:scroll_cols_page(-1) end, "Specio Workbook: previous column page")
  map("<C-d>", function() self:scroll_page(0.5) end, "Specio Workbook: half page down")
  map("<C-u>", function() self:scroll_page(-0.5) end, "Specio Workbook: half page up")
  map("gg", function()
    if vim.v.count > 0 then
      self:jump_to_ref(vim.v.count)
    else
      self.cursor_rel_row = 0
      self:clamp_cursor()
      self:render()
      self:ensure_viewport_loaded()
    end
  end, "Specio Workbook: first row or [count]")
  map("G", function()
    if vim.v.count > 0 then
      self:jump_to_ref(vim.v.count)
    else
      self.cursor_rel_row = math.max(0, self:row_count() - 1)
      self:clamp_cursor()
      self:render()
      self:ensure_viewport_loaded()
    end
  end, "Specio Workbook: last row or [count]")
  map("0", function()
    self.cursor_rel_col = 0
    self:clamp_cursor()
    self:render()
  end, "Specio Workbook: first column")
  map("$", function()
    self.cursor_rel_col = math.max(0, self:col_count() - 1)
    self:clamp_cursor()
    self:render()
  end, "Specio Workbook: last column")
  map(km.goto_row, function() self:prompt_goto_row() end, "Specio Workbook: jump to cell or row")

  -- Worksheet switching
  map("]s", function() self:step_sheet(1) end, "Specio Workbook: next worksheet")
  map("[s", function() self:step_sheet(-1) end, "Specio Workbook: previous worksheet")
  map("w", function() self:open_sheet_picker() end, "Specio Workbook: pick worksheet")

  -- Actions
  map(km.inspect, function() self:inspect_current() end, "Specio Workbook: inspect cell")
  map("d", function() self:open_dataset_prompt() end, "Specio Workbook: enter Dataset mode")
  map(km.search, function() self:prompt_search() end, "Specio Workbook: search")
  map(km.next_match, function() self:next_match(1) end, "Specio Workbook: next match")
  map(km.prev_match, function() self:next_match(-1) end, "Specio Workbook: previous match")
  map(km.select, function() self:toggle_selection() end, "Specio Workbook: toggle range selection")
  map("<Esc>", function()
    if self.selection then
      self.selection = nil
      self:render()
    elseif self.search_query then
      self:clear_search()
      self:render()
    end
  end, "Specio Workbook: clear selection/search")
  map(km.yank, function() self:yank_selection() end, "Specio Workbook: copy cell or range")
  map(km.export, function() self:open_export_prompt() end, "Specio Workbook: export range")
  map(km.resize_wider, function() self:resize_current_column(4) end, "Specio Workbook: widen column")
  map(km.resize_narrower, function() self:resize_current_column(-4) end, "Specio Workbook: narrow column")
  map(km.autofit, function() self:autofit(false) end, "Specio Workbook: fit column to its text")
  map(km.autofit_all, function() self:autofit(true) end, "Specio Workbook: fit visible columns")
  map(km.freeze, function() self:freeze_at() end, "Specio Workbook: freeze at the cursor")
  map(km.unfreeze, function() self:unfreeze() end, "Specio Workbook: unfreeze")
  map(km.toggle_hidden, function()
    if self:_absolute() then
      self:toggle_reveal_hidden()
    end
  end, "Specio Workbook: show or hide hidden rows and columns")
  map(km.toggle_wrap, function() self:toggle_wrap() end, "Specio Workbook: toggle wrapping")
  map(km.workspaces, function() require("specio.ui.switcher").open() end, "Specio Workbook: switch workspace")
  map(km.refresh, function() self.session:refresh() end, "Specio Workbook: refresh")
  map(km.help, function() help_ui.open("workbook") end, "Specio Workbook: help")
  map(km.close, function() self.session:close() end, "Specio Workbook: close")
end

return M
