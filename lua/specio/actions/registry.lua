local config = require("specio.config")

local M = {}
local ordered, by_id = {}, {}
local data_category = "Data exploration"
local workspace_category = "Workspace"

local function add(id, label, icon, category, execute, opts)
  local action = opts or {}
  action.id, action.label, action.icon = id, label, icon
  action.category, action.execute = category, execute
  ordered[#ordered + 1] = action
  by_id[id] = action
end

local function call(method, ...)
  local args = { ... }
  return function(ctx, ...)
    if select("#", ...) > 0 then
      return ctx.controller[method](ctx.controller, ...)
    end
    return ctx.controller[method](ctx.controller, unpack(args))
  end
end

local function picker(method)
  return function(ctx)
    require("specio.ui.picker")[method](ctx.controller)
  end
end

local function method_action(id, label, icon, keys, handlers, opts)
  opts = opts or {}
  opts.keys = keys
  opts.handlers = handlers
  add(id, label, icon, data_category, function(ctx, ...)
    return handlers[ctx.view](ctx, ...)
  end, opts)
end

local function each(views, handler)
  local result = {}
  for _, view in ipairs(views) do
    result[view] = handler
  end
  return result
end

local grids = { "table", "workbook" }
local searchable = { "table", "tree", "workbook", "events" }

local function filter_active(ctx)
  local session = ctx.session
  if ctx.view == "events" or ctx.view == "analytics" then
    return require("specio.views.events").format_filter_badge(session.active_event_filter) ~= nil
  end
  return #(session.active_filters and session.active_filters.filters or {}) > 0
end

local function has_matches(ctx)
  return #(ctx.controller.search_matches or {}) > 0
end

local function has_target(ctx)
  local view = ctx.controller
  if ctx.view == "tree" then
    return view:current_node() ~= nil
  elseif ctx.view == "events" then
    return view:event_count() > 0
  end
  return view:row_count() > 0
    and (ctx.view == "table" and view:current_actual_col() ~= nil
      or ctx.view == "workbook" and view:col_count() > 0)
end

local function stream_action(method)
  return function(ctx)
    local stream = ctx.session.views.events
    return stream[method](stream)
  end
end

method_action("filter", "Filter data", "filter", "filter", {
  table = picker("open_filter_builder"),
  events = call("open_filter_builder"),
  analytics = stream_action("open_filter_builder"),
}, { description = "Narrow rows or events using conditions", keywords = { "where", "severity", "conditions" } })

method_action("clear_filters", "Clear filters", "filter", "clear_filters", {
  table = call("set_filters", { combinator = "and", filters = {} }),
  events = call("clear_filter"),
  analytics = stream_action("clear_filter"),
}, { available = filter_active })

method_action("sort", "Sort columns", "sort", "sort", { table = picker("open_sort_builder") }, {
  description = "Change the order of rows using one or more columns",
  aliases = { "order by" },
  keywords = { "ascending", "descending" },
})
method_action("clear_sort", "Clear sort order", "sort", "clear_sort", { table = call("set_sort", {}) }, {
  available = function(ctx) return #(ctx.session.active_sort or {}) > 0 end,
})

local search_handlers = each(searchable, call("prompt_search"))
search_handlers.table = picker("open_search_prompt")
method_action("search", "Search values", "search", "search", search_handlers, {
  description = "Find text or regular-expression matches in the current view",
  aliases = { "find", "grep" },
  keywords = { "regex", "keys", "formulas" },
})
method_action("next_match", "Next search match", "search", "next_match",
  each(searchable, call("next_match", 1)), { available = has_matches })
method_action("prev_match", "Previous search match", "search", "prev_match",
  each(searchable, call("next_match", -1)), { available = has_matches })

method_action("inspect", "Inspect current cell", "inspector", "inspect", {
  table = call("inspect_current_cell"),
  workbook = call("inspect_current"),
  tree = call("inspect_current"),
  events = call("inspect_current"),
}, {
  labels = { tree = "Inspect current node", events = "Inspect current event" },
  description = "See the full value and source metadata",
  available = function(ctx)
    return has_target(ctx) or (ctx.view == "tree" and ctx.controller:current_row_entry() ~= nil)
  end,
})
method_action("columns", "Manage columns", "columns", "columns", { table = picker("open_column_manager") }, {
  description = "Change column visibility and order",
  keywords = { "hide", "show", "reorder" },
})
method_action("autofit", "Autofit column", "columns", "autofit", each(grids, call("autofit", false)), {
  description = "Fit the active column to its loaded text",
  keywords = { "resize", "width" },
})
method_action("autofit_all", "Autofit visible columns", "columns", "autofit_all", each(grids, call("autofit", true)))
method_action("resize_wider", "Widen column", "columns", "resize_wider", each(grids, call("resize_current_column", 4)))
method_action("resize_narrower", "Narrow column", "columns", "resize_narrower", each(grids, call("resize_current_column", -4)))
method_action("select", "Toggle range selection", "table", "select", each(grids, call("toggle_selection")), {
  available = has_target,
})
method_action("yank", "Copy cell or selection", "copy", "yank", {
  table = call("yank_selection"),
  workbook = call("yank_selection"),
  tree = call("yank_current", false),
  events = call("yank_current"),
}, {
  labels = { tree = "Copy node value", events = "Copy raw event" },
  keywords = { "yank", "clipboard" },
  available = has_target,
})
method_action("export", "Export data", "export", "export", {
  table = picker("open_export_builder"),
  workbook = call("open_export_prompt"),
}, { description = "Export data as CSV, TSV, or JSON" })

method_action("goto_row", "Go to row", "goto", "goto_row", {
  table = call("prompt_goto_row"),
  tree = call("prompt_goto_row"),
  workbook = call("prompt_goto_row"),
  events = call("prompt_goto_row"),
  raw = call("prompt_goto_line"),
}, { labels = { tree = "Go to visible node", workbook = "Go to cell or row", events = "Go to event", raw = "Go to line" } })
method_action("goto_source", "Jump to source", "goto", "goto_source",
  each({ "table", "tree", "events" }, call("goto_source")), { available = has_target })

local function tree(id, label, icon, lhs, method, opts, ...)
  opts = opts or {}
  opts.lhs = lhs
  method_action(id, label, icon, nil, { tree = call(method, ...) }, opts)
end

local function container(ctx)
  local node = ctx.controller:current_node()
  return node and node.is_container
end

tree("toggle_node", "Expand or collapse node", "tree", { "<Space>", "l", "<Right>" }, "toggle_current",
  { available = function(ctx)
    local row = ctx.controller:current_row_entry()
    return container(ctx) or (row and row.kind == "load_more")
  end })
tree("parent_node", "Collapse node or go to parent", "tree", { "h", "<Left>" }, "collapse_or_parent")
tree("expand_tree", "Expand subtree", "tree", "E", "expand_recursive_current", { available = container }, 4)
tree("collapse_tree", "Collapse tree", "tree", "C", "collapse_all")
tree("next_sibling", "Next sibling node", "tree", { "]n", "J" }, "jump_sibling", nil, 1)
tree("prev_sibling", "Previous sibling node", "tree", { "[n", "K" }, "jump_sibling", nil, -1)
tree("copy_subtree", "Copy JSON subtree", "copy", "Y", "yank_current", { available = has_target }, true)
tree("copy_pointer", "Copy JSON Pointer", "copy", "gp", "yank_path", { available = has_target }, false)
tree("copy_path", "Copy JSONPath", "copy", "gP", "yank_path", { available = has_target }, true)
local jsonl = { available = function(ctx) return ctx.session.format == "jsonl" end }
tree("next_record", "Next JSONL record", "tree", "]r", "step_jsonl_record", vim.deepcopy(jsonl), 1)
tree("prev_record", "Previous JSONL record", "tree", "[r", "step_jsonl_record", jsonl, -1)

local function workbook(id, label, icon, lhs, method, opts, ...)
  opts = opts or {}
  opts.lhs = lhs
  method_action(id, label, icon, opts.key, { workbook = call(method, ...) }, opts)
end

local function source_grid(ctx)
  return ctx.controller:_absolute()
end

workbook("sheets", "Pick worksheet", "workbook", "w", "open_sheet_picker")
workbook("next_sheet", "Next worksheet", "workbook", "]s", "step_sheet", nil, 1)
workbook("prev_sheet", "Previous worksheet", "workbook", "[s", "step_sheet", nil, -1)
workbook("dataset", "Project worksheet to Dataset mode", "table", "d", "open_dataset_prompt", {
  description = "Choose a worksheet range to explore as a table", keywords = { "analysis", "range" },
})
workbook("freeze", "Freeze panes at cursor", "freeze", nil, "freeze_at", { key = "freeze", available = source_grid })
workbook("unfreeze", "Unfreeze panes", "freeze", nil, "unfreeze", { key = "unfreeze", available = source_grid })
workbook("toggle_hidden", "Toggle hidden rows and columns", "columns", nil, "toggle_reveal_hidden",
  { key = "toggle_hidden", available = source_grid })
workbook("toggle_wrap", "Toggle wrapping", "columns", nil, "toggle_wrap", { key = "toggle_wrap" })
workbook("gridlines", "Toggle gridlines", "table", nil, "toggle_gridlines")
workbook("reset_view", "Reset worksheet view", "refresh", nil, "reset_view")
for _, mode in ipairs({ "source", "compact", "semantic" }) do
  workbook("presentation." .. mode, "Use " .. mode .. " presentation", "workbook", nil, "set_presentation", {
    available = function(ctx) return ctx.controller:presentation() ~= mode end,
  }, mode)
end

local function follow_label(ctx)
  local stream = ctx.session.views.events
  return stream:is_paused() and "Resume live follow"
    or (stream:is_following() and "Pause live follow" or "Start live follow")
end
method_action("follow", "Toggle live follow", "events", nil, {
  events = call("toggle_follow"),
  analytics = stream_action("toggle_follow"),
}, {
  lhs = "<Space>", label_for = follow_label, keywords = { "pause", "resume", "tail" },
})
for _, spec in ipairs({
  { "next_error", "Next error", "]e", { "error", "fatal" }, true, "error/fatal" },
  { "prev_error", "Previous error", "[e", { "error", "fatal" }, false, "error/fatal" },
  { "next_warning", "Next warning", "]w", { "warn" }, true, "warning" },
  { "prev_warning", "Previous warning", "[w", { "warn" }, false, "warning" },
}) do
  method_action(spec[1], spec[2], "events", nil, { events = call("jump_severity", spec[4], spec[5], spec[6]) },
    { lhs = spec[3], available = has_target })
end

local function clear_search(ctx)
  local view = ctx.controller
  if view.selection then
    if ctx.view == "table" then
      view:clear_selection()
    else
      view.selection = nil
      view:render()
    end
  elseif view.search_query then
    view:clear_search()
    view:render()
  end
end

local function can_return_to_chart(ctx)
  return ctx.view == "events" and ctx.session.views.analytics.drill_origin ~= nil
end

local clear_handlers = each(searchable, clear_search)
clear_handlers.events = function(ctx)
  if not ctx.session.views.analytics:return_from_drill() then clear_search(ctx) end
end
method_action("clear_context", "Clear selection or search", "close", nil, clear_handlers, {
  lhs = "<Esc>",
  labels = { tree = "Clear search", events = "Clear search" },
  label_for = function(ctx) return can_return_to_chart(ctx) and "Back to chart" or nil end,
  available = function(ctx)
    return can_return_to_chart(ctx) or ctx.controller.selection ~= nil or ctx.controller.search_query ~= nil
  end,
})

function M.switch_view(ctx, view, level)
  local ok, reason = ctx.session:switch_view(view)
  if not ok then
    vim.notify("Specio: " .. reason, level or vim.log.levels.WARN)
  end
  return ok
end

local function primary(session)
  for _, view in ipairs({ "table", "events", "tree", session.available_views[1] }) do
    if view ~= "raw" and vim.tbl_contains(session.available_views, view) then
      return view
    end
  end
end

local from = {
  table = { tree = "@table", events = "@table" },
  tree = { table = "@tree" },
  workbook = { table = "W" },
  events = { table = "E", analytics = "E" },
  analytics = { events = "@analytics" },
  raw = { table = "@raw", tree = "@raw", events = "@raw", workbook = "@raw", analytics = "@raw" },
}
local view_names = { table = "Table", tree = "Tree", workbook = "Workbook", events = "Event Stream", analytics = "Analytics", raw = "Raw" }
function M.view_label(view)
  return view_names[view] or (view == "inspector" and "Inspector" or "Global")
end

for _, target in ipairs({ "table", "tree", "workbook", "events", "analytics", "raw" }) do
  local label = target == "analytics" and "Open log analytics" or "Open " .. view_names[target] .. " view"
  add("view." .. target, label, target, workspace_category, function(ctx)
    M.switch_view(ctx, target, vim.log.levels.INFO)
  end, {
    keywords = target == "analytics" and { "chart", "dashboard", "logs" } or nil,
    available = function(ctx)
      return ctx.session and ctx.view ~= "inspector" and ctx.view ~= target
        and vim.tbl_contains(ctx.session.available_views, target)
    end,
    key_for = function(ctx)
      if ctx.view == "raw" and primary(ctx.session) == target then
        return target == "table" and "@table" or "T"
      end
      return from[target][ctx.view]
    end,
  })
end

function M.open_chart(ctx, mode, choose_field)
  local view = ctx.session.views.analytics
  if ctx.view == "analytics" or M.switch_view(ctx, "analytics") then
    view:change_mode(mode)
    if mode == "fields" and (choose_field or not view.field)
        or (mode == "metric" or mode == "histogram") and (choose_field or not view.metric) then
      view:pick_field(mode)
    end
  end
end

local function has_analytics(ctx)
  return vim.tbl_contains(ctx.session.available_views, "analytics")
end

for _, chart in ipairs({
  { "overview", "Show log dashboard" },
  { "volume", "Chart event volume" },
  { "severity", "Chart severity over time" },
  { "fields", "Chart field distribution" },
  { "metric", "Plot numeric field" },
  { "histogram", "Chart numeric histogram" },
  { "heatmap", "Show activity heatmap" },
  { "errors", "Rank frequent errors" },
}) do
  local run = function(ctx)
    M.open_chart(ctx, chart[1], true)
  end
  local function available(ctx)
    if not has_analytics(ctx) then return false end
    local data = ctx.session.views.analytics.chart
    if not data then return true end
    local mode = chart[1]
    if mode == "fields" then return #data.fields > 0 end
    if mode == "metric" or mode == "histogram" then
      return vim.iter(data.fields):any(function(field) return field.numeric > 0 end)
    end
    if mode == "volume" or mode == "severity" or mode == "heatmap" then return data.timed > 0 end
    return true
  end
  method_action("chart." .. chart[1], chart[2], "chart", nil,
    { events = run, analytics = run }, { available = available, keywords = { "chart", "analytics" } })
end

local function analytics_action(id, label, icon, lhs, method, available)
  method_action(id, label, icon, nil, { analytics = call(method) },
    { lhs = lhs, available = available, keywords = { "chart" } })
end

analytics_action("chart_drill", "Drill down to events", "events", "<CR>", "drill",
  function(ctx) return #ctx.controller.targets > 0 end)
analytics_action("chart_select_range", "Select a range of time buckets", "table", "v", "toggle_range", function(ctx)
  local view = ctx.controller
  return view.targets[view.selected] and view.targets[view.selected].time ~= nil
end)
analytics_action("chart_preview", "Toggle event preview", "events", "P", "toggle_preview")
analytics_action("chart_range", "Change time range", "filter", "t", "pick_range")
analytics_action("chart_interval", "Change aggregation interval", "chart", "i", "pick_interval")
analytics_action("chart_export", "Export chart data", "export", "e", "export",
  function(ctx) return ctx.controller.chart ~= nil end)
analytics_action("chart_statistic", "Change metric statistic", "chart", "m", "show_metric_stat",
  function(ctx) return ctx.controller.mode == "metric" end)
analytics_action("chart_patterns", "Toggle grouping of error patterns", "chart", "p", "toggle_patterns",
  function(ctx) return ctx.controller.mode == "overview" or ctx.controller.mode == "errors" end)

add("switch", "Switch workspace", "workspaces", workspace_category, function(_, query)
  require("specio.ui.switcher").open({ query = query })
end, { keys = "workspaces", global = true, keywords = { "list", "buffers" } })

add("refresh", "Refresh source", "refresh", workspace_category, function(ctx)
  ctx.session:refresh()
end, { keys = "refresh", workspace = true, keywords = { "reload", "stale" } })

add("close", "Close workspace", "close", workspace_category, function(ctx)
  ctx.session:close()
end, { keys = "close", workspace = true })

add("actions", "Open actions", "actions", workspace_category, function(ctx)
  require("specio.ui.palette").open(ctx)
end, { keys = "help", workspace = true, inspector = true, discovery = true })

add("reference", "Keyboard reference", "help", workspace_category, function(ctx)
  require("specio.ui.help").open(ctx)
end, { workspace = true, inspector = true, keywords = { "help", "keymaps", "shortcuts" } })

add("open", "Open file", "raw", workspace_category, function()
  require("specio.ui.modal").input({ title = "Open file in Specio", icon = "raw", completion = "file" }, function(path)
    if path and vim.trim(path) ~= "" then
      require("specio.session").open({ path = vim.trim(path) })
    end
  end)
end, { global = true })

local function supports(action, ctx)
  if not ctx.session then
    return action.global
  elseif ctx.view == "inspector" then
    return action.inspector or action.id == "switch"
  elseif action.handlers then
    return action.handlers[ctx.view] ~= nil
  end
  return action.global or action.workspace or action.key_for ~= nil
end

function M.label(action, ctx)
  return (action.label_for and action.label_for(ctx)) or (action.labels and action.labels[ctx.view]) or action.label
end

function M.get(id)
  return by_id[id]
end

function M.list(ctx, reference)
  local result = {}
  local function append(action)
    if (reference or not action.discovery) and supports(action, ctx)
        and ((reference and action.handlers) or not action.available or action.available(ctx)) then
      result[#result + 1] = action
    end
  end
  for _, action in ipairs(ctx.panel and ctx.panel.actions or {}) do
    append(action)
  end
  for _, action in ipairs(ordered) do
    append(action)
  end
  return result
end

function M.keys(action, ctx)
  local km = config.get().keymaps
  if not km.enabled and not action.inspector_keys then
    return {}
  end
  local value = action.keys and km[action.keys] or action.lhs
  if action.key_for and ctx.view then
    value = action.key_for(ctx)
  end
  if type(value) == "string" and vim.startswith(value, "@") then
    value = km[value:sub(2)]
  end
  if type(value) == "table" then
    return value
  end
  return type(value) == "string" and value ~= "" and { value } or {}
end

function M.key_label(key)
  local names = { ["<CR>"] = "Enter", ["<Space>"] = "Space", ["<Esc>"] = "Esc" }
  return names[key] or key
end

function M.shortcut(action, ctx, all)
  local keys = M.keys(action, ctx)
  local shown = {}
  local function effective(key)
    if not ctx.win or vim.api.nvim_get_current_buf() ~= ctx.buf then
      return true
    end
    local mapping = vim.fn.maparg(key, "n", false, true)
    return mapping.buffer == 1 and mapping.desc == "Specio: " .. action.label
  end
  for _, key in ipairs(keys) do
    if effective(key) then
      shown[#shown + 1] = M.key_label(key)
      if not all then break end
    end
  end
  return table.concat(shown, " / ")
end

function M.run(action, ctx, ...)
  if action and supports(action, ctx) and (not ctx.session or not ctx.session.closed)
      and (not action.available or action.available(ctx)) then
    action.execute(ctx, ...)
    return true
  end
  return false
end

function M.bind(ctx)
  local function bind(action)
    if not supports(action, ctx) then return end
    for _, key in ipairs(M.keys(action, ctx)) do
      vim.keymap.set("n", key, function()
        local current = vim.tbl_extend("force", ctx, { win = vim.api.nvim_get_current_win() })
        action.execute(current)
      end, { buffer = ctx.buf, silent = true, nowait = true, desc = "Specio: " .. action.label })
    end
  end
  for _, action in ipairs(ordered) do
    if not action.discovery then bind(action) end
  end
  for _, action in ipairs(ctx.panel and ctx.panel.actions or {}) do bind(action) end
  bind(by_id.actions)
end

return M
