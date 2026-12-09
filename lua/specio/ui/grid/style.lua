-- Source cell styles as highlight groups (ADR-009, design §7.8).
--
-- Groups are generated from a workbook's `PresentationStyle` and live in a Specio-owned
-- highlight namespace that is bound to the windows showing a workbook
-- (`nvim_win_set_hl_ns`), so nothing is added to the global namespace. Groups are keyed by
-- their resolved attributes, so equal styles from any sheet or workbook share one group, and
-- there are at most `MAX_GROUPS` of them. They are cleared when the last workbook view that
-- used them closes.
--
-- Color policy:
--   * Explicit source colors are shown exactly, except that a font color on the terminal's
--     own background (no source fill) is lifted to 4.5:1 contrast (WCAG AA body text), keeping
--     its hue (§15, Q3). Borders and underlines lift to 3:1 (WCAG AA non-text graphics).
--     A font color on a source fill is shown as the author saw it.
--   * An automatic font color (none in the style) uses `Normal`, or black or white on a
--     source fill, picked by the fill's luminance.
--   * Without 'termguicolors', colors map to the nearest xterm-256 color.

local M = {}

M.MAX_GROUPS = 1024
M.MIN_CONTRAST = 4.5
M.MIN_BORDER_CONTRAST = 3

local state = {
  ns = nil,
  users = 0,
  count = 0,
  by_key = {}, -- attribute key -> group name
  entries = {}, -- { name, fg, bg } for nearest-group lookups past the cap
  memo = setmetatable({}, { __mode = "k" }), -- style table -> group name or false
  overflowed = false,
}

---@return integer namespace id
function M.namespace()
  if not state.ns then
    state.ns = vim.api.nvim_create_namespace("specio_source_styles")
  end
  return state.ns
end

-- === Color math ===

---@param hex string "#RRGGBB"
---@return integer|nil r, integer|nil g, integer|nil b
local function parse(hex)
  if type(hex) ~= "string" then
    return nil
  end
  local r, g, b = hex:match("^#(%x%x)(%x%x)(%x%x)$")
  if not r then
    return nil
  end
  return tonumber(r, 16), tonumber(g, 16), tonumber(b, 16)
end

local function to_hex(r, g, b)
  local function c(v)
    return math.max(0, math.min(255, math.floor(v + 0.5)))
  end
  return string.format("#%02X%02X%02X", c(r), c(g), c(b))
end

---WCAG relative luminance of a color.
---@param hex string
---@return number
function M.luminance(hex)
  local r, g, b = parse(hex)
  if not r then
    return 0
  end
  local function lin(v)
    v = v / 255
    return v <= 0.03928 and v / 12.92 or ((v + 0.055) / 1.055) ^ 2.4
  end
  return 0.2126 * lin(r) + 0.7152 * lin(g) + 0.0722 * lin(b)
end

---WCAG contrast ratio between two colors (1 to 21).
function M.contrast(a, b)
  local la, lb = M.luminance(a), M.luminance(b)
  if la < lb then
    la, lb = lb, la
  end
  return (la + 0.05) / (lb + 0.05)
end

local function to_hsl(r, g, b)
  r, g, b = r / 255, g / 255, b / 255
  local max, min = math.max(r, g, b), math.min(r, g, b)
  local l = (max + min) / 2
  if max == min then
    return 0, 0, l
  end
  local d = max - min
  local s = l > 0.5 and d / (2 - max - min) or d / (max + min)
  local h
  if max == r then
    h = (g - b) / d + (g < b and 6 or 0)
  elseif max == g then
    h = (b - r) / d + 2
  else
    h = (r - g) / d + 4
  end
  return h / 6, s, l
end

local function from_hsl(h, s, l)
  if s == 0 then
    return l * 255, l * 255, l * 255
  end
  local function hue(p, q, t)
    if t < 0 then
      t = t + 1
    elseif t > 1 then
      t = t - 1
    end
    if t < 1 / 6 then
      return p + (q - p) * 6 * t
    elseif t < 1 / 2 then
      return q
    elseif t < 2 / 3 then
      return p + (q - p) * (2 / 3 - t) * 6
    end
    return p
  end
  local q = l < 0.5 and l * (1 + s) or l + s - l * s
  local p = 2 * l - q
  return hue(p, q, h + 1 / 3) * 255, hue(p, q, h) * 255, hue(p, q, h - 1 / 3) * 255
end

local lift_memo, lift_memo_size = {}, 0

