local config = require("specio.config")
local highlights = require("specio.ui.highlights")

local M = {}

local WORKSPACE_WIN_OPTS = {
  { name = "number", value = false },
  { name = "relativenumber", value = false },
  { name = "signcolumn", value = "no" },
  { name = "foldcolumn", value = "0" },
  { name = "wrap", value = false },
  { name = "cursorline", value = false },
  { name = "cursorcolumn", value = false },
  { name = "scrolloff", value = 0 },
  { name = "sidescrolloff", value = 0 },
  { name = "list", value = false },
  { name = "spell", value = false },
  { name = "statuscolumn", value = "" },
}

-- Saved non-Specio per-window highlight namespace keyed by window id.
-- Window-local display options (`number`, `wrap`, etc.) are applied with `scope = "local"`
-- so Neovim itself isolates them to the Specio buffer and restores the window's options on leave.
-- Window highlight namespaces (`nvim_win_set_hl_ns`) are per-window rather than per-buffer,
-- so Specio saves and restores them explicitly.
local saved_win_state = {}
local win_closed_autocmd_registered = false

---@param win integer
---@return boolean
local function is_floating_win(win)
  if not win or not vim.api.nvim_win_is_valid(win) then
    return false
  end
  local ok, win_cfg = pcall(vim.api.nvim_win_get_config, win)
  return ok and type(win_cfg) == "table" and win_cfg.relative ~= nil and win_cfg.relative ~= ""
end

local function ensure_win_closed_autocmd()
  if win_closed_autocmd_registered then
    return
  end
  win_closed_autocmd_registered = true
  local group = vim.api.nvim_create_augroup("SpecioLayoutWinCleanup", { clear = true })
  vim.api.nvim_create_autocmd("WinClosed", {
    group = group,
    callback = function(ev)
      local win = tonumber(ev.match)
      if win then
        saved_win_state[win] = nil
      end
    end,
  })
  vim.api.nvim_create_autocmd("WinNew", {
    group = group,
    callback = function()
      local new_win = vim.api.nvim_get_current_win()
      if saved_win_state[new_win] or is_floating_win(new_win) then
        return
      end
      local prev_win = vim.fn.win_getid(vim.fn.winnr("#"))
      if prev_win == 0 or prev_win == new_win or not saved_win_state[prev_win] then
        return
      end
      if not vim.api.nvim_win_is_valid(prev_win) then
        return
      end
      if vim.api.nvim_win_get_tabpage(new_win) ~= vim.api.nvim_win_get_tabpage(prev_win) then
        return
      end
      if vim.api.nvim_win_get_buf(new_win) == vim.api.nvim_win_get_buf(prev_win) then
        saved_win_state[new_win] = vim.deepcopy(saved_win_state[prev_win])
      else
        local inherited = saved_win_state[prev_win]
        pcall(vim.api.nvim_win_set_hl_ns, new_win, inherited.hl_ns or 0)
      end
    end,
  })
end

---@param candidate string
---@param exclude_buf integer|nil
---@return boolean
local function is_buf_name_taken(candidate, exclude_buf)
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if b ~= exclude_buf and vim.api.nvim_buf_is_valid(b) then
      if vim.api.nvim_buf_get_name(b) == candidate then
        return true
      end
    end
  end
  return false
end

---Build a clean, collision-free `specio://` buffer name for a workspace.
---@param title string
---@param source_path string|nil
---@param buf integer
---@return string
function M.build_buffer_name(title, source_path, buf)
  local clean_title = (type(title) == "string" and title ~= "") and title or "dataset"
  local base = "specio://" .. clean_title
  if not is_buf_name_taken(base, buf) then
    return base
  end

  if type(source_path) == "string" and source_path ~= "" then
    local rel = vim.fn.fnamemodify(source_path, ":~:.")
    if rel ~= "" and rel ~= clean_title then
      local rel_name = "specio://" .. rel
      if not is_buf_name_taken(rel_name, buf) then
        return rel_name
      end
    end
    local norm = vim.fs.normalize(source_path)
    if norm ~= "" then
      local norm_name = "specio://" .. norm
      if not is_buf_name_taken(norm_name, buf) then
        return norm_name
      end
    end
  end

  return string.format("specio://%s#%d", clean_title, buf)
