local config = require("specio.config")
local highlights = require("specio.ui.highlights")
local text = require("specio.utils.text")

local M = {}

local NS = vim.api.nvim_create_namespace("specio_inspector")

---@param value string
---@param label string
local function copy_to_registers(value, label)
  vim.fn.setreg('"', value)
  pcall(vim.fn.setreg, "+", value)
  vim.notify(string.format("Specio: copied %s (%d bytes)", label, #value), vim.log.levels.INFO)
end

---@param win integer|nil
---@return boolean
local function is_floating_win(win)
  if not win or not vim.api.nvim_win_is_valid(win) then
    return false
  end
  local ok, wcfg = pcall(vim.api.nvim_win_get_config, win)
  return ok and type(wcfg) == "table" and wcfg.relative ~= nil and wcfg.relative ~= ""
end

---@param session table
---@return integer|nil
local function resolve_parent_win(session)
  if session and session.active_window then
    return session:active_window()
  end
  return session and session.workspace and session.workspace.win or nil
end

---@param session table
---@param data table TableInspectCellResult from backend
function M.open(session, data)
  M.close(session)

  local cfg = config.get()
  local g = text.glyphs(cfg.ui.icons)
  local parent_win = resolve_parent_win(session)
  local parent_w = (parent_win and vim.api.nvim_win_is_valid(parent_win))
      and vim.api.nvim_win_get_width(parent_win)
    or vim.o.columns

  local use_split = parent_win ~= nil
    and vim.api.nvim_win_is_valid(parent_win)
    and not is_floating_win(parent_win)
    and parent_w >= 100
  local panel_width = use_split and math.min(50, math.max(36, math.floor(parent_w * 0.34)))
    or math.min(76, math.max(36, vim.o.columns - 8))

  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].swapfile = false
  vim.bo[buf].buflisted = false
  vim.bo[buf].filetype = "specio_inspector"
  vim.bo[buf].syntax = ""
  vim.b[buf].minihipatterns_disable = true
  vim.b[buf].snacks_statuscolumn = false

  local cell = data.cell or {}
  local src = data.source or {}
  local kind = cell.kind or "string"
  local rule = text.rule(g.rule, math.max(24, panel_width - 2))

  local lines = {}
  local hl_marks = {}

  local function push(line, hl_group, col_start, col_end)
    table.insert(lines, line)
    if hl_group then
      table.insert(hl_marks, {
        line = #lines - 1,
        hl = hl_group,
        col_start = col_start or 0,
        col_end = col_end or #line,
      })
    end
  end

  local function push_kv(label, value, val_hl)
    local prefix = " " .. label .. ": "
    local line = prefix .. value
    table.insert(lines, line)
    local lnum = #lines - 1
    table.insert(hl_marks, { line = lnum, hl = "SpecioInspectorLabel", col_start = 1, col_end = #prefix })
    if val_hl then
      table.insert(hl_marks, { line = lnum, hl = val_hl, col_start = #prefix, col_end = #line })
    end
  end

  push(" Cell Inspector", "SpecioTitle")
  push(" " .. rule, "SpecioSeparator")
  push_kv("Column", string.format("%s (#%d)", data.column_name or "", (data.col_index or 0) + 1))
  push_kv(
    "Row",
    string.format(
      "%s (record #%s)",
      text.format_int((data.view_row or 0) + 1),
      text.format_int((data.record_index or 0) + 1)
    )
  )
  push_kv(
    "Type",
    string.format("%s (column: %s)", kind, data.column_type or "string"),
    highlights.for_value(kind, cell.raw)
  )
  push_kv(
    "Size",
    text.format_bytes(cell.byte_len or 0) .. (cell.truncated and " (display truncated)" or "")
  )

  local src_label = src.path and vim.fn.fnamemodify(src.path, ":t") or (session.name or "[Buffer]")
  push_kv(
    "Source",
    string.format("%s:%d (byte %s)", src_label, src.line or 1, text.format_int(src.byte_offset or 0))
  )

  if cell.diagnostic and cell.diagnostic ~= vim.NIL then
    push_kv("Diagnostic", tostring(cell.diagnostic), "SpecioError")
  end

  push(" " .. rule, "SpecioSeparator")
  push(" Value:", "SpecioInspectorLabel")

  local display = cell.display or ""
  if kind == "null" then
    push(" null", "SpecioTypeNull")
  elseif kind == "empty" then
    push(' "" (empty string)', "SpecioTypeEmpty")
  elseif kind == "missing" then
    push(" " .. g.missing .. " (missing field in ragged row)", "SpecioTypeMissing")
  else
    local value_lines = vim.split(display, "\n", { plain = true })
    local val_hl = highlights.for_value(kind, cell.raw)
    for _, vl in ipairs(value_lines) do
      push(" " .. vl, val_hl)
    end
  end

  push("", nil)
  push(" " .. rule, "SpecioSeparator")
  push(" y Copy value   gd Jump to source   q Close", "SpecioHintDesc")

  vim.bo[buf].modifiable = true
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false

  for _, m in ipairs(hl_marks) do
    pcall(vim.api.nvim_buf_set_extmark, buf, NS, m.line, m.col_start, {
      end_col = m.col_end,
      hl_group = m.hl,
    })
  end

  local win
  if use_split then
    vim.api.nvim_set_current_win(parent_win)
    vim.cmd("botright " .. tostring(panel_width) .. "vsplit")
    win = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_buf(win, buf)
  else
    local height = math.min(math.max(12, #lines + 1), math.max(12, vim.o.lines - 6))
    local row = math.max(1, math.floor((vim.o.lines - height) / 2) - 1)
    local col = math.max(1, math.floor((vim.o.columns - panel_width) / 2))
    win = vim.api.nvim_open_win(buf, true, {
      relative = "editor",
      width = panel_width,
      height = height,
      row = row,
      col = col,
      style = "minimal",
      border = cfg.ui.border,
      title = " Cell Inspector ",
      title_pos = "left",
    })
  end

  vim.wo[win].wrap = true
  vim.wo[win].linebreak = true
  vim.wo[win].number = false
  vim.wo[win].relativenumber = false
  vim.wo[win].signcolumn = "no"
  vim.wo[win].cursorline = false

  session.inspector = { buf = buf, win = win, parent_win = parent_win, data = data }

  local function close_self()
    M.close(session)
  end

  local map_opts = { buffer = buf, silent = true, nowait = true }
  vim.keymap.set("n", "q", close_self, map_opts)
  vim.keymap.set("n", "<Esc>", close_self, map_opts)
  vim.keymap.set("n", "y", function()
    copy_to_registers(cell.raw or "", "cell value")
  end, map_opts)
  vim.keymap.set("n", "gd", function()
    close_self()
    session:jump_to_source(src)
  end, map_opts)
end

---Open the adaptive Node Inspector for a JSON / JSONL tree node.
---@param session table
---@param inspection table TreeNodeInspection from backend
function M.open_node(session, inspection)
  M.close(session)

  local cfg = config.get()
  local g = text.glyphs(cfg.ui.icons)
  local parent_win = resolve_parent_win(session)
  local parent_w = (parent_win and vim.api.nvim_win_is_valid(parent_win))
      and vim.api.nvim_win_get_width(parent_win)
    or vim.o.columns

  local use_split = parent_win ~= nil
    and vim.api.nvim_win_is_valid(parent_win)
    and not is_floating_win(parent_win)
    and parent_w >= 100
  local panel_width = use_split and math.min(54, math.max(38, math.floor(parent_w * 0.36)))
    or math.min(80, math.max(40, vim.o.columns - 8))

  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].swapfile = false
  vim.bo[buf].buflisted = false
  vim.bo[buf].filetype = "specio_inspector"
  vim.bo[buf].syntax = ""
  vim.b[buf].minihipatterns_disable = true
  vim.b[buf].snacks_statuscolumn = false

  local node = inspection.node or {}
  local src = inspection.source or {}
  local kind = node.kind or "string"
  local rule = text.rule(g.rule, math.max(24, panel_width - 2))

  local lines = {}
  local hl_marks = {}

  local function push(line, hl_group)
    table.insert(lines, line)
    if hl_group then
      table.insert(hl_marks, { line = #lines - 1, hl = hl_group, col_start = 0, col_end = #line })
    end
  end

  local function push_kv(label, value, val_hl)
    local prefix = " " .. label .. ": "
    local line = prefix .. value
    table.insert(lines, line)
    local lnum = #lines - 1
    table.insert(hl_marks, { line = lnum, hl = "SpecioInspectorLabel", col_start = 1, col_end = #prefix })
    if val_hl then
      table.insert(hl_marks, { line = lnum, hl = val_hl, col_start = #prefix, col_end = #line })
    end
  end

  push(" Node Inspector", "SpecioTitle")
  push(" " .. rule, "SpecioSeparator")
  push_kv("Node", node.label or "root", "SpecioTreeKey")
  local type_str = kind
  if node.is_container then
    type_str = string.format("%s (%s items)", kind, text.format_int(node.child_count or 0))
  end
  push_kv("Type", type_str, highlights.for_value(kind, inspection.raw_value))
  push_kv("JSONPath", node.jsonpath or "$", "SpecioTreePath")
  push_kv("Pointer", (node.pointer and node.pointer ~= "") and node.pointer or "(root)", "SpecioTreePath")
  push_kv(
    "Size",
    text.format_bytes(inspection.byte_len or 0) .. (inspection.truncated and " (display truncated)" or "")
  )

  local src_label = src.path and vim.fn.fnamemodify(src.path, ":t") or (session.name or "[Buffer]")
  push_kv(
    "Source",
    string.format("%s:%d (byte %s)", src_label, src.line or 1, text.format_int(src.byte_offset or 0))
  )

  if node.duplicate_key then
    push_kv("Warning", "Duplicate object key detected in parent object", "SpecioTreeWarn")
  end
  if node.precision_warning then
    push_kv("Precision", "Large integer (> 53-bit) preserved as exact raw text", "SpecioTreeWarn")
  end
  if node.diagnostic and node.diagnostic ~= vim.NIL then
    push_kv("Diagnostic", tostring(node.diagnostic), "SpecioError")
  end

  push(" " .. rule, "SpecioSeparator")
  push(node.is_container and " Subtree JSON:" or " Value:", "SpecioInspectorLabel")

  local display = inspection.value_display or ""
  if kind == "null" then
    push(" null", "SpecioTypeNull")
  elseif kind == "string" and display == "" then
    push(' "" (empty string)', "SpecioTypeEmpty")
  else
    local val_hl = highlights.for_value(kind, inspection.raw_value)
    for _, vl in ipairs(vim.split(display, "\n", { plain = true })) do
      push(" " .. vl, val_hl)
    end
  end

  push("", nil)
  push(" " .. rule, "SpecioSeparator")
  push(" y Value  Y Subtree  p Pointer  P Path  gd Source  q Close", "SpecioHintDesc")

  vim.bo[buf].modifiable = true
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false

  for _, m in ipairs(hl_marks) do
    pcall(vim.api.nvim_buf_set_extmark, buf, NS, m.line, m.col_start, {
      end_col = m.col_end,
      hl_group = m.hl,
    })
  end

  local win
  if use_split then
    vim.api.nvim_set_current_win(parent_win)
    vim.cmd("botright " .. tostring(panel_width) .. "vsplit")
    win = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_buf(win, buf)
  else
    local height = math.min(math.max(14, #lines + 1), math.max(14, vim.o.lines - 6))
    local row = math.max(1, math.floor((vim.o.lines - height) / 2) - 1)
    local col = math.max(1, math.floor((vim.o.columns - panel_width) / 2))
    win = vim.api.nvim_open_win(buf, true, {
      relative = "editor",
      width = panel_width,
      height = height,
      row = row,
      col = col,
      style = "minimal",
      border = cfg.ui.border,
      title = " Node Inspector ",
      title_pos = "left",
    })
  end

  vim.wo[win].wrap = true
  vim.wo[win].linebreak = true
  vim.wo[win].number = false
  vim.wo[win].relativenumber = false
  vim.wo[win].signcolumn = "no"
  vim.wo[win].cursorline = false

  session.inspector = { buf = buf, win = win, parent_win = parent_win, data = inspection }

  local function close_self()
    M.close(session)
  end

  local map_opts = { buffer = buf, silent = true, nowait = true }
  vim.keymap.set("n", "q", close_self, map_opts)
  vim.keymap.set("n", "<Esc>", close_self, map_opts)
  vim.keymap.set("n", "y", function()
    copy_to_registers(inspection.raw_value or "", "node value")
  end, map_opts)
  vim.keymap.set("n", "Y", function()
    copy_to_registers(inspection.subtree_json or "", "JSON subtree")
  end, map_opts)
  vim.keymap.set("n", "p", function()
    copy_to_registers(node.pointer or "", "JSON Pointer")
  end, map_opts)
  vim.keymap.set("n", "P", function()
    copy_to_registers(node.jsonpath or "$", "JSONPath")
  end, map_opts)
  vim.keymap.set("n", "gd", function()
    close_self()
    session:jump_to_source(src)
  end, map_opts)
end

---Open the adaptive Workbook Cell Inspector (displays original Excel ref, formula, and stored cached value).
---@param session table
---@param inspection table WorkbookCellInspection from backend
function M.open_workbook_cell(session, inspection)
  M.close(session)

  local cfg = config.get()
  local g = text.glyphs(cfg.ui.icons)
  local parent_win = resolve_parent_win(session)
  local parent_w = (parent_win and vim.api.nvim_win_is_valid(parent_win))
      and vim.api.nvim_win_get_width(parent_win)
    or vim.o.columns

  local use_split = parent_win ~= nil
    and vim.api.nvim_win_is_valid(parent_win)
    and not is_floating_win(parent_win)
    and parent_w >= 100
  local panel_width = use_split and math.min(54, math.max(38, math.floor(parent_w * 0.36)))
    or math.min(80, math.max(40, vim.o.columns - 8))

  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].swapfile = false
  vim.bo[buf].buflisted = false
  vim.bo[buf].filetype = "specio_inspector"
  vim.bo[buf].syntax = ""
  vim.b[buf].minihipatterns_disable = true
  vim.b[buf].snacks_statuscolumn = false

  local cell = inspection.cell or {}
  local kind = cell.kind or "blank"
  local formula = (inspection.formula and inspection.formula ~= vim.NIL) and inspection.formula or nil
  local rule = text.rule(g.rule, math.max(24, panel_width - 2))

  local lines = {}
  local hl_marks = {}

  local function push(line, hl_group)
    table.insert(lines, line)
    if hl_group then
      table.insert(hl_marks, { line = #lines - 1, hl = hl_group, col_start = 0, col_end = #line })
    end
  end

  local function push_kv(label, value, val_hl)
    local prefix = " " .. label .. ": "
    local line = prefix .. value
    table.insert(lines, line)
    local lnum = #lines - 1
    table.insert(hl_marks, { line = lnum, hl = "SpecioInspectorLabel", col_start = 1, col_end = #prefix })
    if val_hl then
      table.insert(hl_marks, { line = lnum, hl = val_hl, col_start = #prefix, col_end = #line })
    end
  end

  push(" Workbook Cell Inspector", "SpecioTitle")
  push(" " .. rule, "SpecioSeparator")
  push_kv("Cell", inspection.full_ref or inspection.cell_ref or "", "SpecioTitle")
  push_kv("Sheet", inspection.sheet_name or "", "SpecioKey")
  push_kv("Type", kind, highlights.for_value(kind, cell.raw))

  local merge = (inspection.merge and inspection.merge ~= vim.NIL) and inspection.merge or nil
  if merge then
    local merge_desc = merge.is_anchor
        and string.format("%s (anchor cell)", merge.range_ref)
      or string.format("%s (covered cell; value stored in anchor %s)", merge.range_ref, merge.anchor_ref)
    push_kv("Merged", merge_desc, "SpecioTreePath")
  end

  if formula then
    push_kv("Formula", formula, "SpecioFormula")
    push_kv(
      "Note",
      inspection.has_cached_value
          and "Stored cached result (Specio does not recalculate formulas)"
        or "Formula has no stored cached value in this workbook",
      "SpecioWarning"
    )
  end

  if cell.diagnostic and cell.diagnostic ~= vim.NIL then
    push_kv("Diagnostic", tostring(cell.diagnostic), "SpecioError")
  end

  push(" " .. rule, "SpecioSeparator")
  push(formula and " Cached Value:" or " Value:", "SpecioInspectorLabel")

  local display = cell.display or ""
  if kind == "blank" then
    push(formula and " (no cached value stored)" or " (blank cell)", "SpecioTypeNull")
  elseif kind == "empty" then
    push(' "" (empty string)', "SpecioTypeEmpty")
  else
    local val_hl = highlights.for_value(kind, cell.raw)
    for _, vl in ipairs(vim.split(display, "\n", { plain = true })) do
      push(" " .. vl, val_hl)
    end
  end

  -- Presentation facts from the view's source layout (source and compact views only).
  if type(inspection.presentation) == "table" and #inspection.presentation > 0 then
    push("", nil)
    push(" " .. rule, "SpecioSeparator")
    push(" Presentation:", "SpecioInspectorLabel")
    for _, f in ipairs(inspection.presentation) do
      push_kv(f[1], f[2], nil)
    end
  end

  push("", nil)
  push(" " .. rule, "SpecioSeparator")
  push(
    formula and " y Copy value   f Copy formula   q Close" or " y Copy value   q Close",
    "SpecioHintDesc"
  )

  vim.bo[buf].modifiable = true
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false

  for _, m in ipairs(hl_marks) do
    pcall(vim.api.nvim_buf_set_extmark, buf, NS, m.line, m.col_start, {
      end_col = m.col_end,
      hl_group = m.hl,
    })
  end

  local win
  if use_split then
    vim.api.nvim_set_current_win(parent_win)
    vim.cmd("botright " .. tostring(panel_width) .. "vsplit")
    win = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_buf(win, buf)
  else
    local height = math.min(math.max(12, #lines + 1), math.max(12, vim.o.lines - 6))
    local row = math.max(1, math.floor((vim.o.lines - height) / 2) - 1)
    local col = math.max(1, math.floor((vim.o.columns - panel_width) / 2))
    win = vim.api.nvim_open_win(buf, true, {
      relative = "editor",
      width = panel_width,
      height = height,
      row = row,
      col = col,
      style = "minimal",
      border = cfg.ui.border,
      title = " Workbook Cell Inspector ",
      title_pos = "left",
    })
  end

  vim.wo[win].wrap = true
  vim.wo[win].linebreak = true
  vim.wo[win].number = false
  vim.wo[win].relativenumber = false
  vim.wo[win].signcolumn = "no"
  vim.wo[win].cursorline = false

  session.inspector = { buf = buf, win = win, parent_win = parent_win, data = inspection }

  local function close_self()
    M.close(session)
  end

  local map_opts = { buffer = buf, silent = true, nowait = true }
  vim.keymap.set("n", "q", close_self, map_opts)
  vim.keymap.set("n", "<Esc>", close_self, map_opts)
  vim.keymap.set("n", "y", function()
    copy_to_registers(cell.raw or "", "cell value")
  end, map_opts)
  if formula then
    vim.keymap.set("n", "f", function()
      copy_to_registers(formula, "formula")
    end, map_opts)
  end
end

---Open the adaptive Event Inspector for a log / event stream entry (multiline stack traces & structured fields).
---@param session table
---@param inspection table EventInspection from backend
function M.open_event(session, inspection)
  M.close(session)

  local cfg = config.get()
  local g = text.glyphs(cfg.ui.icons)
  local parent_win = resolve_parent_win(session)
  local parent_w = (parent_win and vim.api.nvim_win_is_valid(parent_win))
      and vim.api.nvim_win_get_width(parent_win)
    or vim.o.columns

  local use_split = parent_win ~= nil
    and vim.api.nvim_win_is_valid(parent_win)
    and not is_floating_win(parent_win)
    and parent_w >= 100
  local panel_width = use_split and math.min(58, math.max(40, math.floor(parent_w * 0.40)))
    or math.min(84, math.max(40, vim.o.columns - 8))

  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].swapfile = false
  vim.bo[buf].buflisted = false
  vim.bo[buf].filetype = "specio_inspector"
  vim.bo[buf].syntax = ""
  vim.b[buf].minihipatterns_disable = true
  vim.b[buf].snacks_statuscolumn = false

  local src = inspection.source or {}
  local sev = inspection.severity or "unknown"
  local sev_hl = highlights.for_severity(sev)
  local rule = text.rule(g.rule, math.max(24, panel_width - 2))

  local lines = {}
  local hl_marks = {}

  local function push(line, hl_group)
    table.insert(lines, line)
    if hl_group then
      table.insert(hl_marks, { line = #lines - 1, hl = hl_group, col_start = 0, col_end = #line })
    end
  end

  local function push_kv(label, value, val_hl)
    local prefix = " " .. label .. ": "
    local line = prefix .. value
    table.insert(lines, line)
    local lnum = #lines - 1
    table.insert(hl_marks, { line = lnum, hl = "SpecioInspectorLabel", col_start = 1, col_end = #prefix })
    if val_hl then
      table.insert(hl_marks, { line = lnum, hl = val_hl, col_start = #prefix, col_end = #line })
    end
  end

  push(" Event Inspector", "SpecioTitle")
  push(" " .. rule, "SpecioSeparator")
  push_kv(
    "Event",
    string.format(
      "#%s (view #%s)",
      text.format_int((inspection.event_index or 0) + 1),
      text.format_int((inspection.view_index or 0) + 1)
    )
  )
  push_kv("Severity", inspection.severity_label or sev:upper(), sev_hl)
  if inspection.timestamp and inspection.timestamp ~= vim.NIL and inspection.timestamp ~= "" then
    push_kv("Timestamp", tostring(inspection.timestamp), "SpecioTypeDate")
  end

  local lc = inspection.line_count or 1
  local line_desc = lc > 1
      and string.format(
        "%s..%s (%d lines)",
        text.format_int(inspection.start_line or 1),
        text.format_int((inspection.start_line or 1) + lc - 1),
        lc
      )
    or text.format_int(inspection.start_line or 1)
  push_kv("Lines", line_desc, "SpecioRowNumber")
  push_kv(
    "Size",
    text.format_bytes(inspection.byte_len or 0) .. (inspection.truncated and " (display truncated)" or "")
  )

  local src_label = src.path and vim.fn.fnamemodify(src.path, ":t") or (session.name or "[Buffer]")
  push_kv(
    "Source",
    string.format("%s:%d (byte %s)", src_label, src.line or 1, text.format_int(src.byte_offset or 0))
  )

  -- Structured fields (for JSON, logfmt, syslog events)
  local fields = inspection.fields
  if type(fields) == "table" and next(fields) ~= nil then
    push(" " .. rule, "SpecioSeparator")
    push(" Fields:", "SpecioInspectorLabel")
    local keys = {}
    for k in pairs(fields) do
      table.insert(keys, k)
    end
    table.sort(keys)
    for _, k in ipairs(keys) do
      push_kv("  " .. tostring(k), tostring(fields[k]), "SpecioTypeString")
    end
  end

  push(" " .. rule, "SpecioSeparator")
  push(lc > 1 and " Message & Stack Trace:" or " Message:", "SpecioInspectorLabel")

  local display = inspection.message_display or ""
  for idx, vl in ipairs(vim.split(display, "\n", { plain = true })) do
    local hl = (idx == 1) and "SpecioEventMessage" or "SpecioStatus"
    push(" " .. vl, hl)
  end

  push("", nil)
  push(" " .. rule, "SpecioSeparator")
  push(" y Copy raw event   gd Jump to source   q Close", "SpecioHintDesc")

  vim.bo[buf].modifiable = true
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false

  for _, m in ipairs(hl_marks) do
    pcall(vim.api.nvim_buf_set_extmark, buf, NS, m.line, m.col_start, {
      end_col = m.col_end,
      hl_group = m.hl,
    })
  end

  local win
  if use_split then
    vim.api.nvim_set_current_win(parent_win)
    vim.cmd("botright " .. tostring(panel_width) .. "vsplit")
    win = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_buf(win, buf)
  else
    local height = math.min(math.max(14, #lines + 1), math.max(14, vim.o.lines - 6))
    local row = math.max(1, math.floor((vim.o.lines - height) / 2) - 1)
    local col = math.max(1, math.floor((vim.o.columns - panel_width) / 2))
    win = vim.api.nvim_open_win(buf, true, {
      relative = "editor",
      width = panel_width,
      height = height,
      row = row,
      col = col,
      style = "minimal",
      border = cfg.ui.border,
      title = " Event Inspector ",
      title_pos = "left",
    })
  end

  vim.wo[win].wrap = true
  vim.wo[win].linebreak = true
  vim.wo[win].number = false
  vim.wo[win].relativenumber = false
  vim.wo[win].signcolumn = "no"
  vim.wo[win].cursorline = false

  session.inspector = { buf = buf, win = win, parent_win = parent_win, data = inspection }

  local function close_self()
    M.close(session)
  end

  local map_opts = { buffer = buf, silent = true, nowait = true }
  vim.keymap.set("n", "q", close_self, map_opts)
  vim.keymap.set("n", "<Esc>", close_self, map_opts)
  vim.keymap.set("n", "y", function()
    copy_to_registers(inspection.raw_text or "", "raw event")
  end, map_opts)
  vim.keymap.set("n", "gd", function()
    close_self()
    session:jump_to_source(src)
  end, map_opts)
end

---@param session table
---@param opts table|nil { restore_focus?: boolean }
function M.close(session, opts)
  opts = opts or {}
  if not session or not session.inspector then
    return
  end
  local insp = session.inspector
  session.inspector = nil
  if insp.win and vim.api.nvim_win_is_valid(insp.win) then
    pcall(vim.api.nvim_win_close, insp.win, true)
  end
  if insp.buf and vim.api.nvim_buf_is_valid(insp.buf) then
    pcall(vim.api.nvim_buf_delete, insp.buf, { force = true })
  end
  if opts.restore_focus ~= false and not session.closed then
    local target = resolve_parent_win(session)
    if target and vim.api.nvim_win_is_valid(target) then
      pcall(vim.api.nvim_set_current_win, target)
    end
  end
end

return M
