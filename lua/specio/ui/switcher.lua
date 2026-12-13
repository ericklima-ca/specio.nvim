local config = require("specio.config")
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
  local icons = opts.icons
  if icons == nil then
    icons = cfg.ui.icons
  end
  local cwd = opts.cwd or vim.fn.getcwd()
  local sep = icons and " · " or " | "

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

---@param preference string|nil "auto" | "native" | "snacks" | "telescope"
---@return "snacks"|"telescope"|"native", boolean fallback_warn
function M.resolve_backend(preference)
  local pref = preference or config.get().ui.picker or "auto"

  local function has_snacks()
    return type(_G.Snacks) == "table"
      and type(_G.Snacks.picker) == "table"
      and type(_G.Snacks.picker.pick) == "function"
  end

  local function has_telescope()
    local ok = pcall(require, "telescope.pickers")
    return ok
  end

  if pref == "native" then
    return "native", false
  elseif pref == "snacks" then
    if has_snacks() then
      return "snacks", false
    end
    return "native", true
  elseif pref == "telescope" then
    if has_telescope() then
      return "telescope", false
    end
    return "native", true
  end

  -- "auto": prefer already-available pickers with zero mandatory dependencies.
  if has_snacks() then
    return "snacks", false
  end
  if has_telescope() then
    return "telescope", false
  end
  return "native", false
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

---@param items table[]
---@param opts table
local function open_native(items, opts)
  vim.ui.select(items, {
    prompt = "Specio Workspaces:",
    kind = "specio_workspaces",
    format_item = function(item)
      return item.label
    end,
  }, function(choice)
    if choice then
      focus_item(choice, opts)
    end
  end)
end

---@param items table[]
---@param opts table
---@return boolean ok
local function open_snacks(items, opts)
  local cfg = config.get()
  local sep = cfg.ui.icons and " · " or " | "
  local ok = pcall(function()
    local snacks_items = {}
    for idx, item in ipairs(items) do
      table.insert(snacks_items, {
        idx = idx,
        text = item.search_text,
        buf = item.buf,
        file = item.path,
        specio_item = item,
      })
    end

    _G.Snacks.picker.pick({
      title = "Specio Workspaces",
      items = snacks_items,
      format = function(entry)
        local it = entry.specio_item
        local ret = {}
        table.insert(ret, { it.name, it.is_current and "SpecioTitle" or "Normal" })
        if it.disambiguation then
          table.insert(ret, { "  (" .. it.disambiguation .. ")", "SpecioTreePath" })
        end
        table.insert(ret, { "  [" .. it.format .. sep .. it.view .. "]", "SpecioKey" })
        if #it.status_tags > 0 then
          table.insert(ret, { "  (" .. table.concat(it.status_tags, ", ") .. ")", "SpecioStatus" })
        end
        return ret
      end,
      confirm = function(picker, entry)
        picker:close()
        if entry and entry.specio_item then
          focus_item(entry.specio_item, opts)
        end
      end,
    })
  end)
  return ok
end

---@param items table[]
---@param opts table
---@return boolean ok
local function open_telescope(items, opts)
  local ok = pcall(function()
    local pickers = require("telescope.pickers")
    local finders = require("telescope.finders")
    local conf = require("telescope.config").values
    local actions = require("telescope.actions")
    local action_state = require("telescope.actions.state")

    pickers
      .new({}, {
        prompt_title = "Specio Workspaces",
        finder = finders.new_table({
          results = items,
          entry_maker = function(item)
            return {
              value = item,
              display = item.label,
              ordinal = item.search_text,
              bufnr = item.buf,
              path = item.path,
            }
          end,
        }),
        sorter = conf.generic_sorter({}),
        attach_mappings = function(prompt_bufnr, map)
          local function select_with(focus_opts)
            local entry = action_state.get_selected_entry()
            actions.close(prompt_bufnr)
            if entry and entry.value then
              focus_item(entry.value, focus_opts)
            end
          end

          actions.select_default:replace(function()
            select_with(opts)
          end)
          actions.select_horizontal:replace(function()
            select_with({ layout = "split", force_layout = true })
          end)
          actions.select_vertical:replace(function()
            select_with({ layout = "vsplit", force_layout = true })
          end)
          actions.select_tab:replace(function()
            select_with({ layout = "tab", force_layout = true })
          end)
          map("i", "<C-d>", function()
            local entry = action_state.get_selected_entry()
            actions.close(prompt_bufnr)
            if entry and entry.value and entry.value.session then
              entry.value.session:close()
            end
          end)
          return true
        end,
      })
      :find()
  end)
  return ok
end

---Open the lightweight Specio workspace switcher.
---@param opts table|nil { query?: string, picker?: string, layout?: string }
function M.open(opts)
  opts = opts or {}
  local sessions = session_mod.list()
  if #sessions == 0 then
    vim.notify("Specio: no active workspaces. Open a file with :Specio first.", vim.log.levels.INFO)
    return
  end

  local current = session_mod.current()
  local items = M.build_items(sessions, current and current.session_id or nil)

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

  local backend, warned = M.resolve_backend(opts.picker)
  if warned then
    vim.notify(
      string.format("Specio: configured picker '%s' is unavailable; using native selector", opts.picker or config.get().ui.picker),
      vim.log.levels.INFO
    )
  end

  if backend == "snacks" then
    if not open_snacks(items, opts) then
      open_native(items, opts)
    end
  elseif backend == "telescope" then
    if not open_telescope(items, opts) then
      open_native(items, opts)
    end
  else
    open_native(items, opts)
  end
end

return M
