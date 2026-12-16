---Pure border and gridline resolution for the spreadsheet grid (ADR-008, design §7.2).
---
---Each column boundary is one terminal column. It shows exactly one thing, by priority:
---viewer chrome, an explicit source border, overflowing text (decided by the compositor),
---a fill shared by both neighbors, a gridline, or a space. Horizontal borders never add lines:
---they become underline attributes on the cell's last line.
local M = {}

-- Heavier styles win a shared edge; a deterministic simplification of Excel's precedence.
local WEIGHT = {
  hair = 0,
  thin = 1,
  dotted = 2,
  dashed = 2,
  dash_dot = 2,
  dash_dot_dot = 2,
  medium_dashed = 3,
  medium_dash_dot = 3,
  medium_dash_dot_dot = 3,
  slant_dash_dot = 3,
  medium = 4,
  thick = 5,
  double = 6,
}

local DASHED = {
  dashed = true,
  dash_dot = true,
  dash_dot_dot = true,
  medium_dashed = true,
  medium_dash_dot = true,
  medium_dash_dot_dot = true,
  slant_dash_dot = true,
}

---@param style string|nil
---@return integer
function M.weight(style)
  return WEIGHT[style or ""] or 1
end

---Resolve the edge shared by two cells: the left cell's right border and the right cell's
---left border (or the upper cell's bottom and the lower cell's top). The heavier style wins;
---on a tie the first (left or upper) edge is kept.
---@param a table|nil BorderEdge { style, color? }
---@param b table|nil BorderEdge
---@return table|nil
function M.resolve(a, b)
  if a and b then
    return (M.weight(b.style) > M.weight(a.style)) and b or a
  end
  return a or b
end

---Whether box-drawing glyphs can be used: icons on, and not `ambiwidth=double` (where they
---would take two cells and break alignment).
---@param icons boolean
---@return boolean
function M.unicode_ok(icons)
  return require("specio.ui.icons").unicode(icons) and vim.o.ambiwidth ~= "double"
end

---Vertical glyph for a border style.
---@param style string
---@param unicode boolean
---@return string
function M.vertical_glyph(style, unicode)
  if not unicode then
    return (DASHED[style] or style == "dotted") and ":" or "|"
  end
  if style == "double" then
    return "║"
  elseif style == "medium" or style == "thick" then
    return "┃"
  elseif style == "dotted" then
    return "┊"
  elseif DASHED[style] then
    return "┆"
  end
  return "│"
end

---Underline attribute standing in for a horizontal border style.
---@param style string
---@return "underline"|"underdouble"|"underdashed"|"underdotted"
function M.underline_attr(style)
  if style == "double" then
    return "underdouble"
  elseif style == "dotted" then
    return "underdotted"
  elseif DASHED[style] then
    return "underdashed"
  end
  return "underline"
end

---Horizontal border runs along one edge between two rows (design §7.2). For each visible
---column the edge is the upper cell's bottom border, else the lower cell's top border, the
---heavier when both are set. Neighbouring columns with the same border join into one run, so
---a ruled table reads as one line across the boundary columns.
---@param n integer visible columns
---@param upper fun(i: integer): table|nil style of the cell above the edge in column i
---@param lower fun(i: integer): table|nil style of the cell below the edge in column i
---@param rect fun(i: integer): { s: integer, e: integer }|nil bytes to underline in column i
---@return { s: integer, e: integer, edge: table }[]
function M.horizontal_runs(n, upper, lower, rect)
  local runs = {}
  local cur, cur_key
  for i = 1, n do
    local up, down = upper(i), lower(i)
    local edge = M.resolve(up and up.border_bottom, down and down.border_top)
    local r = rect(i)
    local key = edge and r and (edge.style .. "|" .. tostring(edge.color)) or nil
    if key and key == cur_key then
      cur.e = r.e
    else
      cur, cur_key = nil, nil
      if key then
        cur = { s = r.s, e = r.e, edge = edge }
        cur_key = key
        runs[#runs + 1] = cur
      end
    end
  end
  return runs
end

---@param unicode boolean
---@return string
function M.gridline_glyph(unicode)
  return unicode and "│" or "|"
end

---@class specio.grid.EdgeInput
---@field chrome? string viewer glyph that overrides everything (frozen-pane separator)
---@field left? table PresentationStyle of the cell left of the boundary
---@field right? table PresentationStyle of the cell right of the boundary
---@field gridlines boolean
---@field unicode boolean

---@class specio.grid.Edge
---@field glyph string one display cell
---@field kind "chrome"|"border"|"fill"|"grid"|"space"
---@field border? table the winning BorderEdge, for `kind == "border"`
---@field bg? string the shared fill color, for `kind == "fill"`

---Decide what a vertical boundary shows (overflowing text is handled by the compositor).
---@param e specio.grid.EdgeInput
---@return specio.grid.Edge
function M.vertical(e)
  if e.chrome then
    return { glyph = e.chrome, kind = "chrome" }
  end
  local border = M.resolve(e.left and e.left.border_right, e.right and e.right.border_left)
  if border then
    return { glyph = M.vertical_glyph(border.style, e.unicode), kind = "border", border = border }
  end
  local lbg = e.left and e.left.bg
  local rbg = e.right and e.right.bg
  if lbg and lbg == rbg then
    return { glyph = " ", kind = "fill", bg = lbg }
  end
  -- A fill covers the gridline on its own edges, as in Excel.
  if e.gridlines and not lbg and not rbg then
    return { glyph = M.gridline_glyph(e.unicode), kind = "grid" }
  end
  return { glyph = " ", kind = "space" }
end

return M