end

---Configure a persistent, listed Specio workspace buffer (`bufhidden = "hide"`, `buflisted = true`).
---@param buf integer
---@param name string
function M.configure_workspace_buffer(buf, name)
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "hide"
  vim.bo[buf].swapfile = false
  vim.bo[buf].undofile = false
  vim.bo[buf].modifiable = false
  vim.bo[buf].filetype = "specio"
  vim.bo[buf].syntax = ""
  vim.bo[buf].buflisted = true
  -- Prevent third-party buffer highlighters/gutters (e.g. mini.hipatterns, snacks, minimap)
  -- from overriding Specio's standardized semantic extmarks or clipping right-aligned badges.
  vim.b[buf].minihipatterns_disable = true
  vim.b[buf].minianimate_disable = true
  vim.b[buf].snacks_statuscolumn = false
  vim.b[buf].neominimap_disable = true
  pcall(vim.api.nvim_buf_set_name, buf, name)
end

-- Backward-compatible alias.
M.configure_scratch_buffer = M.configure_workspace_buffer

---@param win integer
function M.configure_workspace_window(win)
  if not win or not vim.api.nvim_win_is_valid(win) then
    return
  end
  for _, spec in ipairs(WORKSPACE_WIN_OPTS) do
    pcall(vim.api.nvim_set_option_value, spec.name, spec.value, { win = win, scope = "local" })
  end
end

---Save a window's pre-Specio highlight namespace (once) and apply buffer-scoped Specio window options.
---@param win integer
---@param inherit_from_win integer|nil Optional window whose saved non-Specio state should be inherited
function M.attach_window(win, inherit_from_win)
  if not win or not vim.api.nvim_win_is_valid(win) then
    return
  end
  ensure_win_closed_autocmd()

  if not saved_win_state[win] then
    if inherit_from_win and saved_win_state[inherit_from_win] then
      saved_win_state[win] = vim.deepcopy(saved_win_state[inherit_from_win])
    else
      local snapshot = { hl_ns = 0 }
      local ok_ns, cur_ns = pcall(vim.api.nvim_get_hl_ns, { winid = win })
      if ok_ns and type(cur_ns) == "number" and cur_ns >= 0 then
        snapshot.hl_ns = cur_ns
      end
      saved_win_state[win] = snapshot
    end
  end

  M.configure_workspace_window(win)
end

---Restore a window's pre-Specio highlight namespace when leaving a Specio buffer.
---@param win integer
function M.detach_window(win)
  if not win then
    return
  end
  local saved = saved_win_state[win]
  saved_win_state[win] = nil
  if not saved or not vim.api.nvim_win_is_valid(win) then
    return
  end
  pcall(vim.api.nvim_win_set_hl_ns, win, saved.hl_ns or 0)
end

---Restore only a window's saved highlight namespace (e.g. when switching away from workbook source styles).
---@param win integer
function M.restore_window_hl_ns(win)
  if not win or not vim.api.nvim_win_is_valid(win) then
    return
  end
  local saved = saved_win_state[win]
  pcall(vim.api.nvim_win_set_hl_ns, win, (saved and saved.hl_ns) or 0)
end

---@param win integer
---@return boolean
function M.has_saved_window_state(win)
  return saved_win_state[win] ~= nil
end

---@param win integer
function M.on_win_closed(win)
  if win then
    saved_win_state[win] = nil
  end
end

---Find a sensible non-floating target window in the current tabpage when `current` layout is requested
---from inside a floating window.
---@param fallback_win integer
---@return integer
local function resolve_current_target_win(fallback_win)
  if not is_floating_win(fallback_win) then
    return fallback_win
  end
  local tab = vim.api.nvim_get_current_tabpage()
  for _, w in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
    if vim.api.nvim_win_is_valid(w) and not is_floating_win(w) then
      return w
    end
  end
  return fallback_win
end

