local bit = require("bit")
local text = require("specio.utils.text")

local M = {}
local width = vim.api.nvim_strwidth

function M.clean(value)
  return (tostring(value):gsub("%c", " "))
end

function M.width(row)
  local result = 0
  for _, part in ipairs(row) do result = result + width(part[1]) end
  return result
end

function M.clip(row, cells, ellipsis)
  local result = {}
  for _, part in ipairs(row) do
    if cells <= 0 then break end
    local value = text.truncate_display(M.clean(part[1]), cells, ellipsis)
    result[#result + 1] = { value, part[2], part[3] }
    cells = cells - width(value)
  end
  return result
end

function M.join(left, right, left_width, total, ellipsis)
  local row = M.clip(left, left_width, ellipsis)
  row[#row + 1] = { string.rep(" ", math.max(0, left_width - M.width(row) + 2)) }
  vim.list_extend(row, M.clip(right, total - left_width - 2, ellipsis))
  return row
end

function M.pad(row, cells, ellipsis)
  local result = M.clip(row, cells, ellipsis)
  local rest = cells - M.width(result)
  if rest > 0 then result[#result + 1] = { string.rep(" ", rest) } end
  return result
end

function M.align(left, right, cells, ellipsis)
  local right_width = M.width(right)
  if right_width == 0 or right_width + 6 > cells then
    return M.clip(left, cells, ellipsis)
  end
  local out = M.pad(left, cells - right_width - 1, ellipsis)
  out[#out + 1] = { " " }
  return vim.list_extend(out, right)
end

function M.slots(count, room)
  local slots = {}
  for i = 1, count do
    local from = math.floor((i - 1) * room / count)
    local to = math.floor(i * room / count)
    local bar_width = math.min(2, math.max(1, math.floor((to - from) / 3)))
    slots[i] = { from = from, to = to, center = math.floor((from + to - 1) / 2), bar_width = bar_width }
  end
  return slots
end

local function count_scale(peak)
  if peak <= 4 then return math.max(1, peak), 1 end
  local unit = 10 ^ math.floor(math.log10(peak / 3))
  local ratio = peak / (unit * 3)
  local step = math.max(1, (ratio <= 1 and 1 or ratio <= 2 and 2 or ratio <= 5 and 5 or 10) * unit)
  return math.ceil(peak / step) * step, step
end

---Segments are ordered from bottom to top and carry a count, highlight, and optional glyph.
function M.bars(bars, room, height, unicode)
  local peak = 0
  for _, bar in ipairs(bars) do
    local count = 0
    for _, series in ipairs(bar) do count = count + series[1] end
    peak = math.max(peak, count)
  end
  local ceiling, step = count_scale(peak)
  local ticks = {}
  for value = step, ceiling, step do
    ticks[height - math.ceil(height * (value / ceiling)) + 1] = value
  end
  local slots = M.slots(#bars, room)
  local rows = {}
  for y = height, 1, -1 do
    local row = {}
    local grid = ticks[height - y + 1]
    local ground = grid and (unicode and "╌" or "-") or " "
    for i, bar in ipairs(bars) do
      local total, hl, glyph = 0, nil, nil
      for _, series in ipairs(bar) do
        local previous = total
        total = total + series[1]
        if total > previous and y > math.ceil(height * (previous / ceiling))
            and y <= math.ceil(height * (total / ceiling)) then
          hl, glyph = series[2], series[3]
        end
      end
      local slot = slots[i]
      local pad = math.floor((slot.to - slot.from - slot.bar_width) / 2)
      if hl then
        local block = glyph or (unicode and "▌" or "#")
        row[#row + 1] = { string.rep(ground, pad), grid and "SpecioChartGrid" or nil }
        row[#row + 1] = { string.rep(block, slot.bar_width), hl }
        row[#row + 1] = { string.rep(ground, slot.to - slot.from - pad - slot.bar_width), grid and "SpecioChartGrid" or nil }
      else
        row[#row + 1] = { string.rep(ground, slot.to - slot.from), grid and "SpecioChartGrid" or nil }
      end
    end
    rows[#rows + 1] = row
  end
  return rows, slots, ticks
end

---Plot one value per bucket. Empty buckets break the line.
function M.series(values, room, height, unicode)
  local low, high = math.huge, -math.huge
  for i = 1, #values do
    local value = values[i]
    if value ~= false then low, high = math.min(low, value), math.max(high, value) end
  end
  local slots = M.slots(#values, room)
  local dots = {}
  local sx, sy = unicode and 2 or 1, unicode and 4 or 1
  local max_y = height * sy - 1
  local function point(x, y)
    local col, row = math.floor(x / sx) + 1, math.floor(y / sy) + 1
    dots[row] = dots[row] or {}
    if unicode then
      local bits = { { 1, 2, 4, 64 }, { 8, 16, 32, 128 } }
      dots[row][col] = bit.bor(dots[row][col] or 0, bits[x % sx + 1][y % sy + 1])
    else
      dots[row][col] = true
    end
  end
  local last_x, last_y
  for i, value in ipairs(values) do
    if value == false then
      last_x, last_y = nil, nil
    else
      local x = slots[i].center * sx
      local span = high - low
      local ratio = high == low and 0.5 or (span < math.huge and (value - low) / span
        or (value / 2 - low / 2) / (high / 2 - low / 2))
      local y = math.floor((1 - ratio) * max_y + 0.5)
      if last_x then
        local steps = math.max(x - last_x, math.abs(y - last_y))
        for step = 1, steps do
          point(math.floor(last_x + (x - last_x) * step / steps + 0.5),
            math.floor(last_y + (y - last_y) * step / steps + 0.5))
        end
      else
        point(x, y)
      end
      last_x, last_y = x, y
    end
  end
  local rows = {}
  for y = 1, height do
    local out = {}
    for x = 1, room do
      local mask = dots[y] and dots[y][x]
      out[x] = mask and (unicode and vim.fn.nr2char(0x2800 + mask) or "*") or " "
    end
    rows[y] = { { table.concat(out), "SpecioChartMetric" } }
  end
  local ticks = {}
  if high ~= -math.huge then
    ticks[1] = high
    ticks[math.ceil(height / 2)] = low / 2 + high / 2
    ticks[height] = low
  end
  return rows, slots, ticks
end

function M.track(value, maximum, cells, unicode, hl)
  local filled = maximum > 0 and math.min(cells, math.ceil(cells * (value / maximum))) or 0
  return {
    { string.rep(unicode and "━" or "=", filled), hl },
    { string.rep(unicode and "─" or "-", cells - filled), "SpecioChartTrack" },
  }
end

return M
