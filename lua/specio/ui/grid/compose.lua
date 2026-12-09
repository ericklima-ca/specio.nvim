---Row composition for the spreadsheet grid (ADR-009, design §6–§7).
---
---Turns one logical row (visible columns, cell views, styles) into buffer text and highlight
---marks, with one boundary column between neighbours. The compositor never decides layout: the
---provider passes the visible columns and their widths, and gets back byte ranges per cell so it
---can place overlays (active cell, selection, search) on what is painted.
---
---Line shape: `<gutter><edge0><cell1><edge1><cell2><edge2>…`, where `edge_i` is the boundary
---right of cell `i` and `edge0` the boundary left of the first visible cell.
local borders = require("specio.ui.grid.borders")
local wrap = require("specio.ui.grid.wrap")
local text = require("specio.utils.text")

local M = {}

---@class specio.grid.CellView
---@field text string single-line display text ("" for blank)
---@field kind string cell kind from the core
---@field style? table PresentationStyle (source mode)
---@field hl? string provider highlight for the text (loading, uncached formula, semantic color)
---@field numeric? boolean a number or date: right-aligned under General alignment
---@field blank? boolean known blank: loaded, no value, no formula, not merged
---@field truncated? boolean the core already cut the text

---@class specio.grid.Col
---@field index integer absolute column
---@field size integer content width in display cells (> 0)

---@class specio.grid.RowSpec
---@field cols specio.grid.Col[]
---@field cell fun(abs_col: integer): specio.grid.CellView|nil nil while the column is loading
---@field gutter string row label, already padded
---@field gutter_hl string
---@field gridlines boolean
---@field unicode boolean
---@field ellipsis string
---@field loading_text string text shown for a cell whose column window is not loaded
---@field style_hl? fun(style: table): string|nil highlight for a cell's source style
---@field border_hl? fun(border: table): string highlight for a border edge
---@field fill_hl? fun(bg: string): string|nil highlight for a fill continuation edge
---@field overflow? boolean let text spill into known-blank neighbours (design §7.3)
---@field hash_numbers? boolean show `###` for numbers that do not fit (design §15, Q2)
---@field frozen_cols? integer leading visible columns that are frozen; overflow crosses when contiguous
---@field frozen_contiguous? boolean true when no visible column is scrolled off after `frozen_cols`
---@field chrome_after? integer visible column after which the boundary is the frozen separator
---@field chrome_glyph? string glyph of that separator
---@field between_blank? fun(lo: integer, hi: integer): boolean true when every column strictly
---between two shown columns is a known blank (hidden columns overflow may cross)

---@class specio.grid.Mark
---@field line integer 0-based line within the composed row
---@field s integer byte start
---@field e integer byte end
---@field hl string
---@field prio integer

---@class specio.grid.ComposedRow
---@field lines string[]
---@field marks specio.grid.Mark[]
---@field rects table<integer, { s: integer, e: integer }> content byte range per absolute column
---@field spans table<integer, { s: integer, e: integer }> painted extent of each cell's own text,
---overflow included (search highlights use it)
---@field first_byte integer byte where the first visible cell starts

local function general_align(cell)
  if cell.numeric then
    return "right"
  end
  if cell.kind == "boolean" or cell.kind == "invalid" then
    return "center"
  end
  return "left"
end

---Horizontal alignment of a cell: the source style's, else Excel's General rules.
---@param cell specio.grid.CellView
---@return "left"|"right"|"center"
function M.align_of(cell)
  local h = cell.style and cell.style.halign
  if h == "right" then
    return "right"
  elseif h == "center" or h == "center_continuous" then
    return "center"
  elseif h == "left" or h == "justify" or h == "distributed" or h == "fill" then
    return "left"
  end
  return general_align(cell)
end

local function dwidth(str)
  if not str:find("[\128-\255]") then
    return #str
  end
  return vim.api.nvim_strwidth(str)
end

