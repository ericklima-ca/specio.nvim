---Pure one-dimensional grid geometry shared by the Workbook and Table views (ADR-008, design §6).
---
---An axis is a run of `count` tracks (rows or columns) indexed from 0. Track `i` is `size(i)`
---terminal cells wide, consecutive tracks are `gap` cells apart, and `avail` cells are on
---screen. The first shown track is always shown, even when it alone is wider than `avail`; it
---is then clipped, but never below `min_size`. A track of size 0 is hidden: it takes no room and
---no gap, and is never shown. This module never touches Neovim, so its tests need no editor.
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
  local shown = used > 0
  while o > offset do
    local w = axis.size(o - 1)
    local need = (w == 0) and 0 or (w + (shown and axis.gap or 0))
    if need > 0 and used + need > axis.avail then
      break
    end
    used = used + need
    shown = shown or w > 0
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
    if w > 0 then
      local gap = (#shown == 0) and 0 or axis.gap
      if #shown > 0 and used + gap + w > axis.avail then
        break
      end
      local drawn = math.min(w, math.max(min_size, axis.avail - used - gap))
      shown[#shown + 1] = { index = i, size = drawn }
      used = used + gap + drawn
    end
  end
  return shown
end

---Keep `cursor` on screen when rows have different heights (in lines): scroll down only as
---far as needed for the cursor row to fit below `offset`, and up to the cursor when it is
---above. A row taller than the screen is shown from its top. Hidden rows have height 0;
---`prev(r)`, when given, returns the shown row before `r` so hidden runs are skipped whole.
---Work is bounded by the rows on one screen.
---@param count integer
---@param cursor integer
---@param offset integer
---@param span integer lines on screen
---@param height fun(row: integer): integer
---@param prev? fun(row: integer): integer
---@return integer cursor, integer offset
function M.follow_variable(count, cursor, offset, span, height, prev)
  if count <= 0 then
    return 0, 0
  end
  cursor = math.max(0, math.min(count - 1, cursor))
  offset = math.max(0, math.min(count - 1, offset))
  if cursor < offset then
    return cursor, cursor
  end
  -- Walk up from the cursor while rows fit, stopping at the current offset: that is the
  -- smallest offset >= the current one that still shows the cursor.
  local used = height(cursor)
  local o = cursor
  while o > offset do
    local p = prev and prev(o) or (o - 1)
    if p < offset then
      o = offset -- only hidden rows between: nothing more to fit
      break
    end
    local h = height(p)
    if used + h > span then
      break
    end
    used = used + h
    o = p
  end
  return cursor, o
end

---Move `cursor` by `delta` shown tracks, skipping hidden (size 0) ones. Stops at the last
---shown track in that direction; stays put when there is none.
---@param axis specio.grid.Axis
---@param cursor integer
---@param delta integer
---@return integer
function M.step(axis, cursor, delta)
  local dir = delta < 0 and -1 or 1
  local remaining = math.abs(delta)
  local best = cursor
  local i = cursor
  while remaining > 0 do
    i = i + dir
    if i < 0 or i >= axis.count then
      break
    end
    if axis.size(i) > 0 then
      best = i
      remaining = remaining - 1
    end
  end
  return best
end

---Nearest shown track at or after `index` (then before it), or `index` when none is shown.
---@param axis specio.grid.Axis
---@param index integer
---@return integer
function M.nearest_shown(axis, index)
  if axis.count == 0 then
    return 0
  end
  index = math.max(0, math.min(axis.count - 1, index))
  for i = index, axis.count - 1 do
    if axis.size(i) > 0 then
      return i
    end
  end
  for i = index - 1, 0, -1 do
    if axis.size(i) > 0 then
      return i
    end
  end
  return index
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
    if w > 0 then
      local need = (used == 0) and w or (axis.gap + w)
      if used > 0 and used + need > axis.avail then
        next_i = i
        break
      end
      used = used + need
    end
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
    if w > 0 then
      local need = (used == 0) and w or (axis.gap + w)
      if used > 0 and used + need > axis.avail then
        break
      end
      used = used + need
    end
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
