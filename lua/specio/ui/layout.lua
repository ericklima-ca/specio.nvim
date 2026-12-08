local config = require("specio.config")
local highlights = require("specio.ui.highlights")

local M = {}

---@param buf integer
---@param name string
function M.configure_scratch_buffer(buf, name)
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].swapfile = false
  vim.bo[buf].modifiable = false
  vim.bo[buf].filetype = "specio"
  vim.bo[buf].syntax = ""
  vim.bo[buf].buflisted = false
  -- Prevent third-party buffer highlighters/gutters (e.g. mini.hipatterns, snacks, minimap)
  -- from overriding Specio's standardized semantic extmarks or clipping right-aligned badges.
  vim.b[buf].minihipatterns_disable = true
  vim.b[buf].minianimate_disable = true
  vim.b[buf].snacks_statuscolumn = false
  vim.b[buf].neominimap_disable = true
  pcall(vim.api.nvim_buf_set_name, buf, name)
end

---@param win integer
function M.configure_workspace_window(win)
  vim.wo[win].number = false
  vim.wo[win].relativenumber = false
  vim.wo[win].signcolumn = "no"
  vim.wo[win].foldcolumn = "0"
  vim.wo[win].wrap = false
  vim.wo[win].cursorline = false
  vim.wo[win].cursorcolumn = false
  vim.wo[win].scrolloff = 0
  vim.wo[win].sidescrolloff = 0
  vim.wo[win].list = false
  vim.wo[win].spell = false
  pcall(function()
    vim.wo[win].statuscolumn = ""
  end)
end

---Open a new Specio workspace window according to `ui.layout` ("tab" | "split" | "vsplit" | "float").
---@param title string
---@param layout_override string|nil
---@return table workspace { buf, win, tab, layout, origin_win, origin_tab }
function M.open_workspace(title, layout_override)
  highlights.setup()
  local cfg = config.get()
  local layout = layout_override or cfg.ui.layout
  local origin_win = vim.api.nvim_get_current_win()
  local origin_tab = vim.api.nvim_get_current_tabpage()

  local buf = vim.api.nvim_create_buf(false, true)
  local unique_name = string.format("specio://%s#%d", title, buf)
  M.configure_scratch_buffer(buf, unique_name)

  local win
  local tab = origin_tab

  if layout == "tab" then
    vim.cmd("tabnew")
    win = vim.api.nvim_get_current_win()
    tab = vim.api.nvim_get_current_tabpage()
    local empty_buf = vim.api.nvim_win_get_buf(win)
    vim.api.nvim_win_set_buf(win, buf)
    if empty_buf ~= buf and vim.api.nvim_buf_is_valid(empty_buf) then
      pcall(vim.api.nvim_buf_delete, empty_buf, { force = true })
    end
  elseif layout == "split" then
    vim.cmd("botright split")
    win = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_buf(win, buf)
  elseif layout == "vsplit" then
    vim.cmd("botright vsplit")
    win = vim.api.nvim_get_current_win()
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
  end

  M.configure_workspace_window(win)

  return {
    buf = buf,
    win = win,
    tab = tab,
    layout = layout,
    origin_win = origin_win,
    origin_tab = origin_tab,
  }
end

---@param win integer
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
---@param win integer
---@param line integer 1-based line
---@param col integer 0-based byte col
function M.set_cursor_locked(win, line, col)
  if not win or not vim.api.nvim_win_is_valid(win) then
    return
  end
  pcall(vim.api.nvim_win_call, win, function()
    pcall(vim.api.nvim_win_set_cursor, win, { math.max(1, line), math.max(0, col) })
    pcall(vim.fn.winrestview, { topline = 1, leftcol = 0 })
  end)
end

---@param workspace table
function M.close_workspace(workspace)
  if not workspace then
    return
  end
  if workspace.win and vim.api.nvim_win_is_valid(workspace.win) then
    pcall(vim.api.nvim_win_close, workspace.win, true)
  end
  if workspace.buf and vim.api.nvim_buf_is_valid(workspace.buf) then
    pcall(vim.api.nvim_buf_delete, workspace.buf, { force = true })
  end
  if workspace.origin_win and vim.api.nvim_win_is_valid(workspace.origin_win) then
    pcall(vim.api.nvim_set_current_win, workspace.origin_win)
  end
end

return M
