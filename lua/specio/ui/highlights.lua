local M = {}

-- Standardized semantic highlight palette shared across all Specio views and inspectors.
-- Groups link to native Neovim highlights or derive attributes from them.
-- Default definitions let colorschemes and user overrides supply their own palette.
local DEFINITIONS = {
  -- Chrome & layout
  SpecioSurface = { link = "NormalFloat", default = true },
  SpecioFloatBorder = { link = "FloatBorder", default = true },
  SpecioText = { link = "Normal", default = true },
  SpecioChromeInactive = { link = "Comment", default = true },
  SpecioActionInput = { link = "Pmenu", default = true },
  SpecioActionSelected = { link = "PmenuSel", default = true },
  SpecioChartMetric = { link = "SpecioTypeNumber", default = true },
  SpecioChartTrack = { link = "NonText", default = true },
  SpecioBadge = { link = "StatusLine", default = true },
  SpecioSeparator = { link = "WinSeparator", default = true },
  SpecioStatus = { link = "Comment", default = true },
  SpecioHintDesc = { link = "Comment", default = true },

  -- Standardized structural groups (keys, headers, indices, paths)
  SpecioHeader = { link = "SpecioKey", default = true },
  SpecioColumnType = { link = "Comment", default = true },
  SpecioTreeKey = { link = "SpecioKey", default = true },
  SpecioInspectorLabel = { link = "SpecioKey", default = true },
  SpecioHintKey = { link = "SpecioKey", default = true },

  SpecioIndex = { link = "LineNr", default = true },
  SpecioRowNumber = { link = "SpecioIndex", default = true },
  SpecioTreeIndex = { link = "SpecioIndex", default = true },

  SpecioTreeToggle = { link = "Special", default = true },
  SpecioTreePath = { link = "Directory", default = true },
  SpecioSheetActive = { link = "PmenuSel", default = true },
  SpecioSheetInactive = { link = "Comment", default = true },
  SpecioSheetHidden = { link = "NonText", default = true },

  -- Spreadsheet grid chrome (ADR-008). Viewer elements only; source colors are separate.
  SpecioGridLine = { link = "NonText", default = true },
  SpecioGridBorder = { link = "Normal", default = true },
  SpecioFrozenSeparator = { link = "WinSeparator", default = true },
  SpecioRowHeaderActive = { link = "CursorLineNr", default = true },
  SpecioColumnHeaderActive = { link = "SpecioHeaderActive", default = true },
  SpecioCellTruncated = { link = "NonText", default = true },
  SpecioCellContinuation = { link = "NonText", default = true },
  SpecioFormulaBar = { link = "Normal", default = true },
  SpecioHidden = { link = "DiagnosticHint", default = true },

  -- Selection, focus & search
  SpecioRowActive = { link = "CursorLine", default = true },
  SpecioSelection = { link = "Visual", default = true },
  SpecioMatch = { link = "Search", default = true },
  SpecioMatchCurrent = { link = "CurSearch", default = true },

  -- Standardized data value types (identical across Table, Tree, Inspectors, and future views)
  SpecioTypeNumber = { link = "Number", default = true },
  SpecioTypeFloat = { link = "Float", default = true },
  SpecioTypeBoolean = { link = "Boolean", default = true },
  SpecioTypeDate = { link = "Special", default = true },
  SpecioTypeNull = { link = "Comment", default = true },
  SpecioTypeEmpty = { link = "NonText", default = true },
  SpecioTypeMissing = { link = "Comment", default = true },
  SpecioTypeInvalid = { link = "DiagnosticError", default = true },
  SpecioTypeContainer = { link = "Comment", default = true },
  SpecioTreeContainer = { link = "SpecioTypeContainer", default = true },
  SpecioTruncated = { link = "NonText", default = true },

  -- Diagnostics & states
  SpecioWarning = { link = "DiagnosticWarn", default = true },
  SpecioStale = { link = "SpecioWarning", default = true },
  SpecioTreeWarn = { link = "SpecioWarning", default = true },
  SpecioError = { link = "DiagnosticError", default = true },
  SpecioLoading = { link = "DiagnosticInfo", default = true },
  SpecioFilter = { link = "DiagnosticHint", default = true },
  SpecioSort = { link = "SpecioKey", default = true },
  SpecioBreadcrumb = { link = "Directory", default = true },
  SpecioIndent = { link = "Whitespace", default = true },
  SpecioLiveBadge = { link = "DiagnosticOk", default = true },

  -- Event Stream severities (standardized across Event Stream & Event Inspector)
  SpecioEventMessage = { link = "Normal", default = true },
  SpecioLevelTrace = { link = "Comment", default = true },
  SpecioLevelDebug = { link = "Comment", default = true },
  SpecioLevelInfo = { link = "DiagnosticInfo", default = true },
  SpecioLevelWarn = { link = "DiagnosticWarn", default = true },
  SpecioLevelError = { link = "DiagnosticError", default = true },
  SpecioLevelFatal = { link = "ErrorMsg", default = true },
  SpecioLevelUnknown = { link = "NonText", default = true },
}

