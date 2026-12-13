local h = require("tests.lua.harness")
local axis = require("specio.ui.grid.axis")

-- Reference implementations: the column algorithms as the Workbook and Table views carried them
-- before ADR-008 slice A2, kept verbatim (modulo naming) so the extracted module is checked
-- against the behavior the render goldens pin.
local ref = {}

function ref.follow(a, cursor, offset)
  if a.count == 0 then
    return 0, 0
  end
  cursor = math.max(0, math.min(a.count - 1, cursor))
  if cursor < offset then
    offset = cursor
  end
  while offset < cursor do
    local used = 0
    local fits = false
    for c = offset, a.count - 1 do
      local w = a.size(c)
      local need = (c == offset) and w or (a.gap + w)
      if c > offset and used + need > a.avail then
        break
      end
      used = used + need
      if c == cursor then
        fits = true
        break
      end
    end
    if fits then
      break
    end
    offset = offset + 1
  end
  return cursor, offset
end

function ref.visible(a, offset)
  local shown, used = {}, 0
  for c = offset, a.count - 1 do
    local w = a.size(c)
    local gap = (#shown == 0) and 0 or a.gap
    if #shown > 0 and used + gap + w > a.avail then
      break
    end
    local fitted = math.min(w, math.max(a.min_size, a.avail - used - gap))
    shown[#shown + 1] = { index = c, size = fitted }
    used = used + gap + fitted
  end
  return shown
end

function ref.page_forward(a, cursor, offset)
  local used = 0
  local next_c = offset
  for c = offset, a.count - 1 do
    local w = a.size(c)
    local need = (c == offset) and w or (a.gap + w)
    if c > offset and used + need > a.avail then
      next_c = c
      break
    end
    used = used + need
    next_c = c
  end
  if next_c <= cursor then
    next_c = math.min(a.count - 1, cursor + 1)
  end
  return next_c, math.min(next_c, offset + math.max(1, next_c - offset))
end

function ref.page_back(a, offset)
  local used = 0
  local prev = math.max(0, offset - 1)
  for c = offset - 1, 0, -1 do
    local w = a.size(c)
    local need = (c == offset - 1) and w or (a.gap + w)
    if c < offset - 1 and used + need > a.avail then
      break
    end
    used = used + need
    prev = c
  end
  return prev, prev
end

---A deterministic pseudo-random axis (LCG, so failures reproduce without math.random state).
local function make_axis(seed)
  local state = seed
  local function rnd(n)
    state = (state * 1103515245 + 12345) % 2147483648
    return state % n
  end
  local count = rnd(40)
  local sizes = {}
  for i = 0, count - 1 do
    -- Mostly ordinary widths, sometimes one wider than the screen.
    sizes[i] = (rnd(10) == 0) and (50 + rnd(80)) or (1 + rnd(30))
  end
  return {
    count = count,
    size = function(i)
      return sizes[i]
    end,
    gap = rnd(3),
    avail = 10 + rnd(90),
    min_size = 1 + rnd(8),
  }, rnd
end

local function same_tracks(a, b)
  if #a ~= #b then
    return false
  end
  for i = 1, #a do
    if a[i].index ~= b[i].index or a[i].size ~= b[i].size then
      return false
    end
  end
  return true
end

h.describe("specio.ui.grid.axis", function()
  h.it("follow_uniform clamps the cursor and keeps it inside the span", function()
    h.assert.eq({ axis.follow_uniform(0, 5, 3, 10) }, { 0, 0 })
    h.assert.eq({ axis.follow_uniform(100, 150, 0, 10) }, { 99, 90 })
    h.assert.eq({ axis.follow_uniform(100, 5, 20, 10) }, { 5, 5 })
    h.assert.eq({ axis.follow_uniform(100, 25, 20, 10) }, { 25, 20 })
    h.assert.eq({ axis.follow_uniform(100, 30, 20, 10) }, { 30, 21 })
    h.assert.eq({ axis.follow_uniform(5, 2, 4, 10) }, { 2, 0 }, "short axis never scrolls")
    h.assert.eq({ axis.follow_uniform(100, -3, 0, 10) }, { 0, 0 })
  end)

  h.it("follow keeps the cursor on screen with the least scrolling", function()
    local a = {
      count = 6,
      size = function()
        return 10
      end,
      gap = 2,
      avail = 34, -- three tracks: 10 + 12 + 12
    }
    h.assert.eq({ axis.follow(a, 2, 0) }, { 2, 0 }, "already visible")
    h.assert.eq({ axis.follow(a, 3, 0) }, { 3, 1 }, "scroll right keeps the cursor last")
    h.assert.eq({ axis.follow(a, 5, 0) }, { 5, 3 })
    h.assert.eq({ axis.follow(a, 1, 3) }, { 1, 1 }, "scroll left puts the cursor first")
    h.assert.eq({ axis.follow(a, 9, 0) }, { 5, 3 }, "cursor clamped to the last track")
    h.assert.eq({ axis.follow({ count = 0, size = a.size, gap = 2, avail = 34 }, 4, 2) }, { 0, 0 })
    local wide = {
      count = 3,
      size = function()
        return 100
      end,
      gap = 2,
      avail = 34,
    }
    h.assert.eq({ axis.follow(wide, 2, 0) }, { 2, 2 }, "an over-wide cursor track is shown alone")
  end)

  h.it("visible shows whole tracks and clips only an over-wide first track", function()
    local sizes = { [0] = 8, 40, 5 }
    local a = {
      count = 3,
      size = function(i)
        return sizes[i]
      end,
      gap = 2,
      avail = 30,
      min_size = 4,
    }
    h.assert.eq(axis.visible(a, 0), { { index = 0, size = 8 } }, "track 1 does not fit whole")
    h.assert.eq(axis.visible(a, 1), { { index = 1, size = 30 } }, "first track clipped to avail")
    h.assert.eq(axis.visible(a, 2), { { index = 2, size = 5 } })
    h.assert.eq(axis.visible(a, 3), {})
  end)

  h.it("page_forward and page_back move by one screen", function()
    local a = {
      count = 10,
      size = function()
        return 10
      end,
      gap = 2,
      avail = 34,
    }
    h.assert.eq({ axis.page_forward(a, 0, 0) }, { 3, 3 })
    h.assert.eq({ axis.page_forward(a, 8, 7) }, { 9, 9 }, "last screen still advances the cursor")
    h.assert.eq({ axis.page_forward(a, 9, 9) }, { 9, 9 }, "stops at the last track")
    h.assert.eq({ axis.page_back(a, 6) }, { 3, 3 })
    h.assert.eq({ axis.page_back(a, 2) }, { 0, 0 })
    h.assert.eq({ axis.page_back(a, 0) }, { 0, 0 })
  end)

  h.it("overscan_range pads the span and clamps to the axis", function()
    h.assert.eq({ axis.overscan_range(1000, 50, 20, 20) }, { 30, 89 })
    h.assert.eq({ axis.overscan_range(1000, 5, 20, 20) }, { 0, 44 })
    h.assert.eq({ axis.overscan_range(30, 10, 20, 20) }, { 0, 29 })
  end)

  h.it("matches the pre-extraction view algorithms on 3000 random axes", function()
    for seed = 1, 3000 do
      local a, rnd = make_axis(seed)
      local offset = a.count > 0 and rnd(a.count) or 0
      local cursor = rnd(a.count + 5) - 2
      local ctx = string.format("seed %d", seed)

      h.assert.eq({ axis.follow(a, cursor, offset) }, { ref.follow(a, cursor, offset) }, ctx)
      h.assert.truthy(same_tracks(axis.visible(a, offset), ref.visible(a, offset)), ctx)
      if a.count > 0 then
        local c = math.max(offset, math.min(a.count - 1, cursor))
        local fwd, ref_fwd = { axis.page_forward(a, c, offset) }, { ref.page_forward(a, c, offset) }
        h.assert.eq(fwd, ref_fwd, "forward " .. ctx)
        h.assert.eq({ axis.page_back(a, offset) }, { ref.page_back(a, offset) }, "back " .. ctx)
      end
    end
  end)

  h.it("hidden (size 0) tracks take no room, are never shown and are stepped over", function()
    local sizes = { [0] = 3, 0, 0, 4, 0, 2 }
    local a = {
      count = 6,
      size = function(i)
        return sizes[i]
      end,
      gap = 1,
      avail = 9,
    }
    local shown = axis.visible(a, 0)
    h.assert.eq(#shown, 2, "hidden tracks are skipped without consuming gaps")
    h.assert.eq({ shown[1].index, shown[2].index }, { 0, 3 })
    h.assert.eq(axis.step(a, 0, 1), 3)
    h.assert.eq(axis.step(a, 3, 1), 5)
    h.assert.eq(axis.step(a, 5, 1), 5, "stays on the last shown track")
    h.assert.eq(axis.step(a, 5, -2), 0)
    h.assert.eq(axis.nearest_shown(a, 1), 3)
    h.assert.eq(axis.nearest_shown(a, 4), 5)
    -- Cursor on 5 from offset 0: 3 + 1 + 4 + 1 + 2 = 11 > 9, so track 0 scrolls off. Hidden
    -- tracks are free, so the smallest offset that shows the cursor is hidden track 1.
    h.assert.eq({ axis.follow(a, 5, 0) }, { 5, 1 })
    h.assert.eq(axis.visible(a, 1)[1].index, 3)
    h.assert.eq({ axis.page_forward(a, 0, 0) }, { 5, 5 })
  end)

  h.it("follow_variable keeps tall rows on screen with the least scrolling", function()
    local heights = { [0] = 1, 3, 1, 4, 1, 1 }
    local function hf(r)
      return heights[r] or 1
    end
    h.assert.eq({ axis.follow_variable(6, 2, 0, 5, hf) }, { 2, 0 }, "1 + 3 + 1 fits in 5")
    h.assert.eq({ axis.follow_variable(6, 3, 0, 5, hf) }, { 3, 2 }, "1 + 4 needs offset 2")
    h.assert.eq({ axis.follow_variable(6, 3, 0, 3, hf) }, { 3, 3 }, "a row taller than the screen")
    h.assert.eq({ axis.follow_variable(6, 1, 3, 5, hf) }, { 1, 1 }, "up to the cursor")
    h.assert.eq({ axis.follow_variable(6, 9, 0, 5, hf) }, { 5, 4 }, "clamped to the last row")
    h.assert.eq({ axis.follow_variable(0, 3, 2, 5, hf) }, { 0, 0 })
    local calls = 0
    axis.follow_variable(1000000, 999999, 0, 40, function()
      calls = calls + 1
      return 1
    end)
    h.assert.truthy(calls <= 80, "measures about one screen of rows, not the sheet")
  end)

  h.it("follow_variable skips hidden runs through prev, without walking them", function()
    -- Rows 2..999998 hidden: rows 0, 1 and 999999 are all that show.
    local function hidden(r)
      return r >= 2 and r <= 999998
    end
    local calls = 0
    local function hf(r)
      calls = calls + 1
      return hidden(r) and 0 or 1
    end
    local function prev(r)
      local p = r - 1
      if hidden(p) then
        p = 1
      end
      return p
    end
    h.assert.eq({ axis.follow_variable(1000000, 999999, 0, 5, hf, prev) }, { 999999, 0 }, "all three fit")
    h.assert.truthy(calls < 10)
    h.assert.eq({ axis.follow_variable(1000000, 999999, 0, 2, hf, prev) }, { 999999, 1 })
  end)
end)
