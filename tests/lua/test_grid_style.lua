-- Source styles as highlight groups: colour policy, deduplication, the cap and the namespace.
local h = require("tests.lua.harness")
local style = require("specio.ui.grid.style")

local function hue_of(hex)
  local r, g, b = tonumber(hex:sub(2, 3), 16), tonumber(hex:sub(4, 5), 16), tonumber(hex:sub(6, 7), 16)
  local max, min = math.max(r, g, b), math.min(r, g, b)
  if max == min then
    return nil
  end
  local d = max - min
  local hh
  if max == r then
    hh = ((g - b) / d) % 6
  elseif max == g then
    hh = (b - r) / d + 2
  else
    hh = (r - g) / d + 4
  end
  return hh * 60
end

h.describe("specio.ui.grid.style", function()
  h.it("computes WCAG contrast", function()
    h.assert.eq(math.floor(style.contrast("#000000", "#FFFFFF") + 0.5), 21)
    h.assert.eq(style.contrast("#777777", "#777777"), 1)
  end)

  h.it("lifts dark text on a dark terminal to 4.5:1 (borders to 3:1), keeping its hue", function()
    local navy = "#1F3864"
    local lifted = style.lift(navy, "#1E1E1E")
    h.assert.truthy(style.contrast(lifted, "#1E1E1E") >= 4.5, lifted)
    h.assert.truthy(math.abs(hue_of(lifted) - hue_of(navy)) < 3, "hue kept: " .. lifted)
    local blue = style.lift("#0000FF", "#23262E")
    h.assert.truthy(style.contrast(blue, "#23262E") >= 4.5, "blue input text readable on dark: " .. blue)
    h.assert.truthy(math.abs(hue_of(blue) - 240) < 3, "blue hue kept: " .. blue)
    h.assert.eq(style.lift("#00B050", "#1E1E1E"), "#00B050", "readable colours are exact")
    local on_light = style.lift("#FFFF66", "#FFFFFF")
    h.assert.truthy(style.contrast(on_light, "#FFFFFF") >= 4.5, "darkened on light: " .. on_light)
    local border_red = style.lift("#C00000", "#1E1E1E", style.MIN_BORDER_CONTRAST)
    h.assert.truthy(style.contrast(border_red, "#1E1E1E") >= 3, border_red)
    h.assert.truthy(style.contrast(border_red, "#1E1E1E") < 4.5, "borders use 3:1, not 4.5:1: " .. border_red)
  end)

  h.it("shows author colours on a fill exactly and picks black or white for automatic text", function()
    h.assert.eq(style.resolve({ fg = "#FFFF00", bg = "#FFFFFF" }).fg, "#FFFF00")
    h.assert.eq(style.resolve({ bg = "#FFFF00" }).fg, "#000000")
    h.assert.eq(style.resolve({ bg = "#243447" }).fg, "#FFFFFF")
    h.assert.eq(style.resolve({}).fg, nil, "automatic text stays Normal")
    local a = style.resolve({ bold = true, italic = true, underline = "double_accounting", strike = true })
    h.assert.eq(a, { bold = true, italic = true, underdouble = true, strikethrough = true })
    h.assert.eq(style.resolve({ underline = "single" }).underline, true)
  end)

  h.it("maps colours to xterm-256 for notermguicolors", function()
    h.assert.eq(style.xterm256("#FF0000"), 196)
    h.assert.eq(style.xterm256("#000000"), 16)
    h.assert.eq(style.xterm256("#808080"), 244)
    h.assert.eq(style.xterm256("#5F87AF"), 67)
  end)

  h.it("shares one group per distinct look and stays out of the global namespace", function()
    style.clear()
    local a = style.group({ fg = "#FF0000", bold = true })
    local b = style.group({ fg = "#FF0000", bold = true })
    h.assert.eq(a, b)
    h.assert.eq(style.count(), 1)
    h.assert.eq(style.group({}), nil, "an empty style adds no group")
    local def = vim.api.nvim_get_hl(style.namespace(), { name = a })
    h.assert.eq(def.fg, 0xFF0000)
    h.assert.eq(def.bold, true)
    h.assert.eq(def.ctermfg, 196)
    h.assert.eq(vim.tbl_isempty(vim.api.nvim_get_hl(0, { name = a })), true)
    style.clear()
    h.assert.eq(vim.tbl_isempty(vim.api.nvim_get_hl(style.namespace(), { name = a })), true)
  end)

  h.it("caps the number of groups and reuses the nearest one beyond it", function()
    style.clear()
    local saved = style.MAX_GROUPS
    style.MAX_GROUPS = 2
    local notified = 0
    local notify = vim.notify_once
    vim.notify_once = function()
      notified = notified + 1
    end
    local ok, err = pcall(function()
      local red = style.group({ bg = "#FF0000" })
      local blue = style.group({ bg = "#0000FF" })
      local near_red = style.group({ bg = "#EE1111" })
      h.assert.eq(style.count(), 2)
      h.assert.eq(near_red, red)
      h.assert.truthy(blue ~= red)
      h.assert.eq(notified, 1)
    end)
    vim.notify_once = notify
    style.MAX_GROUPS = saved
    style.clear()
    assert(ok, err)
  end)

  h.it("clears its groups when the last user releases them", function()
    style.clear()
    style.acquire()
    style.acquire()
    local g = style.group({ fg = "#00FF00" })
    style.release()
    h.assert.eq(style.count(), 1)
    style.release()
    h.assert.eq(style.count(), 0)
    h.assert.eq(vim.tbl_isempty(vim.api.nvim_get_hl(style.namespace(), { name = g })), true)
  end)
end)
