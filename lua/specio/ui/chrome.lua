local registry = require("specio.actions.registry")
local context = require("specio.actions.context")
local config = require("specio.config")
local icons = require("specio.ui.icons")
local text = require("specio.utils.text")

local M = {}

local width = vim.api.nvim_strwidth

local function single_line(value)
  return (value:gsub("%c", " "))
end

local function render(lines, mark, chunks, max_width, ellipsis, surface)
  local buf_line = #lines
  local pos, remaining = 0, max_width
  local parts = {}
  for _, chunk in ipairs(chunks) do
    if remaining <= 0 then break end
    local value = single_line(chunk[1])
    local cells = width(value)
    if cells > remaining then
      value = text.truncate_display(value, remaining, ellipsis)
      cells = width(value)
    end
    parts[#parts + 1] = value
    if chunk[2] then mark(buf_line, pos, pos + #value, chunk[2], 110) end
    pos = pos + #value
    remaining = remaining - cells
  end
  if surface then
    parts[#parts + 1] = string.rep(" ", remaining)
    mark(buf_line, 0, pos + remaining, surface, 85)
  end
  lines[#lines + 1] = table.concat(parts)
end

function M.header(lines, mark, session, view, loading, win_width, g, state)
  local name = single_line(session.name or "Untitled")
  local badge = view:upper()
  local tokens = { { badge, "SpecioBadge" } }
  local right_width = width(badge) + 1

  local function right(value, hl, first)
    value = single_line(value)
    local w = width(value) + 2
    if right_width + w <= win_width - 12 then
      table.insert(tokens, first and 1 or #tokens + 1, { value, hl })
      right_width = right_width + w
    end
  end
  if session.stale then right(g.stale, "SpecioStale") end
  if loading then right(loading, "SpecioLoading") end
  if state then right(state[1], state[2]) end
  if session.format then right(session.format:upper(), "SpecioStatus", true) end

  local brand = " " .. icons.get(view) .. " SPECIO  "
  local available = math.max(0, win_width - right_width - 1)
  if width(brand) + 4 > available then brand = " " end
  name = text.truncate_display(name, math.max(0, available - width(brand)), g.ellipsis)
  if right_width + #brand > win_width then brand = "" end

  local chunks = {
    { brand, "SpecioTitle" },
    { name, "SpecioText" },
    { string.rep(" ", math.max(0, win_width - width(brand .. name) - right_width)) },
  }
  for i, token in ipairs(tokens) do
    if i > 1 then chunks[#chunks + 1] = { "  " } end
    chunks[#chunks + 1] = token
  end
  chunks[#chunks + 1] = { " " }
  render(lines, mark, chunks, win_width, g.ellipsis, "SpecioChrome")
end

function M.status(lines, mark, segments, win_width, g)
  local chunks = { { " " } }
  for i, segment in ipairs(segments) do
    if i > 1 then chunks[#chunks + 1] = { g.sep, "SpecioStatus" } end
    chunks[#chunks + 1] = type(segment) == "table" and segment or { segment, "SpecioStatus" }
  end
  render(lines, mark, chunks, win_width, g.ellipsis)
end

local hints = {
  table = { { "search", "Search" }, { "filter", "Filter" }, { "sort", "Sort" }, { "inspect", "Inspect" }, { "switch", "Workspaces" } },
  tree = { { "toggle_node", "Toggle" }, { "copy_pointer", "Pointer" }, { "copy_subtree", "Copy subtree" }, { "inspect", "Inspect" } },
  workbook = { { "sheets", "Sheets" }, { "dataset", "Dataset" }, { "inspect", "Inspect" }, { "search", "Search" } },
  events = { { "follow", "Follow" }, { "filter", "Filter" }, { "next_error", "Next error" }, { "inspect", "Inspect" }, { "view.analytics", "Analytics" }, { "search", "Search" } },
  analytics = { { "chart_drill", "Drill down" }, { "filter", "Filter" }, { "chart_range", "Time range" },
    { "follow", "Follow" }, { "view.events", "Events" }, { "chart_select_range", "Select range" }, { "chart_preview", "Preview" } },
  raw = { { "goto_row", "Go to line" }, { "refresh", "Refresh" }, { "switch", "Workspaces" } },
}

function M.hints(lines, mark, ctx, entries, win_width, g)
  local function hint(action, label)
    local key = registry.shortcut(action, ctx)
    return key ~= "" and { key, label } or nil
  end
  local function append(chunks, item)
    chunks[#chunks + 1] = { item[1], "SpecioHintKey" }
    chunks[#chunks + 1] = { " " .. item[2], "SpecioHintDesc" }
  end
  local chunks = { { " " } }
  local discover = hint(registry.get("actions"), "Actions")
  local used = 1
  local reserved = discover and (width(table.concat(discover, " ")) + 1) or 0
  for _, entry in ipairs(entries) do
    local item = hint(entry[1], entry[2])
    if item then
      local w = width(table.concat(item, " ")) + (used > 1 and 2 or 0)
      if used + w + reserved + 1 <= win_width then
        if used > 1 then chunks[#chunks + 1] = { "  " } end
        append(chunks, item)
        used = used + w
      end
    end
  end
  if discover then
    chunks[#chunks + 1] = { string.rep(" ", math.max(0, win_width - used - reserved)) }
    append(chunks, discover)
  end
  render(lines, mark, chunks, win_width, g.ellipsis, "SpecioChrome")
end

function M.footer(lines, mark, view, controller, win_width, g)
  local ctx = context.for_view(controller.session, view, controller)
  local entries = {}
  if view == "events" and controller.session.views.analytics.drill_origin then
    entries[#entries + 1] = { registry.get("clear_context"), "Back" }
  end
  for _, entry in ipairs(hints[view]) do
    local label = entry[2]
    if entry[1] == "follow" then
      local stream = controller.session.views.events
      label = stream:is_paused() and "Resume" or stream:is_following() and "Pause" or "Follow"
    end
    entries[#entries + 1] = { registry.get(entry[1]), label }
  end
  M.hints(lines, mark, ctx, entries, win_width, g)
end

function M.show_hints()
  local cfg = config.get()
  return cfg.ui.show_help and cfg.keymaps.enabled
end

return M
