local config = require("specio.config")
local icons = require("specio.ui.icons")
local modal = require("specio.ui.modal")
local session_mod = require("specio.session")

local M = {}

---@param path string|nil
---@param cwd string|nil
---@return string|nil
local function shorten_dir(path, cwd)
  if type(path) ~= "string" or path == "" then
    return nil
  end
  local norm_path = vim.fs.normalize(path)
  local dir = vim.fs.dirname(norm_path)
  if not dir or dir == "" or dir == "." then
    return nil
  end
  if type(cwd) == "string" and cwd ~= "" then
    local norm_cwd = vim.fs.normalize(cwd)
    if norm_path == norm_cwd then
      return "."
    end
    local prefix = norm_cwd:sub(-1) == "/" and norm_cwd or (norm_cwd .. "/")
    if vim.startswith(dir, prefix) then
      local rel = dir:sub(#prefix + 1)
      return rel ~= "" and rel or "."
    elseif dir == norm_cwd then
      return "."
    end
  end
  local home = vim.uv.os_homedir()
  if type(home) == "string" and home ~= "" then
    local norm_home = vim.fs.normalize(home)
    local hprefix = norm_home:sub(-1) == "/" and norm_home or (norm_home .. "/")
    if vim.startswith(dir, hprefix) then
      return "~/" .. dir:sub(#hprefix + 1)
    elseif dir == norm_home then
      return "~"
    end
  end
  return dir
end

---Build structured display items for the workspace switcher.
---Includes source filename, path only when needed to disambiguate duplicate filenames,
---format, and active view.
---@param sessions table[]
---@param current_session_id string|nil
---@param opts table|nil { cwd?: string, icons?: boolean }
---@return table[]
function M.build_items(sessions, current_session_id, opts)
  opts = opts or {}
  local cfg = config.get()
  local use_icons = opts.icons
  if use_icons == nil then
    use_icons = cfg.ui.icons
  end
  local cwd = opts.cwd or vim.fn.getcwd()
  local sep = icons.glyphs(use_icons).sep

  local name_counts = {}
  for _, s in ipairs(sessions) do
    local name = (type(s.name) == "string" and s.name ~= "") and s.name or "[Buffer]"
    name_counts[name] = (name_counts[name] or 0) + 1
  end

  local items = {}
  for _, s in ipairs(sessions) do
    local name = (type(s.name) == "string" and s.name ~= "") and s.name or "[Buffer]"
    local path = (s.source_info and type(s.source_info.path) == "string" and s.source_info.path ~= "")
        and s.source_info.path
      or nil
    local format = (type(s.format) == "string" and s.format ~= "") and s.format or "unknown"
    local view = (type(s.active_view) == "string" and s.active_view ~= "") and s.active_view or "table"
    local is_current = current_session_id ~= nil and s.session_id == current_session_id
    local is_visible = s.is_visible and s:is_visible() or false
    local is_stale = s.stale == true
    local is_backend_lost = s.backend_lost == true

    local disambiguation = nil
    if (name_counts[name] or 0) > 1 then
      local dir = shorten_dir(path, cwd)
      if dir and dir ~= "" then
        disambiguation = dir
      elseif s.source_bufnr then
        disambiguation = "buf #" .. tostring(s.source_bufnr)
      elseif s.buf then
        disambiguation = "buf #" .. tostring(s.buf)
      else
        disambiguation = tostring(s.session_id or "")
      end
    end

    local status_tags = {}
    if is_current then
      table.insert(status_tags, "current")
    elseif not is_visible then
      table.insert(status_tags, "hidden")
    end
    if is_backend_lost then
      table.insert(status_tags, "disconnected")
    elseif is_stale then
      table.insert(status_tags, "stale")
    end

    local parts = { name }
    if disambiguation then
      table.insert(parts, "(" .. disambiguation .. ")")
    end
    table.insert(parts, "[" .. format .. sep .. view .. "]")
    if #status_tags > 0 then
      table.insert(parts, "(" .. table.concat(status_tags, ", ") .. ")")
    end

    local label = table.concat(parts, "  ")
    local search_parts = { name, format, view }
    if disambiguation then
      table.insert(search_parts, disambiguation)
    elseif path then
      table.insert(search_parts, path)
    end

    table.insert(items, {
      session = s,
      session_id = s.session_id,
      buf = s.buf,
      name = name,
      path = path,
      disambiguation = disambiguation,
      format = format,
      view = view,
      is_current = is_current,
      is_visible = is_visible,
      is_stale = is_stale,
      is_backend_lost = is_backend_lost,
      status_tags = status_tags,
      label = label,
      search_text = table.concat(search_parts, " "),
    })
  end

  return items
end

---@param items table[]
---@param query string|nil
---@return table[]
function M.filter_items(items, query)
  if type(query) ~= "string" or vim.trim(query) == "" then
    return items
  end
  local needle = vim.trim(query):lower()
  local out = {}
  for _, item in ipairs(items) do
    local hay = (item.search_text or item.label or ""):lower()
    if hay:find(needle, 1, true) then
      table.insert(out, item)
    end
  end
  return out
end

---@param item table
---@param opts table|nil
local function focus_item(item, opts)
  if not item or not item.session or item.session.closed then
    return
  end
  opts = opts or {}
  item.session:focus({
    layout = opts.layout,
    prefer_current = opts.layout == nil,
    force_layout = opts.force_layout,
  })
end

-- Distinguish same-named sources without spending the row on their shared parent path.
local function display_paths(items)
  local counts, suffixes, paths = {}, {}, {}
  for _, item in ipairs(items) do
    if item.disambiguation then
      counts[item.name] = counts[item.name] or {}
      suffixes[item] = {}
      local path = item.disambiguation
      repeat
        table.insert(suffixes[item], 1, path)
        counts[item.name][path] = (counts[item.name][path] or 0) + 1
        path = path:match("^[^/]*/(.+)$")
      until not path
    end
  end
  for item, choices in pairs(suffixes) do
    local label = choices[1] .. " / buf " .. tostring(item.buf or item.session_id)
    for _, choice in ipairs(choices) do
      if counts[item.name][choice] == 1 then
        label = choice
        break
      end
    end
    paths[item] = label
  end
  return paths
end

---Open the lightweight Specio workspace switcher.
---@param opts table|nil { query?: string, layout?: string }
function M.open(opts)
  opts = opts or {}
  local sessions = session_mod.list()
  if #sessions == 0 then
    vim.notify("Specio: no active workspaces. Open a file with :Specio first.", vim.log.levels.INFO)
    return
  end

  local current = session_mod.current()
  local items = M.build_items(sessions, current and current.session_id or nil)

  local paths = display_paths(items)
  local sep = icons.glyphs(config.get().ui.icons).sep

  if type(opts.query) == "string" and vim.trim(opts.query) ~= "" then
    local matched = M.filter_items(items, opts.query)
    if #matched == 0 then
      vim.notify(
        string.format("Specio: no active workspace matches '%s'", vim.trim(opts.query)),
        vim.log.levels.WARN
      )
      return
    elseif #matched == 1 then
      focus_item(matched[1], opts)
      return
    end
    items = matched
  end

  local function in_layout(layout)
    return function(item)
      focus_item(item, { layout = layout, force_layout = true })
    end
  end

  modal.select(items, {
    title = "Specio Workspaces",
    icon = "workspaces",
    verb = "Switch",
    details = true,
    footer = "Enter Switch   ^X Split   ^V Vsplit   ^T Tab   ^D Close   Esc Cancel",
    keys = {
      ["<C-x>"] = in_layout("split"),
      ["<C-v>"] = in_layout("vsplit"),
      ["<C-t>"] = in_layout("tab"),
      ["<C-d>"] = function(item)
        if item and not item.session.closed then item.session:close() end
      end,
    },
    format_entry = function(item)
      local parts = { item.name }
      if paths[item] then
        parts[#parts + 1] = "(" .. paths[item] .. ")"
      end
      parts[#parts + 1] = "[" .. item.format .. sep .. item.view .. "]"
      if #item.status_tags > 0 then
        parts[#parts + 1] = table.concat(item.status_tags, ", ")
      end
      return {
        label = table.concat(parts, "  "),
        search = item.search_text,
        icon = item.view,
        description = item.path,
      }
    end,
  }, function(item)
    focus_item(item, opts)
  end)
end

return M
