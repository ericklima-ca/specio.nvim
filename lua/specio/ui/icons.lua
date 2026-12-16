local config = require("specio.config")

local M = {}

-- Nerd Font, Unicode, and ASCII variants. Grid glyphs retain their own fixed-width checks.
local symbols = {
  table = { "󰓫", "▦", "#" },
  tree = { "󰙅", "◇", "+" },
  workbook = { "󰧷", "▤", "#" },
  events = { "󱂬", "≋", "~" },
  analytics = { "󰄨", "▥", "#" },
  raw = { "󰆍", "≡", "=" },
  inspector = { "󰍉", "⊞", "+" },
  search = { "󰍉", "⌕", "/" },
  filter = { "󰈲", "▽", "v" },
  sort = { "󰒺", "↕", ":" },
  sort_asc = { "󰒼", "↑", "^" },
  sort_desc = { "󰒽", "↓", "v" },
  workspaces = { "󰓩", "▱", "=" },
  columns = { "󰕰", "▥", "|" },
  type_string = { "󰉿", "ᴀ", "A" },
  type_integer = { "󰎠", "#", "#" },
  type_float = { "󰎡", "½", ".0" },
  type_boolean = { "󰄬", "✓", "T/F" },
  type_date = { "󰃭", "▣", "D" },
  type_date_time = { "󰃰", "◷", "DT" },
  type_mixed = { "󰆧", "◈", "~" },
  type_null = { "󰟢", "∅", "-" },
  freeze = { "󰼶", "❄", "*" },
  copy = { "󰆏", "□", "+" },
  export = { "󰇚", "↓", "v" },
  refresh = { "󰑐", "↻", "@" },
  ["goto"] = { "󰁔", "→", ">" },
  close = { "󰅖", "×", "x" },
  help = { "󰋖", "?", "?" },
  actions = { "󰌌", "⌘", ":" },
  profile = { "󰄨", "↗", "%" },
  chart = { "󰄩", "▥", "#" },
  selection = { "▎", "▎", ">" },
  live = { "󰐊", "●", "*" },
  paused = { "󰏤", "Ⅱ", "||" },
}

function M.get(name)
  local ui = config.get().ui
  local variants = symbols[name]
  if not variants then return "" end
  local style = ui.icons and ui.icon_style or "ascii"
  return variants[style == "nerd" and 1 or style == "unicode" and 2 or 3]
end

function M.unicode(enabled)
  return enabled and config.get().ui.icon_style ~= "ascii"
end

function M.glyphs(enabled)
  if M.unicode(enabled) and vim.o.ambiwidth ~= "double" then
    return {
      guide = "│",
      rule = "─",
      sep = " · ",
      sort_asc = "▲",
      sort_desc = "▼",
      ellipsis = "…",
      missing = "∅",
      empty = '""',
      filter = "⏷",
      stale = "⚠ STALE",
      more_left = "◀",
      more_right = "▶",
      expanded = "▼",
      collapsed = "▶",
      dup_warn = "⚠ dup",
      prec_warn = "⚠ >53b",
      merge_h = "←",
      merge_v = "↑",
      merge_in = "↖",
    }
  end
  return {
    guide = "|",
    rule = "-",
    sep = " | ",
    sort_asc = "^",
    sort_desc = "v",
    ellipsis = "..",
    missing = "<missing>",
    empty = '""',
    filter = "*",
    stale = "! STALE",
    more_left = "<",
    more_right = ">",
    expanded = "v",
    collapsed = ">",
    dup_warn = "! dup",
    prec_warn = "! >53b",
    merge_h = "<",
    merge_v = "^",
    merge_in = "+",
  }
end

return M