-- Groups whose highlight is their meaning (a title, the active header, keys, formulas): the
-- first target the colorscheme defines, else plain attributes. Minimal colorschemes clear some
-- targets (`quiet` and `sorbet` clear `Title`, `lunaperche` `Identifier` and `Function`).
local FALLBACKS = {
  SpecioCellActive = { "PmenuSel", "Visual", { reverse = true } },
  SpecioTypeTrue = { "DiagnosticOk", "Boolean", {} },
  SpecioTypeFalse = { "DiagnosticError", "Boolean", {} },
  SpecioTypeString = { "Normal", {} },
  SpecioTitle = { "Title", { bold = true } },
  SpecioHeaderActive = { "Title", "CursorLineNr", { bold = true, underline = true } },
  SpecioKey = { "Identifier", "Statement", { bold = true } },
  SpecioFormula = { "Function", "Special", { italic = true } },
}

---@param name string
---@return boolean
local function defined(name)
  local ok, hl = pcall(vim.api.nvim_get_hl, 0, { name = name, link = false })
  return ok and type(hl) == "table" and next(hl) ~= nil
end

local function blend(foreground, background, weight)
  if not foreground or not background then return nil end
  local result = 0
  for _, shift in ipairs({ 16, 8, 0 }) do
    local scale = 2 ^ shift
    local front = math.floor(foreground / scale) % 256
    local back = math.floor(background / scale) % 256
    result = result + math.floor(front * weight + back * (1 - weight) + 0.5) * scale
  end
  return result
end

local function analytics_highlights()
  local colors = require("specio.ui.grid.style")
  local function native(name)
    return vim.api.nvim_get_hl(0, { name = name, link = false })
  end
  local function hex(rgb)
    return string.format("#%06x", rgb)
  end
  local normal, muted, accent = native("Normal"), native("Comment"), native("DiagnosticInfo")
  local error, warn, selection = native("DiagnosticError"), native("DiagnosticWarn"), native("Visual")
  -- Transparent themes often leave both Normal and NormalFloat unset.
  local surface = native("Pmenu")
  local cursor_line = native("CursorLine")
  local reference = normal.bg or native("NormalFloat").bg or surface.bg or cursor_line.bg
  local background = reference or (vim.o.background == "light" and 0xFFFFFF or 0x000000)
  local card = reference and blend(normal.fg, reference, 0.08)
  local selection_source = selection.bg ~= background and selection.bg or nil
  local selected = blend(selection_source or accent.fg, background, selection_source and 0.65 or 0.30)
  local chrome = native("WinBar").bg or cursor_line.bg or native("NormalFloat").bg

  -- Use the darkest light surface or lightest dark surface for text drawn across panels.
  local function contrast_surface(...)
    local limiting = background
    local light = colors.luminance(hex(background)) > 0.179
    for i = 1, select("#", ...) do
      local candidate = select(i, ...)
      if candidate then
        local difference = colors.luminance(hex(candidate)) - colors.luminance(hex(limiting))
        if (light and difference < 0) or (not light and difference > 0) then limiting = candidate end
      end
    end
    return hex(limiting)
  end
  local text_surface = contrast_surface(card, selected, chrome)
  local chart_surface = contrast_surface(selected)
  local function set(name, attrs)
    attrs.default = true
    vim.api.nvim_set_hl(0, name, attrs)
  end
  local function fg(group, source, bold)
    local rgb = source.fg or normal.fg
    set(group, {
      fg = rgb and colors.lift(hex(rgb), text_surface),
      ctermfg = source.ctermfg or normal.ctermfg,
      bold = bold,
    })
  end
  local function chart_ink(group, source, weight, bold)
    local rgb = blend(source.fg or normal.fg, background, weight)
    set(group, {
      fg = rgb and colors.lift(hex(rgb), chart_surface, colors.MIN_BORDER_CONTRAST),
      ctermfg = source.ctermfg or normal.ctermfg,
      bold = bold,
    })
  end
  fg("SpecioAnalyticsHeading", normal, true)
  fg("SpecioAnalyticsMuted", muted, false)
  fg("SpecioAnalyticsEvents", accent, true)
  fg("SpecioAnalyticsError", error, true)
  fg("SpecioAnalyticsWarning", warn, true)
  chart_ink("SpecioChartVolume", accent, 0.84)
  chart_ink("SpecioChartError", error, 0.82)
  chart_ink("SpecioChartFatal", error, 1, true)
  set("SpecioAnalyticsCard", { bg = card, ctermbg = surface.ctermbg })
  local ink = normal.fg or muted.fg
  set("SpecioAnalyticsBorder", { fg = blend(ink, background, 0.29), ctermfg = muted.ctermfg })
  set("SpecioChartGrid", { fg = blend(ink, background, 0.18), ctermfg = muted.ctermfg })
  set("SpecioChartSelected", {
    bg = selected,
    ctermbg = selection.ctermbg,
    bold = true,
  })
end

local initialized = false

