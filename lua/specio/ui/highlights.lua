local M = {}

-- Standardized semantic highlight palette shared across all Specio views and inspectors.
-- Every group uses `default = true` and links strictly to native Neovim highlight groups
-- (zero hardcoded colors) so light/dark colorschemes and user overrides work consistently.
local DEFINITIONS = {
  -- Chrome & layout
  SpecioBadge = { link = "StatusLine", default = true },
  SpecioSeparator = { link = "WinSeparator", default = true },
  SpecioStatus = { link = "Comment", default = true },
  SpecioHintDesc = { link = "Comment", default = true },

  -- Standardized structural groups (keys, headers, indices, paths)
  SpecioHeader = { link = "SpecioKey", default = true },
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

  -- Spreadsheet grid chrome (ADR-009). Viewer elements only; source colors are separate.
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
  SpecioCellActive = { link = "PmenuSel", default = true },
  SpecioSelection = { link = "Visual", default = true },
  SpecioMatch = { link = "Search", default = true },
  SpecioMatchCurrent = { link = "CurSearch", default = true },

  -- Standardized data value types (identical across Table, Tree, Inspectors, and future views)
  SpecioTypeString = { link = "String", default = true },
  SpecioTypeNumber = { link = "Number", default = true },
  SpecioTypeFloat = { link = "Float", default = true },
  SpecioTypeBoolean = { link = "Boolean", default = true },
  SpecioTypeDate = { link = "Special", default = true },
  SpecioTypeNull = { link = "Comment", default = true },
  SpecioTypeEmpty = { link = "NonText", default = true },
  SpecioTypeMissing = { link = "DiagnosticHint", default = true },
  SpecioTypeInvalid = { link = "DiagnosticError", default = true },
  SpecioTypeContainer = { link = "Type", default = true },
  SpecioTreeContainer = { link = "SpecioTypeContainer", default = true },
  SpecioTruncated = { link = "NonText", default = true },

  -- Diagnostics & states
  SpecioWarning = { link = "DiagnosticWarn", default = true },
  SpecioStale = { link = "SpecioWarning", default = true },
  SpecioTreeWarn = { link = "SpecioWarning", default = true },
  SpecioError = { link = "DiagnosticError", default = true },
  SpecioLoading = { link = "DiagnosticInfo", default = true },
  SpecioLiveBadge = { link = "DiagnosticOk", default = true },

  -- Event Stream severities (standardized across Event Stream & Event Inspector)
  SpecioEventMessage = { link = "Normal", default = true },
  SpecioLevelTrace = { link = "Comment", default = true },
  SpecioLevelDebug = { link = "DiagnosticHint", default = true },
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

local initialized = false

function M.apply()
  for name, chain in pairs(FALLBACKS) do
    local spec
    for _, target in ipairs(chain) do
      if type(target) == "table" then
        spec = vim.tbl_extend("force", target, { default = true })
        break
      elseif defined(target) then
        spec = { link = target, default = true }
        break
      end
    end
    vim.api.nvim_set_hl(0, name, spec)
  end
  for name, opts in pairs(DEFINITIONS) do
    vim.api.nvim_set_hl(0, name, opts)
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