---Adjust the lightness of `fg`, keeping hue and saturation, until it reaches `min_contrast`
---(default `MIN_CONTRAST`) against `bg`; lighter on dark backgrounds, darker on light ones.
---@param fg string "#RRGGBB"
---@param bg string "#RRGGBB"
---@param min_contrast? number
---@return string
function M.lift(fg, bg, min_contrast)
  -- Pure in (fg, bg, target) and called for every bordered cell on every render: remember results.
  local target = min_contrast or M.MIN_CONTRAST
  local key = tostring(fg) .. tostring(bg) .. tostring(target)
  local hit = lift_memo[key]
  if hit then
    return hit
  end
  if lift_memo_size >= 4096 then
    lift_memo, lift_memo_size = {}, 0
  end
  hit = M._lift(fg, bg, target)
  lift_memo[key] = hit
  lift_memo_size = lift_memo_size + 1
  return hit
end

---`lift` without the memo.
function M._lift(fg, bg, min_contrast)
  local target = min_contrast or M.MIN_CONTRAST
  if M.contrast(fg, bg) >= target then
    return fg
  end
  local r, g, b = parse(fg)
  if not r then
    return fg
  end
  local h, s, l = to_hsl(r, g, b)
  local step = M.luminance(bg) < 0.18 and 0.02 or -0.02
  local out = fg
  for _ = 1, 50 do
    l = math.max(0, math.min(1, l + step))
    out = to_hex(from_hsl(h, s, l))
    if M.contrast(out, bg) >= target or l <= 0 or l >= 1 then
      break
    end
  end
  return out
end

-- xterm-256: 16 system colors are terminal-defined, so only the 6x6x6 cube and the grays.
local CUBE = { 0, 95, 135, 175, 215, 255 }

---Nearest xterm-256 color index for `hex`.
---@param hex string
---@return integer|nil
function M.xterm256(hex)
  local r, g, b = parse(hex)
  if not r then
    return nil
  end
  local function nearest_level(v)
    local best, bi = math.huge, 1
    for i, lv in ipairs(CUBE) do
      local d = math.abs(v - lv)
      if d < best then
        best, bi = d, i
      end
    end
    return bi - 1
  end
  local ri, gi, bi = nearest_level(r), nearest_level(g), nearest_level(b)
  local cube = 16 + 36 * ri + 6 * gi + bi
  local cr, cg, cb = CUBE[ri + 1], CUBE[gi + 1], CUBE[bi + 1]
  local cube_d = (r - cr) ^ 2 + (g - cg) ^ 2 + (b - cb) ^ 2
  local avg = (r + g + b) / 3
  local gi_ = math.max(0, math.min(23, math.floor((avg - 8) / 10 + 0.5)))
  local gv = 8 + 10 * gi_
  local gray_d = (r - gv) ^ 2 + (g - gv) ^ 2 + (b - gv) ^ 2
  return gray_d < cube_d and (232 + gi_) or cube
end

-- === Terminal background ===

local terminal_bg_cache

---The color under unstyled text: `Normal`'s background, else a stand-in for 'background'.
---@return string
function M.terminal_bg()
  if terminal_bg_cache then
    return terminal_bg_cache
  end
  local ok, normal = pcall(vim.api.nvim_get_hl, 0, { name = "Normal", link = false })
  if ok and normal and normal.bg then
    terminal_bg_cache = string.format("#%06X", normal.bg)
  else
    terminal_bg_cache = vim.o.background == "light" and "#FFFFFF" or "#1E1E1E"
  end
  return terminal_bg_cache
end

-- === Groups ===

local UNDERLINES = {
  single = "underline",
  single_accounting = "underline",
  double = "underdouble",
  double_accounting = "underdouble",
}

---Attributes a style resolves to on this terminal.
---@param style table PresentationStyle
---@return table attrs { fg?, bg?, bold?, italic?, underline?, underdouble?, strikethrough? }
function M.resolve(style)
  local attrs = {}
  local bg = parse(style.bg) and style.bg or nil
  local fg = parse(style.fg) and style.fg or nil
  if bg then
    attrs.bg = bg
    if not fg then
      -- Automatic text on a fill: black or white, whichever reads better.
      fg = M.luminance(bg) > 0.179 and "#000000" or "#FFFFFF"
    end
    attrs.fg = fg
  elseif fg then
    attrs.fg = M.lift(fg, M.terminal_bg())
  end
  if style.bold then
    attrs.bold = true
  end
  if style.italic then
    attrs.italic = true
  end
  local ul = UNDERLINES[style.underline or ""]
  if ul then
    attrs[ul] = true
  end
  if style.strike then
    attrs.strikethrough = true
  end
  return attrs
end

local ATTR_ORDER = {
  "fg",
  "bg",
  "sp",
  "bold",
  "italic",
  "underline",
  "underdouble",
  "underdashed",
  "underdotted",
  "strikethrough",
}

local function key_of(attrs)
  local parts = {}
  for i, k in ipairs(ATTR_ORDER) do
    local v = attrs[k]
    parts[i] = v == nil and "" or tostring(v)
  end
  return table.concat(parts, "|")
end