---Place an existing workspace buffer into a window according to `layout_mode`
---("tab" | "current" | "split" | "vsplit" | "float").
---@param buf integer
---@param layout_mode string|nil
---@return table placement { win, tab, layout, created_win, origin_win, origin_tab, origin_buf }
function M.place_buffer(buf, layout_mode)
  highlights.setup()
  local cfg = config.get()
  local layout = layout_mode or cfg.ui.layout
  local origin_win = vim.api.nvim_get_current_win()
  local origin_tab = vim.api.nvim_get_current_tabpage()
  local origin_buf = vim.api.nvim_win_get_buf(origin_win)

  local win
  local tab = origin_tab
  local created_win = nil
  local inherit_from = nil

  if layout == "current" then
    win = resolve_current_target_win(origin_win)
    if win ~= origin_win then
      vim.api.nvim_set_current_win(win)
      origin_buf = vim.api.nvim_win_get_buf(win)
    end
    tab = vim.api.nvim_win_get_tabpage(win)
    vim.api.nvim_win_set_buf(win, buf)
  elseif layout == "tab" then
    vim.cmd("tabnew")
    win = vim.api.nvim_get_current_win()
    tab = vim.api.nvim_get_current_tabpage()
    created_win = win
    local empty_buf = vim.api.nvim_win_get_buf(win)
    vim.api.nvim_win_set_buf(win, buf)
    if empty_buf ~= buf and vim.api.nvim_buf_is_valid(empty_buf) then
      pcall(vim.api.nvim_buf_delete, empty_buf, { force = true })
    end
  elseif layout == "split" then
    if saved_win_state[origin_win] then
      inherit_from = origin_win
    end
    vim.cmd("botright split")
    win = vim.api.nvim_get_current_win()
    tab = vim.api.nvim_win_get_tabpage(win)
    created_win = win
    vim.api.nvim_win_set_buf(win, buf)
  elseif layout == "vsplit" then
    if saved_win_state[origin_win] then
      inherit_from = origin_win
    end
    vim.cmd("botright vsplit")
    win = vim.api.nvim_get_current_win()
    tab = vim.api.nvim_win_get_tabpage(win)
    created_win = win
    vim.api.nvim_win_set_buf(win, buf)
  else
    -- "float"
    local width = math.max(40, math.floor(vim.o.columns * 0.88))
    local height = math.max(14, math.floor((vim.o.lines - vim.o.cmdheight) * 0.85))
    local row = math.max(0, math.floor((vim.o.lines - height) / 2) - 1)
    local col = math.max(0, math.floor((vim.o.columns - width) / 2))
    win = vim.api.nvim_open_win(buf, true, {
      relative = "editor",
      width = width,
      height = height,
      row = row,
      col = col,
      style = "minimal",
      border = cfg.ui.border,
    })
    tab = vim.api.nvim_win_get_tabpage(win)
    created_win = win
  end

  M.attach_window(win, inherit_from)

  return {
    win = win,
    tab = tab,
    layout = layout,
    created_win = created_win,
    origin_win = origin_win,
    origin_tab = origin_tab,
    origin_buf = origin_buf,
  }
end

---Create a persistent, listed Specio workspace buffer and place it according to `ui.layout`
---("tab" | "current" | "split" | "vsplit" | "float").
---@param title string
---@param layout_override string|nil
---@param opts table|nil { source_path?: string }
---@return table workspace { buf, win, tab, layout, created_win, origin_win, origin_tab, origin_buf }
function M.open_workspace(title, layout_override, opts)
  opts = opts or {}
  highlights.setup()

  local buf = vim.api.nvim_create_buf(true, true)
  local buf_name = M.build_buffer_name(title, opts.source_path, buf)
  M.configure_workspace_buffer(buf, buf_name)

  local placement = M.place_buffer(buf, layout_override)
  placement.buf = buf
  return placement
end

---@param win integer|nil
---@return integer width, integer height
function M.window_dimensions(win)
  if not win or not vim.api.nvim_win_is_valid(win) then
    return 80, 24
  end
  -- Subtract `textoff` plus 1 column of right-edge safety so `wrap=false` buffers never horizontally scroll.
  local info = vim.fn.getwininfo(win)[1]
  local textoff = (info and info.textoff) or 0
  local width = math.max(20, vim.api.nvim_win_get_width(win) - textoff - 1)
  local height = math.max(8, vim.api.nvim_win_get_height(win))
  return width, height
end

