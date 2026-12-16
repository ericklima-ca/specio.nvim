local M = {}

M.defaults = {
  core = {
    path = nil,
    auto_install = false,
    repo = "ericklima-ca/specio.nvim",
    version = nil, -- nil = match plugin version on install / latest on update; or e.g. "v0.1.0" / "latest"
    log_level = "warn",
    request_timeout_ms = 30000,
    shutdown_timeout_ms = 2000,
  },

  ui = {
    layout = "current", -- "current" | "tab" | "split" | "vsplit" | "float"
    picker = "native", -- Compatibility with earlier configurations
    icons = true,
    icon_style = "unicode", -- "unicode" | "nerd" | "ascii"; icons = false also uses ASCII
    show_help = true,
    show_status = true,
    border = "rounded",
  },

  table = {
    row_numbers = true,
    freeze_header = true,
    min_column_width = 6,
    max_column_width = 40,
    overscan = 20,
    max_cell_chars = 256,
    -- Leading visible columns kept on screen while the rest scroll sideways.
    frozen_columns = 0,
    -- "none" separates columns with spaces; "vertical" draws a light rule between them.
    gridlines = "none",
    -- Wrap long text cells onto up to 8 lines per row (one line per row when false).
    wrap = false,
  },

  tree = {
    initial_depth = 1,
    show_types = true,
    show_counts = true,
  },

  workbook = {
    initial_view = "spreadsheet",
    show_formula_bar = true,
    -- "source": the workbook's own widths, styles, borders, panes (ADR-008);
    -- "compact": source styles with content-fit widths and one line per row;
    -- "semantic": type-colored cells with content-fit widths (the pre-ADR-008 look).
    presentation = "source",
    -- Month and day names for date formats, e.g. "pt_BR"; nil follows `v:lc_time`.
    locale = nil,
    -- Tallest a row may grow (terminal lines) from source heights or wrapped text.
    max_row_lines = 8,
    -- Start with hidden rows and columns revealed.
    reveal_hidden = false,
  },

  logs = {
    follow = false,
    auto_detect = true,
    max_cached_events = 10000,
  },

  keymaps = {
    enabled = true,
    close = "q",
    inspect = "<CR>",
    search = "/",
    next_match = "n",
    prev_match = "N",
    filter = "f",
    sort = "s",
    select = "v",
    yank = "y",
    goto_source = "gd",
    goto_row = "go",
    refresh = "r",
    help = "?",
    columns = "c",
    export = "e",
    raw = "R",
    tree = "T",
    table = "T",
    resize_wider = ">",
    resize_narrower = "<",
    -- Workbook source and compact views (viewer overrides; the file never changes)
    autofit = "=",
    autofit_all = "g=",
    freeze = "zf",
    unfreeze = "zF",
    toggle_hidden = "zh",
    toggle_wrap = "zw",
    clear_filters = "F",
    clear_sort = "S",
    workspaces = "gw",
    analytics = "A",
  },
}

local VALID_LOG_LEVELS = { trace = true, debug = true, info = true, warn = true, error = true }
local VALID_LAYOUTS = { tab = true, current = true, split = true, vsplit = true, float = true }
local VALID_ICON_STYLES = { unicode = true, nerd = true, ascii = true }
local VALID_PICKERS = { auto = true, native = true, snacks = true, telescope = true }
local VALID_WORKBOOK_VIEWS = { spreadsheet = true, dataset = true }
local VALID_PRESENTATIONS = { source = true, compact = true, semantic = true }

local current = vim.deepcopy(M.defaults)

