local config = require("specio.config")
local frame = require("specio.ui.frame")
local highlights = require("specio.ui.highlights")
local text = require("specio.utils.text")
local chrome = require("specio.ui.chrome")
local icons = require("specio.ui.icons")
local registry = require("specio.actions.registry")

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

local function inspector_action(id, label, icon, lhs, execute)
  return {
    id = "inspector." .. id,
    label = label,
    icon = icon,
    category = "Inspection",
    lhs = lhs,
    execute = execute,
    inspector = true,
    inspector_keys = true,
  }
end

local function copy(id, label, lhs, value)
  return inspector_action(id, "Copy " .. label, "copy", lhs, function()
    copy_to_registers(type(value) == "string" and value or "", label)
  end)
end

local function source_action(session, location)
  return inspector_action("source", "Jump to source", "goto", "gd", function()
    M.close(session)
    session:jump_to_source(location)
  end)
end

local function panel(session, title, data)
  M.close(session)
  local cfg = config.get()
  local g = text.glyphs(cfg.ui.icons)
  local parent = resolve_parent_win(session)
  local parent_width = parent and vim.api.nvim_win_is_valid(parent) and vim.api.nvim_win_get_width(parent) or 0
  local split = parent_width >= 100 and not is_floating_win(parent)
  local width = split and math.min(54, math.floor(parent_width * 0.36)) or math.max(1, math.min(78, vim.o.columns - 6))
  local lines, marks = {}, {}

  local function mark(line, start_col, end_col, hl, priority)
    if end_col > start_col then
      marks[#marks + 1] = { line, start_col, end_col, hl, priority }
    end
  end

  local function push(line, hl)
    if hl then mark(#lines, 0, #line, hl) end
    lines[#lines + 1] = line
  end

  local function push_kv(label, value, hl)
    local prefix = " " .. label .. "  "
    local value_lines = vim.split(tostring(value), "\n", { plain = true })
    for i, item in ipairs(value_lines) do
      if i == 1 then
        mark(#lines, 1, #prefix, "SpecioInspectorLabel")
      end
      mark(#lines, #prefix, #prefix + #item, hl or "SpecioText")
      push((i == 1 and prefix or string.rep(" ", #prefix)) .. item)
    end
  end

  local rule = " " .. text.rule(g.rule, math.max(0, width - 2))
  push(text.fit_cell(" " .. icons.get("inspector") .. " " .. title, width, "left", g.ellipsis, false), "SpecioTitle")
  push(rule, "SpecioSeparator")

  local function open(actions)
    local buf = frame.buffer("specio_inspector")

    actions[#actions + 1] = inspector_action("close", "Close inspector", "close", { "q", "<Esc>" }, function()
      M.close(session)
    end)
    local info = { buf = buf, parent_win = parent, data = data, actions = actions }
    local ctx = { session = session, view = "inspector", panel = info, buf = buf }

    if cfg.ui.show_help then
      push("")
      push(rule, "SpecioSeparator")
      local hints = {}
      for _, action in ipairs(actions) do hints[#hints + 1] = { action, action.label } end
      chrome.hints(lines, mark, ctx, hints, width, g)
    end

    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    vim.bo[buf].modifiable = false
    for _, m in ipairs(marks) do
      vim.api.nvim_buf_set_extmark(buf, NS, m[1], m[2], { end_col = m[3], hl_group = m[4], priority = m[5] })
    end

    local win
    if split then
      win = frame.open(buf, true, { win = parent, split = "right", width = width })
    else
      local height = math.max(1, math.min(#lines, vim.o.lines - vim.o.cmdheight - 4))
      win = frame.open(buf, true, frame.center(width, height))
    end
    frame.style(win)
    vim.wo[win].wrap = true
    vim.wo[win].linebreak = true
    vim.wo[win].number = false
    vim.wo[win].relativenumber = false
    vim.wo[win].signcolumn = "no"
    vim.wo[win].cursorline = false
    vim.wo[win].statuscolumn = ""
    vim.wo[win].winbar = ""

    info.win = win
    session.inspector = info
    vim.api.nvim_create_autocmd("BufWipeout", {
      buffer = buf,
      once = true,
      callback = function()
        if session.inspector == info then session.inspector = nil end
      end,
    })
    registry.bind(ctx)
  end
  return push, push_kv, open, rule, g
end

function M.open(session, data)
  local push, push_kv, open, rule, g = panel(session, "Cell Inspector", data)
  local cell = data.cell or {}
  local src = data.source or {}
  local kind = cell.kind or "string"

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

  open({
    copy("value", "cell value", "y", cell.raw),
    source_action(session, src),
  })
end

function M.open_node(session, inspection)
  local push, push_kv, open, rule = panel(session, "Node Inspector", inspection)
  local node = inspection.node or {}
  local src = inspection.source or {}
  local kind = node.kind or "string"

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

  local actions = { copy("value", "node value", "y", inspection.raw_value) }
  local subtree = copy("subtree", "JSON subtree", "Y", inspection.subtree_json)
  subtree.available = function() return node.is_container end
  vim.list_extend(actions, {
    subtree,
    copy("pointer", "JSON Pointer", "p", node.pointer),
    copy("path", "JSONPath", "P", node.jsonpath or "$"),
    source_action(session, src),
  })
  open(actions)
end

function M.open_workbook_cell(session, inspection)
  local push, push_kv, open, rule = panel(session, "Workbook Cell Inspector", inspection)
  local cell = inspection.cell or {}
  local kind = cell.kind or "blank"
  local formula = (inspection.formula and inspection.formula ~= vim.NIL) and inspection.formula or nil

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

  local actions = { copy("value", "cell value", "y", cell.raw) }
  if formula then actions[#actions + 1] = copy("formula", "formula", "f", formula) end
  open(actions)
end

function M.open_event(session, inspection)
  local push, push_kv, open, rule = panel(session, "Event Inspector", inspection)
  local src = inspection.source or {}
  local sev = inspection.severity or "unknown"
  local sev_hl = highlights.for_severity(sev)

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

  open({
    copy("event", "raw event", "y", inspection.raw_text),
    source_action(session, src),
  })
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