function M.apply()
  for name, chain in pairs(FALLBACKS) do
    local spec
    for _, target in ipairs(chain) do
      if type(target) == "table" then
        spec = vim.tbl_extend("force", target, { default = true })
        break
      elseif defined(target) then
        if name == "SpecioHeaderActive" then
          spec = vim.api.nvim_get_hl(0, { name = target, link = false })
          spec.bold, spec.default = true, true
        else
          spec = { link = target, default = true }
        end
        break
      end
    end
    vim.api.nvim_set_hl(0, name, spec)
  end
  analytics_highlights()
  for name, opts in pairs(DEFINITIONS) do
    vim.api.nvim_set_hl(0, name, opts)
  end
  for name, targets in pairs({
    SpecioChrome = { "WinBar", "CursorLine", "NormalFloat" },
    SpecioColumnBar = { "CursorLine", "WinBar", "NormalFloat" },
  }) do
    for _, target in ipairs(targets) do
      local hl = vim.api.nvim_get_hl(0, { name = target, link = false })
      if hl.bg or hl.ctermbg then
        vim.api.nvim_set_hl(0, name, { bg = hl.bg, ctermbg = hl.ctermbg, default = true })
        break
      end
    end
  end
  -- The frozen-pane edge between rows is an underline in the window separator's color.
  local ok, sep = pcall(vim.api.nvim_get_hl, 0, { name = "WinSeparator", link = false })
  vim.api.nvim_set_hl(0, "SpecioFrozenEdge", {
    underline = true,
    sp = ok and sep and sep.fg or nil,
    default = true,
  })
end

function M.setup()
  M.apply()
  if not initialized then
    initialized = true
    local inactive_ns = vim.api.nvim_create_namespace("specio_inactive_chrome")
    vim.api.nvim_set_decoration_provider(inactive_ns, {
      on_win = function(_, win, buf, top)
        if top == 0 and win ~= vim.api.nvim_get_current_win() then
          local filetype = vim.bo[buf].filetype
          if filetype == "specio" or filetype == "specio_inspector" then
            local header = vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1] or ""
            vim.api.nvim_buf_set_extmark(buf, inactive_ns, 0, 0, {
              end_col = #header,
              hl_group = "SpecioChromeInactive",
              priority = 125,
              ephemeral = true,
            })
          end
        end
        return false
      end,
    })
    local group = vim.api.nvim_create_augroup("SpecioHighlights", { clear = true })
    vim.api.nvim_create_autocmd("ColorScheme", {
      group = group,
      callback = function()
        M.apply()
        -- Source colors are lifted against the background, which may have changed.
        require("specio.ui.grid.style").on_colorscheme()
        for _, sess in ipairs(require("specio.session").list()) do
          local wb = sess.views and sess.views.workbook
          if wb and sess.active_view == "workbook" and not sess.closed then
            wb:render()
          end
        end
      end,
    })
  end
end

---Canonical semantic value highlight resolver used by all views and inspectors.
---@param kind string
---@param raw_or_preview string|nil
---@return string hl_group
function M.for_value(kind, raw_or_preview)
  if kind == "integer" then
    return "SpecioTypeNumber"
  elseif kind == "float" then
    return "SpecioTypeFloat"
  elseif kind == "boolean" then
    local value = tostring(raw_or_preview):lower()
    if value == "true" then
      return "SpecioTypeTrue"
    elseif value == "false" then
      return "SpecioTypeFalse"
    end
    return "SpecioTypeBoolean"
  elseif kind == "date" or kind == "datetime" then
    return "SpecioTypeDate"
  elseif kind == "null" or kind == "blank" then
    return "SpecioTypeNull"
  elseif kind == "empty" then
    return "SpecioTypeEmpty"
  elseif kind == "missing" then
    return "SpecioTypeMissing"
  elseif kind == "invalid" then
    return "SpecioTypeInvalid"
  elseif kind == "json" or kind == "object" or kind == "array" then
    return "SpecioTypeContainer"
  elseif kind == "string" then
    -- Treat empty JSON/text strings consistently with `empty` cells across Table and Tree views.
    if raw_or_preview == "" or raw_or_preview == '""' then
      return "SpecioTypeEmpty"
    end
    return "SpecioTypeString"
  end
  return "SpecioTypeString"
end

---@param kind string
---@param raw_or_preview string|nil
---@return string
function M.for_cell_kind(kind, raw_or_preview)
  return M.for_value(kind, raw_or_preview)
end

---Canonical semantic highlight group for Event Stream severities.
---@param severity string|nil
---@return string hl_group
function M.for_severity(severity)
  if severity == "trace" then
    return "SpecioLevelTrace"
  elseif severity == "debug" then
    return "SpecioLevelDebug"
  elseif severity == "info" then
    return "SpecioLevelInfo"
  elseif severity == "warn" then
    return "SpecioLevelWarn"
  elseif severity == "error" then
    return "SpecioLevelError"
  elseif severity == "fatal" then
    return "SpecioLevelFatal"
  end
  return "SpecioLevelUnknown"
end

return M