---@param opts table|nil
---@return table
function M.validate_and_merge(opts)
  if opts ~= nil and type(opts) ~= "table" then
    error("specio.setup: options must be a table or nil", 2)
  end

  local merged = vim.tbl_deep_extend("force", vim.deepcopy(M.defaults), opts or {})

  -- Core validation
  if merged.core.path ~= nil and type(merged.core.path) ~= "string" then
    error("specio.setup: core.path must be a string or nil", 2)
  end
  if type(merged.core.auto_install) ~= "boolean" then
    error("specio.setup: core.auto_install must be a boolean", 2)
  end
  if
    type(merged.core.repo) ~= "string"
    or not merged.core.repo:match("^[%w._%-]+/[%w._%-]+$")
  then
    error("specio.setup: core.repo must be an 'owner/repo' string", 2)
  end
  if
    merged.core.version ~= nil
    and (
      type(merged.core.version) ~= "string"
      or (
        merged.core.version ~= "latest"
        and not merged.core.version:match("^v[0-9A-Za-z._%-]+$")
      )
      or merged.core.version:find("..", 1, true) ~= nil
    )
  then
    error("specio.setup: core.version must be nil, 'latest', or a release tag like 'v0.1.0'", 2)
  end
  if not VALID_LOG_LEVELS[merged.core.log_level] then
    error(
      "specio.setup: core.log_level must be one of trace, debug, info, warn, error",
      2
    )
  end
  if type(merged.core.request_timeout_ms) ~= "number" or merged.core.request_timeout_ms < 100 then
    error("specio.setup: core.request_timeout_ms must be a number >= 100", 2)
  end

  -- UI validation
  if not VALID_LAYOUTS[merged.ui.layout] then
    error("specio.setup: ui.layout must be one of tab, current, split, vsplit, float", 2)
  end
  if not VALID_PICKERS[merged.ui.picker] then
    error("specio.setup: ui.picker must be one of auto, native, snacks, telescope", 2)
  end
  if type(merged.ui.icons) ~= "boolean" then
    error("specio.setup: ui.icons must be a boolean", 2)
  end
  if not VALID_ICON_STYLES[merged.ui.icon_style] then
    error("specio.setup: ui.icon_style must be unicode, nerd, or ascii", 2)
  end
  if type(merged.ui.show_help) ~= "boolean" then
    error("specio.setup: ui.show_help must be a boolean", 2)
  end
  if type(merged.ui.show_status) ~= "boolean" then
    error("specio.setup: ui.show_status must be a boolean", 2)
  end

  -- Table validation
  if type(merged.table.min_column_width) ~= "number" or merged.table.min_column_width < 2 then
    error("specio.setup: table.min_column_width must be a number >= 2", 2)
  end
  if
    type(merged.table.max_column_width) ~= "number"
    or merged.table.max_column_width < merged.table.min_column_width
  then
    error("specio.setup: table.max_column_width must be >= table.min_column_width", 2)
  end
  local fc = merged.table.frozen_columns
  if type(fc) ~= "number" or fc < 0 or fc ~= math.floor(fc) then
    error("specio.setup: table.frozen_columns must be a whole number >= 0", 2)
  end
  if merged.table.gridlines ~= "none" and merged.table.gridlines ~= "vertical" then
    error('specio.setup: table.gridlines must be "none" or "vertical"', 2)
  end
  if type(merged.table.wrap) ~= "boolean" then
    error("specio.setup: table.wrap must be a boolean", 2)
  end
  if type(merged.table.overscan) ~= "number" or merged.table.overscan < 0 then
    error("specio.setup: table.overscan must be a non-negative number", 2)
  end

  -- Workbook validation
  if not VALID_WORKBOOK_VIEWS[merged.workbook.initial_view] then
    error("specio.setup: workbook.initial_view must be 'spreadsheet' or 'dataset'", 2)
  end
  if not VALID_PRESENTATIONS[merged.workbook.presentation] then
    error("specio.setup: workbook.presentation must be 'source', 'compact' or 'semantic'", 2)
  end
  if merged.workbook.locale ~= nil and type(merged.workbook.locale) ~= "string" then
    error("specio.setup: workbook.locale must be a string or nil", 2)
  end
  local max_lines = merged.workbook.max_row_lines
  if type(max_lines) ~= "number" or max_lines < 1 or max_lines > 100 then
    error("specio.setup: workbook.max_row_lines must be a number between 1 and 100", 2)
  end
  if type(merged.workbook.reveal_hidden) ~= "boolean" then
    error("specio.setup: workbook.reveal_hidden must be a boolean", 2)
  end

  -- Keymaps validation
  if type(merged.keymaps.enabled) ~= "boolean" then
    error("specio.setup: keymaps.enabled must be a boolean", 2)
  end

  return merged
end

---@param opts table|nil
---@return table
function M.setup(opts)
  current = M.validate_and_merge(opts)
  return current
end

---@return table
function M.get()
  return current
end

function M.reset()
  current = vim.deepcopy(M.defaults)
end

return M