local function color_distance(a, b)
  if a == b then
    return 0
  end
  local ar, ag, ab = parse(a)
  local br, bg_, bb = parse(b)
  if not ar or not br then
    return 3 * 255 ^ 2
  end
  return (ar - br) ^ 2 + (ag - bg_) ^ 2 + (ab - bb) ^ 2
end

local function define(name, attrs)
  local spec = {
    fg = attrs.fg,
    bg = attrs.bg,
    sp = attrs.sp,
    underdashed = attrs.underdashed,
    underdotted = attrs.underdotted,
    ctermfg = attrs.fg and M.xterm256(attrs.fg) or nil,
    ctermbg = attrs.bg and M.xterm256(attrs.bg) or nil,
    bold = attrs.bold,
    italic = attrs.italic,
    underline = attrs.underline,
    underdouble = attrs.underdouble,
    strikethrough = attrs.strikethrough,
    cterm = {
      bold = attrs.bold,
      italic = attrs.italic,
      underline = attrs.underline or attrs.underdouble or attrs.underdashed or attrs.underdotted,
      strikethrough = attrs.strikethrough,
    },
  }
  vim.api.nvim_set_hl(M.namespace(), name, spec)
end

---Highlight group for resolved attributes, or nil when they add nothing.
---@param attrs table
---@return string|nil
function M.group_for(attrs)
  if next(attrs) == nil then
    return nil
  end
  local key = key_of(attrs)
  local name = state.by_key[key]
  if name then
    return name
  end
  if state.count >= M.MAX_GROUPS then
    if not state.overflowed then
      state.overflowed = true
      vim.notify_once(
        string.format(
          "Specio: more than %d distinct cell styles; similar styles share colors",
          M.MAX_GROUPS
        ),
        vim.log.levels.WARN
      )
    end
    local best, best_d = nil, math.huge
    for _, e in ipairs(state.entries) do
      local d = color_distance(e.fg, attrs.fg) + color_distance(e.bg, attrs.bg)
      if d < best_d then
        best, best_d = e.name, d
      end
    end
    state.by_key[key] = best
    return best
  end
  state.count = state.count + 1
  name = "SpecioSrc_" .. state.count
  define(name, attrs)
  state.by_key[key] = name
  state.entries[#state.entries + 1] = { name = name, fg = attrs.fg, bg = attrs.bg }
  return name
end

---Highlight group for a source style (memoized per style table), or nil.
---@param style table|nil PresentationStyle
---@return string|nil
function M.group(style)
  if not style then
    return nil
  end
  local hit = state.memo[style]
  if hit ~= nil then
    return hit or nil
  end
  local name = M.group_for(M.resolve(style))
  state.memo[style] = name or false
  return name
end

---Group for a source border color, or nil for an automatic one.
---@param color string|nil
---@return string|nil
function M.border_group(color)
  if not parse(color) then
    return nil
  end
  return M.group_for({ fg = M.lift(color, M.terminal_bg(), M.MIN_BORDER_CONTRAST) })
end

---Group for a horizontal source border drawn as an underline (design §7.2): the style picks
---the underline shape, the border color (lifted for contrast) its color.
---@param edge table|nil BorderEdge { style, color? }
---@return string|nil
function M.underline_group(edge)
  if not edge or not edge.style then
    return nil
  end
  local attr = require("specio.ui.grid.borders").underline_attr(edge.style)
  if not attr then
    return nil
  end
  local attrs = { [attr] = true }
  if parse(edge.color) then
    attrs.sp = M.lift(edge.color, M.terminal_bg(), M.MIN_BORDER_CONTRAST)
  end
  return M.group_for(attrs)
end

---Group for a fill showing through a boundary column.
---@param bg string
---@return string|nil
function M.fill_group(bg)
  if not parse(bg) then
    return nil
  end
  return M.group_for({ bg = bg })
end

---Bind the namespace to every window showing `buf`.
---@param buf integer
function M.attach(buf)
  local ns = M.namespace()
  for _, win in ipairs(vim.fn.win_findbuf(buf)) do
    if vim.api.nvim_get_hl_ns({ winid = win }) ~= ns then
      vim.api.nvim_win_set_hl_ns(win, ns)
    end
  end
end

function M.acquire()
  state.users = state.users + 1
end

---Drop every generated group (colors are recomputed on next use).
function M.clear()
  if state.ns then
    for _, e in ipairs(state.entries) do
      vim.api.nvim_set_hl(state.ns, e.name, {})
    end
  end
  state.count = 0
  state.by_key = {}
  state.entries = {}
  state.memo = setmetatable({}, { __mode = "k" })
  state.overflowed = false
  terminal_bg_cache = nil
end

---Release one user; the last release clears the groups.
function M.release()
  state.users = math.max(0, state.users - 1)
  if state.users == 0 then
    M.clear()
  end
end

---After a colorscheme change: contrast depends on the new background.
function M.on_colorscheme()
  M.clear()
end

---@return integer groups defined
function M.count()
  return state.count
end

return M