---Position cursor inside a virtualized workspace window while keeping `leftcol = 0` and `topline = 1`.
---Guards against touching windows that no longer display `expected_buf`.
---@param win integer
---@param line integer 1-based line
---@param col integer 0-based byte col
---@param expected_buf integer|nil
function M.set_cursor_locked(win, line, col, expected_buf)
  if not win or not vim.api.nvim_win_is_valid(win) then
    return
  end
  local cur_buf = vim.api.nvim_win_get_buf(win)
  if expected_buf ~= nil and cur_buf ~= expected_buf then
    return
  end
  local max_line = math.max(1, vim.api.nvim_buf_line_count(cur_buf))
  local clamped_line = math.max(1, math.min(max_line, line))
  pcall(vim.api.nvim_win_call, win, function()
    pcall(vim.api.nvim_win_set_cursor, win, { clamped_line, math.max(0, col) })
    pcall(vim.fn.winrestview, { topline = 1, leftcol = 0 })
  end)
end

---@param win integer
---@param closing_buf integer
---@param origin_buf integer|nil
---@return integer
local function pick_fallback_buffer(win, closing_buf, origin_buf)
  local alt_buf = vim.api.nvim_win_call(win, function()
    return vim.fn.bufnr("#")
  end)
  if alt_buf and alt_buf > 0 and alt_buf ~= closing_buf and vim.api.nvim_buf_is_valid(alt_buf) and vim.bo[alt_buf].buflisted then
    return alt_buf
  end
  if origin_buf and origin_buf ~= closing_buf and vim.api.nvim_buf_is_valid(origin_buf) and vim.bo[origin_buf].buflisted then
    return origin_buf
  end
  local listed = vim.fn.getbufinfo({ buflisted = 1 })
  table.sort(listed, function(a, b)
    return (a.lastused or 0) > (b.lastused or 0)
  end)
  for _, info in ipairs(listed) do
    if info.bufnr ~= closing_buf and vim.api.nvim_buf_is_valid(info.bufnr) then
      return info.bufnr
    end
  end
  return vim.api.nvim_create_buf(true, false)
end

---@param win integer
---@return boolean
local function can_close_window(win)
  if not win or not vim.api.nvim_win_is_valid(win) then
    return false
  end
  if is_floating_win(win) then
    return true
  end
  if #vim.api.nvim_list_tabpages() > 1 then
    return true
  end
  local tab = vim.api.nvim_win_get_tabpage(win)
  local non_float = 0
  for _, w in ipairs(vim.api.nvim_tabpage_list_wins(tab)) do
    if vim.api.nvim_win_is_valid(w) and not is_floating_win(w) then
      non_float = non_float + 1
    end
  end
  return non_float > 1
end

---Explicitly close a Specio workspace buffer and its dedicated window (if still displaying it).
---Never closes unrelated windows that have switched to other buffers.
---@param workspace table
function M.close_workspace(workspace)
  if not workspace then
    return
  end
  local buf = workspace.buf
  local buf_valid = buf ~= nil and vim.api.nvim_buf_is_valid(buf)
  local wins = buf_valid and vim.fn.win_findbuf(buf) or {}

  local close_target = nil
  if workspace.created_win and vim.tbl_contains(wins, workspace.created_win) and can_close_window(workspace.created_win) then
    close_target = workspace.created_win
  end
  local was_in_close_target = close_target ~= nil and vim.api.nvim_get_current_win() == close_target

  for _, w in ipairs(wins) do
    M.detach_window(w)
    if w ~= close_target and vim.api.nvim_win_is_valid(w) then
      local fallback = pick_fallback_buffer(w, buf, workspace.origin_buf)
      pcall(vim.api.nvim_win_set_buf, w, fallback)
    end
  end

  if close_target and vim.api.nvim_win_is_valid(close_target) then
    pcall(vim.api.nvim_win_close, close_target, true)
  end

  if buf_valid and vim.api.nvim_buf_is_valid(buf) then
    pcall(vim.api.nvim_buf_delete, buf, { force = true })
  end

  if
    was_in_close_target
    and workspace.origin_win
    and workspace.origin_win ~= close_target
    and vim.api.nvim_win_is_valid(workspace.origin_win)
  then
    pcall(vim.api.nvim_set_current_win, workspace.origin_win)
  end
end

return M