---Byte offset of each display column of `str` (0-based columns; one entry past the end). The
---second column of a wide character maps to the character's first byte, and combining marks stay
---attached to their base character.
---@param str string
---@return integer[] offsets indexed by display column + 1
local function display_offsets(str)
  local out = {}
  if not str:find("[\128-\255]") then
    for d = 0, #str do
      out[d + 1] = d
    end
    return out
  end
  local byte = 0
  for _, ch in ipairs(vim.fn.split(str, "\\zs")) do
    local w = vim.api.nvim_strwidth(ch)
    for _ = 1, math.max(1, w) do
      out[#out + 1] = byte
    end
    byte = byte + #ch
  end
  out[#out + 1] = #str
  return out
end

---Keep the end of `str` within `width` display cells, marking the cut at the start: how
---Excel clips right-aligned text that runs out of room on its left.
---@return string clipped, boolean truncated
local function truncate_left(str, width, ellipsis)
  local total = dwidth(str)
  if total <= width then
    return str, false
  end
  local ew = dwidth(ellipsis)
  if width <= ew then
    return text.truncate_display(ellipsis, width, ""), true
  end
  local offsets = display_offsets(str)
  local drop = total - (width - ew)
  local byte = offsets[drop + 1]
  -- A wide character split by the cut is dropped whole.
  while byte < #str and dwidth(str:sub(byte + 1)) > width - ew do
    drop = drop + 1
    byte = offsets[drop + 1]
  end
  return ellipsis .. str:sub(byte + 1), true
end

---Whether a cell's text may spill into neighbours (design §7.3): text only, never numbers or
---dates (Excel shows `###`), booleans, errors or annotations, and not when the cell wraps,
---shrinks, fills or justifies.
---@param cell specio.grid.CellView
---@return boolean
function M.can_overflow(cell, wrapping)
  if cell.text == "" or cell.numeric or cell.hl or cell.kind ~= "string" or cell.merged then
    -- A merged region is the text's whole space.
    return false
  end
  local st = cell.style
  if st then
    if (st.wrap and wrapping ~= false) or st.shrink then
      return false
    end
    local h = st.halign
    if h == "fill" or h == "justify" or h == "distributed" then
      return false
    end
  end
  return true
end

---Text of a cell fitted to exactly `width` display cells, honoring alignment, indent, the
---`fill` alignment and, when `hash_numbers` is set, Excel's `###` for numbers that do not fit.
---@return string padded, boolean truncated
local SPACES = {}
local function spaces(n)
  local sp = SPACES[n]
  if not sp then
    sp = string.rep(" ", n)
    SPACES[n] = sp
  end
  return sp
end

---The display cells `x`..`x + w - 1` of `str`, padded to exactly `w` cells. A wide character
---cut by either edge becomes spaces, so columns stay aligned.
---@param str string
---@param x integer 0-based display column
---@param w integer
---@return string
function M.slice_display(str, x, w)
  if w <= 0 then
    return ""
  end
  if not str:find("[\128-\255]") then
    local sub = str:sub(x + 1, x + w)
    return sub .. spaces(w - #sub)
  end
  local out, col = {}, 0
  for _, ch in ipairs(vim.fn.split(str, "\\zs")) do
    if col >= x + w then
      break
    end
    local cw = vim.api.nvim_strwidth(ch)
    if col >= x and col + cw <= x + w then
      out[#out + 1] = ch
    elseif col + cw > x then
      out[#out + 1] = spaces(math.min(col + cw, x + w) - math.max(col, x))
    end
    col = col + cw
  end
  local sub = table.concat(out)
  return sub .. spaces(w - dwidth(sub))
end

---Excel's General number display for `width` cells (at most 11 characters): fewer decimals
---first, then scientific notation; nil when even that does not fit (the caller shows `###`).
---@param str string number text, with "." or "," as the decimal mark
---@param width integer
---@return string|nil
function M.general_fit(str, width)
  local limit = math.min(width, 11)
  if #str <= limit then
    return str
  end
  local comma = str:find(",", 1, true) ~= nil
  local x = tonumber((str:gsub(",", ".")))
  if not x then
    return nil
  end
  local function trim(t)
    if t:find("%.") then
      t = t:gsub("0+$", ""):gsub("%.$", "")
    end
    return t
  end
  local function out(t)
    return comma and (t:gsub("%.", ",")) or t
  end
  local ax = math.abs(x)
  -- printf rounds halves to even; Excel rounds them away from zero.
  local function fixed(d)
    local m = 10 ^ d
    local r = math.floor(ax * m + 0.5 + 1e-9) / m
    return string.format("%." .. d .. "f", x < 0 and -r or r)
  end
  if ax < 1e11 and (ax >= 1e-4 or ax == 0) then
    local int_len = #fixed(0)
    for d = math.max(0, limit - int_len - 1), 0, -1 do
      local t = trim(fixed(d))
      if #t <= limit and (tonumber(t) ~= 0 or x == 0) then
        return out(t)
      end
    end
  end
  for d = 5, 0, -1 do
    local m, e = string.format("%." .. d .. "E", x):match("^(.-)E(.*)$")
    local t = trim(m) .. "E" .. e
    if #t <= limit then
      return out(t)
    end
  end
  return nil
end

local function fit(cell, width, ellipsis, hash_numbers)
  if cell.text == "" and not cell.truncated then
    return spaces(width), false
  end
  if hash_numbers and cell.general then
    local shown = M.general_fit(cell.text, width)
    if not shown then
      return string.rep("#", width), false
    end
    return spaces(width - #shown) .. shown, false
  end
  local st = cell.style
  if st and st.halign == "fill" and cell.text ~= "" and not cell.numeric then
    local unit = cell.text
    local reps = math.ceil(width / math.max(1, dwidth(unit))) + 1
    local filled = text.truncate_display(string.rep(unit, reps), width, "")
    return filled .. string.rep(" ", width - dwidth(filled)), false
  end
  if hash_numbers and cell.numeric and dwidth(cell.text) > width then
    return string.rep("#", width), false
  end
  local align = M.align_of(cell)
  local indent = (st and st.indent) or 0
  indent = math.min(indent, math.max(0, width - 1))
  local inner = width - indent
  local padded, truncated = text.fit_cell(cell.text, inner, align, ellipsis, cell.truncated)
  if indent > 0 then
    local pad = string.rep(" ", indent)
    padded = (align == "right") and (padded .. pad) or (pad .. padded)
  end
  return padded, truncated
end

---Decide which columns each overflowing text paints. `owner[i]` is the visible column whose
---text appears in column `i`; overflow claims only known-blank neighbours on screen, crossing
---the frozen boundary only while the scrolling side is contiguous (unscrolled), in the direction
---the alignment sends the text.
---@param spec specio.grid.RowSpec
---@param views (specio.grid.CellView|false)[]
---@return integer[] owner
local function plan_overflow(spec, views)
  local cols = spec.cols
  local n = #cols
  local owner = {}
  for i = 1, n do
    owner[i] = i
  end
  if not spec.overflow then
    return owner
  end
  local frozen = spec.frozen_cols or 0
  local frozen_contiguous = spec.frozen_contiguous == true
  for i = 1, n do
    local v = views[i]
    if v and owner[i] == i and M.can_overflow(v, spec.wrap) then
      local indent = (v.style and v.style.indent) or 0
      local need = dwidth(v.text) + indent
      local avail = cols[i].size
      local continuous = v.style and v.style.halign == "center_continuous"
      if need > avail or continuous then
        local lo, hi = i, i
        -- `between_blank` vouches for hidden columns between two shown neighbours.
        local function free(j)
          local w = views[j]
          if not (j >= 1 and j <= n and owner[j] == j and w and w.blank == true) then
            return false
          end
          if not frozen_contiguous and (j <= frozen) ~= (i <= frozen) then
            return false
          end
          -- `j` grows the run by one shown column; the one it touches is on the owner's side.
          local lo_col = (j > i) and cols[j - 1] or cols[j]
          local hi_col = (j > i) and cols[j] or cols[j + 1]
          if hi_col.index - lo_col.index > 1 then
            return spec.between_blank ~= nil and spec.between_blank(lo_col.index, hi_col.index)
          end
          return true
        end
        local function grow_right()
          if free(hi + 1) then
            hi = hi + 1
            avail = avail + cols[hi].size + 1
            return true
          end
          return false
        end
        local function grow_left()
          if free(lo - 1) then
            lo = lo - 1
            avail = avail + cols[lo].size + 1
            return true
          end
          return false
        end
        local align = M.align_of(v)
        if continuous then
          -- Center across the run of blank cells that carry the same alignment.
          local function continues(j)
            local st = views[j] and views[j].style
            return st and st.halign == "center_continuous"
          end
          while free(hi + 1) and continues(hi + 1) do
            grow_right()
          end
        elseif align == "left" then
          while avail < need and grow_right() do
          end
        elseif align == "right" then
          while avail < need and grow_left() do
          end
        else
          -- Centered text spreads evenly from its own cell: each side needs half the excess.
          local half = math.ceil((need - avail) / 2)
          local right, left = 0, 0
          while right < half do
            local before = avail
            if not grow_right() then
              break
            end
            right = right + (avail - before)
          end
          while left < half do
            local before = avail
            if not grow_left() then
              break
            end
            left = left + (avail - before)
          end
        end
        for j = lo, hi do
          owner[j] = i
        end
      end
    end
  end
  return owner
end

-- (own style, region style) -> own style with the region's fill; weak so styles can go.
local FILL_MEMO = setmetatable({}, { __mode = "k" })
local NO_STYLE = {}

---`own` with the fill of the merged region `region` it belongs to.
local function with_fill(own, region)
  local key = own or NO_STYLE
  local by_region = FILL_MEMO[key]
  if not by_region then
    by_region = setmetatable({}, { __mode = "k" })
    FILL_MEMO[key] = by_region
  end
  local hit = by_region[region]
  if not hit then
    hit = vim.tbl_extend("force", own or {}, { bg = region.bg, pattern = region.pattern })
    by_region[region] = hit
  end
  return hit
end

---Compose one physical line of a row.
---@param spec specio.grid.RowSpec
---@param views (specio.grid.CellView|false)[] what each visible column shows on this line
---@param owner integer[] overflow owners for this line
---@param line integer 0-based line within the row
---@param gutter string
---@param marks specio.grid.Mark[] shared mark list (appended to)
---@return string line, table rects, table spans, integer first_byte
local function compose_line(spec, views, owner, line, gutter, marks)
  local parts, rects, spans = {}, {}, {}
  local pos = 0
  local first_mark = #marks + 1
  local function push(s)
    parts[#parts + 1] = s
    pos = pos + #s
  end
  local function mark(s, e, hl, prio)
    if hl and e > s then
      marks[#marks + 1] = { line = line, s = s, e = e, hl = hl, prio = prio }
    end
  end
  local function last_mark()
    return #marks >= first_mark and marks[#marks] or nil
  end

  push(gutter)
  mark(0, pos, spec.gutter_hl, 105)

  local cols = spec.cols
  local n = #cols
  local blank_run -- end of the last gridline mark while only unstyled blank cells follow it

  -- Merged regions on this line: { id, x, slice, style } per visible column, or false.
  local merges = {}
  if spec.merge then
    for j, col in ipairs(cols) do
      merges[j] = spec.merge(col.index, line) or false
    end
  end
  ---Style a boundary sees on side `j`: the cell's own, with its merged region's fill, since
  ---the anchor's fill covers the whole region while each edge cell keeps its own borders.
  local function side_style(j)
    local v = views[j]
    local own = v and v.style or nil
    local m = merges[j]
    local region = m and m.style
    if not (region and region.bg) or own == region then
      return own
    end
    return with_fill(own, region)
  end

  local function edge(i)
    local e
    if spec.chrome_after and i == spec.chrome_after and i > 0 and i < n then
      e = { glyph = spec.chrome_glyph, kind = "chrome" }
    else
      e = borders.vertical({
        left = side_style(i),
        right = side_style(i + 1),
        gridlines = spec.gridlines,
        unicode = spec.unicode,
      })
    end
    local s = pos
    push(e.glyph)
    local prev = last_mark()
    local extend = blank_run and prev and prev.hl == "SpecioGridLine" and prev.e == blank_run
    if e.kind == "grid" and extend then
      -- Only blank cells since the previous gridline: one mark spans them all, which looks
      -- the same and keeps extmark counts low on empty stretches of the sheet.
      prev.e = pos
    elseif e.kind == "border" then
      mark(s, pos, spec.border_hl and spec.border_hl(e.border) or "SpecioGridBorder", 108)
    elseif e.kind == "grid" then
      mark(s, pos, "SpecioGridLine", 108)
    elseif e.kind == "chrome" then
      mark(s, pos, "SpecioFrozenSeparator", 120)
    elseif e.kind == "fill" and spec.fill_hl then
      mark(s, pos, spec.fill_hl(e.bg), 100)
    end
  end

  local function style_marks(cell, s, e)
    if cell.style and spec.style_hl then
      mark(s, e, spec.style_hl(cell.style), 100)
    end
    if cell.hl then
      mark(s, e, cell.hl, 110)
    end
  end

  local frozen_n = spec.frozen_cols or 0

  edge(0)
  local first_byte = pos
  local i = 1
  while i <= n do
    local o = owner[i]
    local k = i
    local m = merges[i]
    if m then
      -- Visible columns of one merged region form a run, split only at the frozen edge.
      while k < n and merges[k + 1] and merges[k + 1].id == m.id and k ~= frozen_n do
        k = k + 1
      end
    else
      while k < n and owner[k + 1] == o do
        k = k + 1
      end
    end
    local cell = views[o]
    if m then
      blank_run = nil
      local starts, width = {}, 0
      for j = i, k do
        starts[j] = width
        width = width + cols[j].size + ((j < k) and 1 or 0)
      end
      local seg = m.slice(m.x, width)
      local s = pos
      push(seg)
      local offsets = display_offsets(seg)
      for j = i, k do
        local ds, de = starts[j], starts[j] + cols[j].size
        local rect = { s = s + (offsets[ds + 1] or #seg), e = s + (offsets[de + 1] or #seg) }
        rects[cols[j].index] = rect
        spans[cols[j].index] = rect
      end
      -- The region's style (the anchor's): its fill runs through the inner boundaries.
      if m.style and spec.style_hl then
        mark(s, pos, spec.style_hl(m.style), 100)
      end
      if m.hl then
        mark(s, pos, m.hl, 110)
      end
    elseif k == i then
      local col = cols[i]
      local s = pos
      if not cell then
        blank_run = nil
        local fitted = text.fit_cell(spec.loading_text, col.size, "left", spec.ellipsis, false)
        push(fitted)
        mark(s, pos, "SpecioLoading", 110)
      else
        local fitted, truncated = fit(cell, col.size, spec.ellipsis, spec.hash_numbers)
        local last = last_mark()
        local quiet = cell.text == "" and not cell.style and not cell.hl
        push(fitted)
        style_marks(cell, s, pos)
        if quiet and last and last.hl == "SpecioGridLine" and last.e == s then
          blank_run = s
        else
          blank_run = nil
        end
        if truncated and #fitted >= #spec.ellipsis then
          mark(pos - #spec.ellipsis, pos, "SpecioCellTruncated", 115)
        end
      end
      rects[col.index] = { s = s, e = pos }
      spans[col.index] = rects[col.index]
    else
      -- Overflowing text painted across columns i..k, inner boundaries included.
      blank_run = nil
      local starts, width = {}, 0
      for j = i, k do
        starts[j] = width
        width = width + cols[j].size + ((j < k) and 1 or 0)
      end
      local indent = (cell.style and cell.style.indent) or 0
      local align = M.align_of(cell)
      local body, truncated = cell.text, false
      if dwidth(body) + indent > width then
        local room = math.max(0, width - indent)
        if align == "right" then
          body, truncated = truncate_left(body, room, spec.ellipsis)
        else
          body, truncated = text.truncate_display(body, room, spec.ellipsis)
        end
      end
      local tw = dwidth(body) + indent
      local lead
      if align == "right" then
        lead = width - tw
      elseif align == "center" then
        local center = starts[o] + cols[o].size / 2
        if cell.style and cell.style.halign == "center_continuous" then
          center = width / 2
        end
        lead = math.max(0, math.min(width - tw, math.floor(center - tw / 2 + 0.5)))
      else
        lead = 0
      end
      local seg = string.rep(" ", lead)
        .. ((align == "right") and body or (string.rep(" ", indent) .. body))
        .. ((align == "right") and string.rep(" ", indent) or "")
      seg = seg .. string.rep(" ", math.max(0, width - dwidth(seg)))
      local s = pos
      push(seg)
      local offsets = display_offsets(seg)
      for j = i, k do
        local ds, de = starts[j], starts[j] + cols[j].size
        local rs, re = offsets[ds + 1] or #seg, offsets[de + 1] or #seg
        rects[cols[j].index] = { s = s + rs, e = s + re }
      end
      spans[cols[o].index] = { s = s, e = pos }
      -- The owner's style colors the whole run; a blank neighbour's own fill shows through.
      style_marks(cell, s, pos)
      for j = i, k do
        local w = views[j]
        if j ~= o and w and w.style and spec.style_hl then
          local r = rects[cols[j].index]
          mark(r.s, r.e, spec.style_hl(w.style), 101)
        end
      end
      if truncated and #seg >= #spec.ellipsis then
        if align == "right" then
          local head = s + (offsets[lead + 1] or 0)
          mark(head, head + #spec.ellipsis, "SpecioCellTruncated", 115)
        else
          local tail = s + (offsets[lead + tw + 1] or #seg)
          mark(tail - #spec.ellipsis, tail, "SpecioCellTruncated", 115)
        end
      end
    end
    edge(k)
    i = k + 1
  end

  return table.concat(parts), rects, spans, first_byte
end

local VALIGN_TOP = { top = true, justify = true, distributed = true }

---First line (1-based) of `n` content lines in a row of `height` lines.
local function vertical_offset(style, n, height)
  local v = style and style.valign
  if VALIGN_TOP[v or ""] then
    return 1
  elseif v == "center" then
    return math.floor((height - n) / 2) + 1
  end
  return height - n + 1 -- Excel's default is bottom
end

---Whether `cell` wraps in this row.
local function wraps(spec, cell)
  return spec.wrap ~= false
    and cell
    and cell.style
    and cell.style.wrap
    and cell.kind == "string"
    and cell.text ~= ""
end

---Compose one logical row on `spec.height` lines (1 by default).
---@param spec specio.grid.RowSpec
---@return specio.grid.ComposedRow
function M.row(spec)
  local cols = spec.cols
  local views = {}
  for i, col in ipairs(cols) do
    views[i] = spec.cell(col.index) or false
  end
  local owner = plan_overflow(spec, views)
  local height = math.max(1, spec.height or 1)
  local marks = {}

  if height == 1 then
    local per_line = views
    for i, v in ipairs(views) do
      if wraps(spec, v) then
        -- A one-line wrapped cell shows its first line and marks the rest as cut.
        local width = math.max(1, cols[i].size - ((v.style and v.style.indent) or 0))
        local lines = M.wrap_lines(spec, v, width, 2)
        if per_line == views then
          per_line = vim.list_extend({}, views)
        end
        per_line[i] = vim.tbl_extend("force", v, { text = lines[1], truncated = #lines > 1 })
      end
    end
    local line, rects, spans, first_byte = compose_line(spec, per_line, owner, 0, spec.gutter, marks)
    return {
      lines = { line },
      marks = marks,
      rects = rects,
      spans = spans,
      line_rects = { rects },
      line_spans = { spans },
      first_byte = first_byte,
    }
  end

  -- What each column shows on each line.
  local grid = {}
  local text_line = {}
  for l = 1, height do
    grid[l] = {}
  end
  for i, v in ipairs(views) do
    if not v then
      for l = 1, height do
        grid[l][i] = (l == 1) and false or { text = "", kind = "blank" }
      end
    elseif wraps(spec, v) then
      local width = math.max(1, cols[i].size - ((v.style and v.style.indent) or 0))
      local lines = M.wrap_lines(spec, v, width, height + 1)
      local shown = math.min(#lines, height)
      local first = vertical_offset(v.style, shown, height)
      for l = 1, height do
        local k = l - first + 1
        local piece = (k >= 1 and k <= shown) and lines[k] or ""
        grid[l][i] = {
          text = piece,
          kind = "string",
          style = v.style,
          hl = v.hl,
          truncated = k == shown and #lines > height,
        }
      end
      text_line[i] = first
    else
      local at = vertical_offset(v.style, 1, height)
      text_line[i] = at
      for l = 1, height do
        grid[l][i] = (l == at) and v or { text = "", kind = "blank", style = v.style }
      end
    end
  end

  local blank_gutter = string.rep(" ", #spec.gutter)
  local out = {
    lines = {},
    marks = marks,
    line_rects = {},
    line_spans = {},
  }
  for l = 1, height do
    -- Overflow runs live on their owner's text line; elsewhere every cell stands alone.
    local own = {}
    for i = 1, #cols do
      local o = owner[i]
      own[i] = (o ~= i and text_line[o] == l) and o or i
    end
    local line, rects, spans, first_byte =
      compose_line(spec, grid[l], own, l - 1, (l == 1) and spec.gutter or blank_gutter, marks)
    out.lines[l] = line
    out.line_rects[l] = rects
    out.line_spans[l] = spans
    out.first_byte = out.first_byte or first_byte
  end
  out.rects = out.line_rects[1]
  out.spans = out.line_spans[1]
  return out
end

---Wrapped lines of a cell: `spec.wrap_lines` when given (the view memoizes), else computed.
---@return string[]
function M.wrap_lines(spec, cell, width, max_lines)
  if spec.wrap_lines then
    return spec.wrap_lines(cell, width, max_lines)
  end
  return wrap.lines(cell.wrap_text or cell.text, width, max_lines)
end

---Compose the column-letter header aligned with `M.row` output.
---@param cols specio.grid.Col[]
---@param gutter string blank gutter of the same width as row gutters
---@param letters fun(abs_col: integer): string
---@param active_col integer|nil absolute column of the cursor
---@param opts? { chrome_after?: integer, chrome_glyph?: string, more_left?: string }
---@return string line, specio.grid.Mark[] marks one per column, in order, then chrome marks
function M.header(cols, gutter, letters, active_col, opts)
  local chrome_after = opts and opts.chrome_after
  local more_left = opts and opts.more_left
  local parts, marks, extra = { gutter }, {}, {}
  local pos = #gutter
  -- When scrolled right without a frozen band, `◀` sits in the boundary left of the first column.
  if more_left and not chrome_after and #cols > 0 then
    parts[#parts + 1] = more_left
    extra[#extra + 1] = { line = 0, s = pos, e = pos + #more_left, hl = "SpecioStatus", prio = 118 }
    pos = pos + #more_left
  else
    parts[#parts + 1] = " "
    pos = pos + 1
  end
  for i, col in ipairs(cols) do
    local label = letters(col.index)
    local fitted = text.fit_cell(label, col.size, "center", "", false)
    local col_s = pos
    -- With frozen columns, `◀` takes the leading cell of the first scrolling header so column
    -- alignment never shifts; skip if the column is too narrow to hold both indicator and letter.
    if more_left and chrome_after and i == chrome_after + 1 then
      local lw = dwidth(more_left)
      if col.size >= lw + dwidth(label) then
        fitted = more_left .. text.fit_cell(label, col.size - lw, "center", "", false)
        extra[#extra + 1] = { line = 0, s = col_s, e = col_s + #more_left, hl = "SpecioStatus", prio = 118 }
      end
    end
    local hl = (col.index == active_col) and "SpecioColumnHeaderActive" or "SpecioHeader"
    marks[#marks + 1] = { line = 0, s = col_s, e = col_s + #fitted, hl = hl, prio = 115 }
    parts[#parts + 1] = fitted
    pos = col_s + #fitted
    local gap = " "
    if chrome_after and i == chrome_after and i < #cols then
      gap = opts.chrome_glyph
      extra[#extra + 1] = { line = 0, s = pos, e = pos + #gap, hl = "SpecioFrozenSeparator", prio = 120 }
    end
    parts[#parts + 1] = gap
    pos = pos + #gap
  end
  for _, m in ipairs(extra) do
    marks[#marks + 1] = m
  end
  return table.concat(parts), marks
end

return M
