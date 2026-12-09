---Pure one-dimensional grid geometry shared by the Workbook and Table views (ADR-009, design §6).
---
---An axis is a run of `count` tracks (rows or columns) indexed from 0. Track `i` is `size(i)`
---terminal cells wide, consecutive tracks are `gap` cells apart, and `avail` cells are on
---screen. The first shown track is always shown, even when it alone is wider than `avail`; it
---is then clipped, but never below `min_size`. This module never touches Neovim, so its tests
---need no editor.
local M = {}

---@class specio.grid.Axis
---@field count integer number of tracks
---@field size fun(i: integer): integer display width of track `i`
---@field gap integer cells between consecutive tracks
---@field avail integer cells available on screen
---@field min_size? integer narrowest a clipped first track is drawn (default 1)

---@class specio.grid.ShownTrack
---@field index integer 0-based track index
---@field size integer drawn width; smaller than `size(index)` only for a clipped first track

---Clamp `cursor` into the axis and scroll `offset` so the cursor is visible, on an axis where
---every track is one cell and `span` cells are on screen (rows).
---@param count integer
---@param cursor integer
---@param offset integer
---@param span integer
---@return integer cursor, integer offset
function M.follow_uniform(count, cursor, offset, span)
  if count == 0 then
    return 0, 0
  end
  cursor = math.max(0, math.min(count - 1, cursor))
  if cursor < offset then
    offset = cursor
  elseif cursor >= offset + span then
    offset = cursor - span + 1
  end
  offset = math.max(0, math.min(math.max(0, count - span), offset))
  return cursor, offset
end

---Clamp `cursor` into the axis and scroll `offset` as little as possible so that the tracks
---from `offset` through `cursor` fit on screen. Scrolling left puts the cursor first; scrolling
---right keeps it last. Cost is bounded by the number of tracks on screen.
---@param axis specio.grid.Axis
---@param cursor integer
---@param offset integer
---@return integer cursor, integer offset
function M.follow(axis, cursor, offset)
  if axis.count == 0 then
    return 0, 0
  end
  cursor = math.max(0, math.min(axis.count - 1, cursor))
  if cursor < offset then
    return cursor, cursor
  end
  -- Widen leftwards from the cursor until the next track would not fit, but never past the
  -- current offset. Fitting is monotone (dropping the leftmost track never needs more room),
  -- so this lands on the smallest offset >= the current one that shows the cursor.
  local o = cursor
  local used = axis.size(cursor)
  while o > offset do
    local need = axis.size(o - 1) + axis.gap
    if used + need > axis.avail then
      break
    end
    used = used + need
    o = o - 1
  end
  return cursor, o
end

---Tracks drawn when the screen starts at `offset`: every track that fits whole, and the first
---one always (clipped to `avail` if needed).
---@param axis specio.grid.Axis
---@param offset integer
---@return specio.grid.ShownTrack[]
function M.visible(axis, offset)
  local shown = {}
  local used = 0
  local min_size = axis.min_size or 1
  for i = offset, axis.count - 1 do
    local w = axis.size(i)
    local gap = (#shown == 0) and 0 or axis.gap
    if #shown > 0 and used + gap + w > axis.avail then
      break
    end
    local drawn = math.min(w, math.max(min_size, axis.avail - used - gap))
    shown[#shown + 1] = { index = i, size = drawn }
    used = used + gap + drawn
  end
  return shown
end

---Scroll one screen forward: the first track that does not fit after `offset` becomes both the
---new offset and the cursor. When everything fits, the cursor still advances one track.
---@param axis specio.grid.Axis
---@param cursor integer
---@param offset integer
---@return integer cursor, integer offset
function M.page_forward(axis, cursor, offset)
  local used = 0
  local next_i = offset
  for i = offset, axis.count - 1 do
    local w = axis.size(i)
    local need = (i == offset) and w or (axis.gap + w)
    if i > offset and used + need > axis.avail then
      next_i = i
      break
    end
    used = used + need
    next_i = i
  end
  if next_i <= cursor then
    next_i = math.min(axis.count - 1, cursor + 1)
  end
  return next_i, next_i
end

---Scroll one screen back: the leftmost track of the screen that ends just before `offset`
---becomes both the new offset and the cursor.
---@param axis specio.grid.Axis
---@param offset integer
---@return integer cursor, integer offset
function M.page_back(axis, offset)
  local used = 0
  local prev = math.max(0, offset - 1)
  for i = offset - 1, 0, -1 do
    local w = axis.size(i)
    local need = (i == offset - 1) and w or (axis.gap + w)
    if i < offset - 1 and used + need > axis.avail then
      break
    end
    used = used + need
    prev = i
  end
  return prev, prev
end

---Tracks to keep loaded around a uniform viewport: the `span` on screen plus `overscan` on
---each side, clamped to the axis.
---@param count integer
---@param offset integer
---@param span integer
---@param overscan integer
---@return integer first, integer last (last < first when the axis is empty)
function M.overscan_range(count, offset, span, overscan)
  return math.max(0, offset - overscan), math.min(count - 1, offset + span - 1 + overscan)
end

return M
