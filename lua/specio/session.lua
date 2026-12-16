local client_mod = require("specio.core.client")
local analytics_view_mod = require("specio.views.analytics")
local events_view_mod = require("specio.views.events")
local inspector = require("specio.ui.inspector")
local layout = require("specio.ui.layout")
local protocol = require("specio.core.protocol")
local raw_view_mod = require("specio.views.raw")
local table_view_mod = require("specio.views.table")
local tree_view_mod = require("specio.views.tree")
local workbook_view_mod = require("specio.views.workbook")

local M = {}

local active_sessions = {} -- [workspace_id] = Session
local buf_to_session = {} -- [bufnr] = Session
local opening_requests = {} -- [pending_key] = { waiters = { { cb, opts } } }
local access_seq = 0
local create_seq = 0

local Session = {}
Session.__index = Session

---@return integer
local function next_access_seq()
  access_seq = access_seq + 1
  return access_seq
end

---@param path string
---@return string canonical, string abs
function M.canonical_path(path)
  local abs = vim.fn.fnamemodify(vim.fn.expand(path), ":p")
  local real = vim.uv.fs_realpath(abs)
  return vim.fs.normalize(real or abs), abs
end

---@param opts table
---@return table source_spec, string source_key, integer|nil source_bufnr, integer|nil source_changedtick
local function resolve_source(opts)
  if opts.path and opts.path ~= "" then
    local canonical, abs = M.canonical_path(opts.path)
    return {
      kind = "file",
      path = abs,
    }, "file:" .. canonical, nil, nil
  end

  local bufnr = opts.bufnr or vim.api.nvim_get_current_buf()
  local buf_name = vim.api.nvim_buf_get_name(bufnr)
  local is_modified = vim.bo[bufnr].modified
  if buf_name ~= "" and not is_modified and vim.fn.filereadable(buf_name) == 1 then
    local canonical, abs = M.canonical_path(buf_name)
    return {
      kind = "file",
      path = abs,
    }, "file:" .. canonical, bufnr, nil
  end

  local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
  local display_name = buf_name ~= "" and vim.fn.fnamemodify(buf_name, ":t") or "[Buffer]"
  local tick = vim.api.nvim_buf_get_changedtick(bufnr)
  return {
    kind = "buffer",
    name = display_name,
    content = table.concat(lines, "\n") .. "\n",
    path = buf_name ~= "" and vim.fn.fnamemodify(buf_name, ":p") or nil,
  }, "buffer:" .. tostring(bufnr), bufnr, tick
end

---@param sess table
---@param opts table
---@return boolean
local function options_compatible(sess, opts)
  if opts.format and opts.format ~= "auto" and opts.format ~= sess.format then
    return false
  end
  local existing_opts = sess.open_options or {}
  if opts.delimiter ~= nil and opts.delimiter ~= existing_opts.delimiter then
    return false
  end
  if opts.has_header ~= nil and opts.has_header ~= existing_opts.has_header then
    return false
  end
  return true
end

---@param client table
---@param source_key string
---@param opts table
---@param source_changedtick integer|nil
---@return table|nil
local function find_reusable_session(client, source_key, opts, source_changedtick)
  if opts.reuse == false then
    return nil
  end
  for _, s in ipairs(M.list()) do
    if
      not s.closed
      and s.client == client
      and s.source_key == source_key
      and s.buf ~= nil
      and vim.api.nvim_buf_is_valid(s.buf)
      and options_compatible(s, opts)
    then
      if source_changedtick == nil or s.source_changedtick == source_changedtick then
        return s
      end
    end
  end
  return nil
end

---@param client table
---@param source_key string
---@param opts table
---@return string
local function build_pending_key(client, source_key, opts)
  return string.format(
    "%s|%s|%s|%s|%s",
    tostring(client),
    source_key,
    tostring(opts.format or "auto"),
    tostring(opts.delimiter),
    tostring(opts.has_header)
  )
end

---@param client table
---@param snapshot table SessionSnapshot from `session.open`
---@param opts table|nil
---@return table
function M.create(client, snapshot, opts)
  opts = opts or {}
  local source_path = (snapshot.source_info and snapshot.source_info.path)
    or (opts.source_spec and opts.source_spec.path)
    or nil
  local ws = layout.open_workspace(snapshot.name or "dataset", opts.layout, {
    source_path = source_path,
  })

  create_seq = create_seq + 1
  local workspace_id = "ws-" .. tostring(create_seq)

  local source_key = opts.source_key
  if not source_key and source_path and snapshot.source_info and snapshot.source_info.kind == "file" then
    local canonical = M.canonical_path(source_path)
    source_key = "file:" .. canonical
  end

  local self = setmetatable({
    workspace_id = workspace_id,
    client = client,
    session_id = snapshot.session_id,
    source_key = source_key,
    source_spec = opts.source_spec,
    source_bufnr = opts.source_bufnr,
    source_changedtick = opts.source_changedtick,
    requested_format = opts.requested_format or "auto",
    open_options = opts.open_options,
    name = snapshot.name,
    format = snapshot.format,
    available_views = snapshot.available_views or { "table", "raw" },
    capabilities = snapshot.capabilities or {},
    source_revision = snapshot.source_revision or 1,
    view_revision = snapshot.view_revision or 1,
    source_info = snapshot.source_info or {},
    table_meta = snapshot.table_meta,
    tree_meta = snapshot.tree_meta,
    tree_root = snapshot.tree_root,
    workbook_meta = snapshot.workbook_meta,
    events_meta = snapshot.events_meta,
    jsonl_record_index = snapshot.jsonl_record_index,
    jsonl_total_records = snapshot.jsonl_total_records,
    active_filters = snapshot.active_filters or { combinator = "and", filters = {} },
    active_sort = snapshot.active_sort or {},
    active_event_filter = snapshot.active_event_filter or { severities = {} },
    diagnostics = snapshot.diagnostics or {},
    stale = snapshot.source_info and snapshot.source_info.stale == true or false,
    buf = ws.buf,
    workspace = ws,
    inspector = nil,
    active_view = opts.view or snapshot.default_view or "table",
    views = {},
    visible = true,
    render_dirty = false,
    _last_render_win = nil,
    _last_render_size = nil,
    backend_lost = false,
    closed = false,
    last_accessed = next_access_seq(),
    created_seq = create_seq,
    augroup = nil,
    unsubscribe_client_exit = nil,
  }, Session)

  self.views.table = table_view_mod.new(self)
  self.views.tree = tree_view_mod.new(self)
  self.views.workbook = workbook_view_mod.new(self)
  self.views.events = events_view_mod.new(self)
  self.views.analytics = analytics_view_mod.new(self)
  self.views.raw = raw_view_mod.new(self)

  active_sessions[self.workspace_id] = self
  buf_to_session[ws.buf] = self
  self:sync_buffer_vars()

  if client and client.on_exit then
    self.unsubscribe_client_exit = client:on_exit(function(code, signal, was_stopping)
      self:_on_backend_exit(code, signal, was_stopping)
    end)
  end

  self:_register_autocmds()
  self:switch_view(self.active_view)

  -- Surface non-fatal parse diagnostics politely if any occurred (e.g. ragged rows / duplicate headers)
  if #self.diagnostics > 0 then
    local msgs = {}
    for _, d in ipairs(self.diagnostics) do
      table.insert(msgs, d.message)
    end
    vim.notify("Specio diagnostics: " .. table.concat(msgs, "; "), vim.log.levels.INFO)
  end

  return self
end

function Session:touch()
  self.last_accessed = next_access_seq()
end

function Session:sync_buffer_vars()
  if not self.buf or not vim.api.nvim_buf_is_valid(self.buf) then
    return
  end
  vim.b[self.buf].specio_session_id = self.session_id
  vim.b[self.buf].specio_source_path = (self.source_info and self.source_info.path) or nil
  vim.b[self.buf].specio_format = self.format
  vim.b[self.buf].specio_view = self.active_view
end

---Return all valid Neovim windows currently displaying this workspace's buffer.
---@return integer[]
function Session:windows()
  if self.closed or not self.buf or not vim.api.nvim_buf_is_valid(self.buf) then
    return {}
  end
  local wins = {}
  for _, w in ipairs(vim.fn.win_findbuf(self.buf)) do
    if vim.api.nvim_win_is_valid(w) then
      table.insert(wins, w)
    end
  end
  return wins
end

---True when this workspace buffer is currently displayed in at least one valid window.
---@return boolean
function Session:is_visible()
  return #self:windows() > 0
end

---Return the primary valid window currently displaying this workspace's buffer (or nil if hidden).
---Keeps `self.workspace.win` and `self.workspace.tab` synchronized for views and legacy callers.
---@return integer|nil
function Session:active_window()
  if self.closed or not self.buf or not vim.api.nvim_buf_is_valid(self.buf) then
    return nil
  end

  local cur_win = vim.api.nvim_get_current_win()
  if vim.api.nvim_win_is_valid(cur_win) and vim.api.nvim_win_get_buf(cur_win) == self.buf then
    self.workspace.win = cur_win
    self.workspace.tab = vim.api.nvim_win_get_tabpage(cur_win)
    return cur_win
  end

  local ws_win = self.workspace and self.workspace.win
  if ws_win and vim.api.nvim_win_is_valid(ws_win) and vim.api.nvim_win_get_buf(ws_win) == self.buf then
    self.workspace.tab = vim.api.nvim_win_get_tabpage(ws_win)
    return ws_win
  end

  local wins = self:windows()
  if #wins > 0 then
    self.workspace.win = wins[1]
    self.workspace.tab = vim.api.nvim_win_get_tabpage(wins[1])
    return wins[1]
  end

  self.workspace.win = nil
  self.workspace.tab = nil
  return nil
end

---Record the last rendered window and dimensions (called by views on render).
---@param win_w integer
---@param win_h integer
---@param win integer|nil
function Session:note_rendered_size(win_w, win_h, win)
  self._last_render_win = win or self:active_window()
  self._last_render_size = { w = win_w, h = win_h }
  self.render_dirty = false
end

---Synchronize cursor position in the active window and clamp secondary windows showing the same buffer.
---@param line integer 1-based line
---@param col integer 0-based byte col
function Session:sync_cursor_in_windows(line, col)
  local active = self:active_window()
  if active then
    layout.set_cursor_locked(active, line, col, self.buf)
  end
  for _, w in ipairs(self:windows()) do
    if w ~= active then
      layout.set_cursor_locked(w, line, col, self.buf)
    end
  end
end

---@param win integer|nil
function Session:_rerender_for_window(win)
  if self.closed or not self:is_visible() then
    return
  end
  if win and vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) == self.buf then
    self.workspace.win = win
    self.workspace.tab = vim.api.nvim_win_get_tabpage(win)
  end
  local v = self.views[self.active_view]
  if not v then
    return
  end
  if v.clamp_cursor then
    v:clamp_cursor()
  end
  if v.render then
    v:render()
  end
  if v.ensure_viewport_loaded and not self.backend_lost then
    v:ensure_viewport_loaded()
  end
end

function Session:_on_hide()
  self.visible = false
  self.views.analytics:cancel()
  inspector.close(self, { restore_focus = false })
  if self.views and self.views.events and self.views.events.on_hide then
    self.views.events:on_hide()
  end
end

---@param _win integer
function Session:_on_show(_win)
  self.visible = true
  if self.views and self.views.events and self.views.events.on_show then
    self.views.events:on_show()
  end
end

---@param win integer
function Session:_on_buf_win_enter(win)
  if self.closed or not win or not vim.api.nvim_win_is_valid(win) then
    return
  end
  if vim.api.nvim_win_get_buf(win) ~= self.buf then
    return
  end

  layout.attach_window(win)
  self.workspace.win = win
  self.workspace.tab = vim.api.nvim_win_get_tabpage(win)
  self:touch()

  local was_hidden = not self.visible
  self.visible = true
  if was_hidden then
    self:_on_show(win)
  end

  if self.active_view ~= "workbook" then
    layout.restore_window_hl_ns(win)
  end

  self:_rerender_for_window(win)
end

---@param win integer
function Session:_on_buf_enter(win)
  if self.closed or not win or not vim.api.nvim_win_is_valid(win) then
    return
  end
  if vim.api.nvim_win_get_buf(win) ~= self.buf then
    return
  end

  self:touch()
  layout.attach_window(win)
  self.workspace.win = win
  self.workspace.tab = vim.api.nvim_win_get_tabpage(win)

  local w, h = layout.window_dimensions(win)
  local prev = self._last_render_size
  local switched_win_with_new_size = (self._last_render_win ~= win) and (not prev or prev.w ~= w or prev.h ~= h)
  if self.render_dirty or switched_win_with_new_size then
    self:_rerender_for_window(win)
  elseif self.active_view == "workbook" then
    local wb = self.views.workbook
    if wb and wb._absolute and wb:_absolute() then
      require("specio.ui.grid.style").attach(self.buf)
    else
      layout.restore_window_hl_ns(win)
    end
  else
    layout.restore_window_hl_ns(win)
  end
end

function Session:sync_windows()
  if self.closed then
    return
  end
  local wins = self:windows()
  if #wins == 0 then
    self.workspace.win = nil
    self.workspace.tab = nil
    if self.visible then
      self:_on_hide()
    end
  else
    self:active_window()
    if not self.visible then
      self:_on_show(self.workspace.win)
    end
  end
end

---@param win integer
function Session:_on_buf_win_leave(win)
  if self.closed then
    return
  end

  layout.detach_window(win)

  -- During BufWinLeave, `win` is still returned by win_findbuf(self.buf).
  local remaining = {}
  if self.buf and vim.api.nvim_buf_is_valid(self.buf) then
    for _, w in ipairs(vim.fn.win_findbuf(self.buf)) do
      if w ~= win and vim.api.nvim_win_is_valid(w) then
        table.insert(remaining, w)
      end
    end
  end

  if #remaining == 0 then
    self.workspace.win = nil
    self.workspace.tab = nil
    if self.visible then
      self:_on_hide()
    end
  else
    if self.workspace.win == win then
      self.workspace.win = remaining[1]
      self.workspace.tab = vim.api.nvim_win_get_tabpage(remaining[1])
    end
    if self.inspector and self.inspector.parent_win == win then
      inspector.close(self, { restore_focus = false })
    end
  end
end

---Focus this workspace if already visible, or display its hidden buffer in a window.
---Hidden workspaces open in the current window by default unless `opts.layout` is given.
---@param opts table|nil { layout?: string, prefer_current?: boolean, force_layout?: boolean }
---@return boolean
function Session:focus(opts)
  opts = opts or {}
  if self.closed or not self.buf or not vim.api.nvim_buf_is_valid(self.buf) then
    return false
  end

  local wins = self:windows()
  if #wins > 0 and opts.layout ~= "current" and not opts.force_layout then
    local cur_tab = vim.api.nvim_get_current_tabpage()
    local target = wins[1]
    for _, w in ipairs(wins) do
      if vim.api.nvim_win_get_tabpage(w) == cur_tab then
        target = w
        break
      end
    end
    vim.api.nvim_set_current_win(target)
    self:_on_buf_enter(target)
    return true
  end

  local target_layout = opts.layout or "current"

  local placement = layout.place_buffer(self.buf, target_layout)
  self.workspace.win = placement.win
  self.workspace.tab = placement.tab
  self.workspace.layout = placement.layout
  self.workspace.created_win = placement.created_win
  self.workspace.origin_win = placement.origin_win
  self.workspace.origin_tab = placement.origin_tab
  self.workspace.origin_buf = placement.origin_buf

  if not self.visible or self.render_dirty or self.workspace.win ~= placement.win then
    self:_on_buf_win_enter(placement.win)
  else
    self:_on_buf_enter(placement.win)
  end
  return true
end

function Session:_register_autocmds()
  local group = vim.api.nvim_create_augroup("SpecioSession_" .. tostring(self.buf) .. "_" .. self.created_seq, {
    clear = true,
  })
  self.augroup = group

  vim.api.nvim_create_autocmd("BufWinEnter", {
    group = group,
    buffer = self.buf,
    callback = function()
      if self.closed then
        return
      end
      self:_on_buf_win_enter(vim.api.nvim_get_current_win())
    end,
  })

  vim.api.nvim_create_autocmd("BufEnter", {
    group = group,
    buffer = self.buf,
    callback = function()
      if self.closed then
        return
      end
      self:_on_buf_enter(vim.api.nvim_get_current_win())
    end,
  })

  vim.api.nvim_create_autocmd("BufWinLeave", {
    group = group,
    buffer = self.buf,
    callback = function()
      if self.closed then
        return
      end
      local cur_win = vim.api.nvim_get_current_win()
      if vim.api.nvim_win_is_valid(cur_win) and vim.api.nvim_win_get_buf(cur_win) == self.buf then
        self:_on_buf_win_leave(cur_win)
      else
        vim.schedule(function()
          self:sync_windows()
        end)
      end
    end,
  })

  vim.api.nvim_create_autocmd("WinClosed", {
    group = group,
    callback = function(ev)
      if self.closed then
        return
      end
      local closing_win = tonumber(ev.match)
      if not closing_win or not vim.api.nvim_win_is_valid(closing_win) then
        return
      end
      if vim.api.nvim_win_get_buf(closing_win) == self.buf then
        self:_on_buf_win_leave(closing_win)
      end
    end,
  })

  vim.api.nvim_create_autocmd("VimResized", {
    group = group,
    callback = function()
      if self.closed or not self:is_visible() then
        return
      end
      self:_rerender_for_window(self:active_window())
    end,
  })

  vim.api.nvim_create_autocmd("WinResized", {
    group = group,
    callback = function()
      if self.closed or not self:is_visible() then
        return
      end
      local resized = vim.v.event and vim.v.event.windows
      if type(resized) == "table" and #resized > 0 then
        local relevant = false
        for _, w in ipairs(resized) do
          if vim.api.nvim_win_is_valid(w) and vim.api.nvim_win_get_buf(w) == self.buf then
            relevant = true
            break
          end
        end
        if not relevant then
          return
        end
      end
      self:_rerender_for_window(self:active_window())
    end,
  })

  -- Explicit buffer deletion (`:bdelete`, `:bwipeout`, `nvim_buf_delete`) releases backend resources deterministically.
  vim.api.nvim_create_autocmd({ "BufDelete", "BufWipeout" }, {
    group = group,
    buffer = self.buf,
    once = true,
    callback = function()
      if not self.closed then
        self:close({ skip_ui_close = true })
      end
    end,
  })
end

function Session:_clear_buffer_keymaps()
  local buf = self.buf
  if not buf or not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  for _, km in ipairs(vim.api.nvim_buf_get_keymap(buf, "n")) do
    pcall(vim.keymap.del, "n", km.lhs, { buffer = buf })
  end
end

---@param view_name string
---@return boolean ok, string|nil err_msg
function Session:switch_view(view_name)
  if
    view_name ~= "table"
    and view_name ~= "tree"
    and view_name ~= "workbook"
    and view_name ~= "events"
    and view_name ~= "analytics"
    and view_name ~= "raw"
  then
    return false, string.format("View '%s' is not available for format '%s'.", view_name, self.format)
  end

  -- Convenience: running `:Specio table` from an active workbook projects the active worksheet into Dataset Mode!
  if
    view_name == "table"
    and self.format == "xlsx"
    and not vim.tbl_contains(self.available_views, "table")
    and self.views.workbook
  then
    self.views.workbook:project_dataset({})
    return true, nil
  end

  if not vim.tbl_contains(self.available_views, view_name) then
    return false,
      string.format(
        "View '%s' is not supported for this %s document (available: %s)",
        view_name,
        self.format,
        table.concat(self.available_views, ", ")
      )
  end

  local prev_view = self.active_view
  if prev_view == "analytics" and view_name ~= "analytics" then
    self.views.analytics:cancel()
  end
  if prev_view == "events" and view_name ~= "events" then
    self.views.analytics.drill_origin = nil
  end
  if (prev_view == "events" or prev_view == "analytics") and view_name ~= "events" and view_name ~= "analytics" then
    self.views.events:on_deactivate()
  end
  if prev_view == "workbook" and view_name ~= "workbook" then
    for _, w in ipairs(self:windows()) do
      layout.restore_window_hl_ns(w)
    end
  end

  inspector.close(self, { restore_focus = self:is_visible() })
  self:_clear_buffer_keymaps()
  self.active_view = view_name
  self:sync_buffer_vars()

  -- When switching from Table -> Tree on a JSONL session, inspect the currently focused row!
  if
    view_name == "tree"
    and prev_view == "table"
    and self.format == "jsonl"
    and self.views.table
    and self.views.table:row_count() > 0
  then
    local target_view_row = self.views.table.cursor_row
    self.views.tree:bind_keymaps()
    self.views.tree:select_jsonl_record({ view_row = target_view_row })
    return true, nil
  end

  self.views[view_name]:activate()
  return true, nil
end

---@param _code integer
---@param _signal integer
---@param was_stopping boolean
function Session:_on_backend_exit(_code, _signal, was_stopping)
  if self.closed then
    return
  end
  self.backend_lost = true

  local err_msg = not was_stopping
      and "Backend process terminated unexpectedly. Press r or run :Specio refresh to reload."
    or nil

  if self.views.table then
    self.views.table.loading_message = nil
    if self.views.table.pages then
      self.views.table.pages.inflight = {}
    end
    if err_msg then
      self.views.table.error_message = err_msg
    end
  end
  if self.views.tree then
    self.views.tree.loading_message = nil
    self.views.tree.loading_nodes = {}
    if err_msg then
      self.views.tree.error_message = err_msg
    end
  end
  if self.views.workbook then
    self.views.workbook.loading_message = nil
    if self.views.workbook.pages then
      self.views.workbook.pages.inflight = {}
    end
    if err_msg then
      self.views.workbook.error_message = err_msg
    end
  end
  self.views.analytics:reset()
  if self.views.events then
    self.views.events.loading_message = nil
    self.views.events.inflight_pages = {}
    self.views.events.follow_suspended_on_hide = false
    self.views.events.follow_suspended_on_view_switch = false
    if self.events_meta then
      self.events_meta.following = false
      self.events_meta.paused = false
    end
    if err_msg then
      self.views.events.error_message = err_msg
    end
  end
  if self.views.raw then
    self.views.raw.loading = false
    if err_msg then
      self.views.raw.error_message = err_msg
    end
  end

  if self:is_visible() then
    local v = self.views[self.active_view]
    if v and v.render then
      v:render()
    end
  else
    self.render_dirty = true
  end
end

---@param snap table
function Session:_apply_snapshot(snap)
  self.source_revision = snap.source_revision
  self.view_revision = snap.view_revision
  self.source_info = snap.source_info or self.source_info
  self.available_views = snap.available_views or self.available_views
  self.table_meta = snap.table_meta
  self.tree_meta = snap.tree_meta
  self.tree_root = snap.tree_root
  self.workbook_meta = snap.workbook_meta
  self.events_meta = snap.events_meta
  self.jsonl_record_index = snap.jsonl_record_index
  self.jsonl_total_records = snap.jsonl_total_records
  self.active_filters = snap.active_filters or self.active_filters
  self.active_sort = snap.active_sort or self.active_sort
  self.active_event_filter = snap.active_event_filter or self.active_event_filter
  self.diagnostics = snap.diagnostics or {}
  self.stale = false

  if self.views.table then
    self.views.table.error_message = nil
    self.views.table:sync_columns_from_meta()
    self.views.table:invalidate_cache()
  end
  if self.views.tree then
    self.views.tree.error_message = nil
    self.views.tree:reset_from_session()
  end
  if self.views.workbook then
    self.views.workbook.error_message = nil
    self.views.workbook:reset_for_sheet_change()
  end
  self.views.analytics:reset()
  if self.views.events then
    self.views.events.error_message = nil
    self.views.events:reset_from_session()
  end
  if self.views.raw then
    self.views.raw.error_message = nil
    self.views.raw:invalidate()
  end
end

---Transparently re-open a lost backend session into this existing workspace buffer.
---@param cb fun(err: table|nil, snapshot: table|nil)|nil
function Session:_reconnect(cb)
  if self.closed then
    return
  end

  local spec = self.source_spec
  if not spec and self.source_info and self.source_info.kind == "file" and self.source_info.path then
    spec = { kind = "file", path = self.source_info.path }
  elseif spec and spec.kind == "buffer" and self.source_bufnr and vim.api.nvim_buf_is_valid(self.source_bufnr) then
    local lines = vim.api.nvim_buf_get_lines(self.source_bufnr, 0, -1, false)
    spec = vim.tbl_extend("force", {}, spec, {
      content = table.concat(lines, "\n") .. "\n",
    })
    self.source_spec = spec
    self.source_changedtick = vim.api.nvim_buf_get_changedtick(self.source_bufnr)
  end

  if not spec then
    local err = { code = "INTERNAL_ERROR", message = "Cannot reconnect workspace without source descriptor" }
    vim.notify("Specio reconnect failed: " .. err.message, vim.log.levels.ERROR)
    if cb then
      cb(err, nil)
    end
    return
  end

  local active_v = self.views[self.active_view]
  if active_v and active_v.loading_message ~= nil then
    active_v.loading_message = "Reconnecting..."
    if self:is_visible() and active_v.render then
      active_v:render()
    end
  end

  self.client:request("session.open", {
    source = spec,
    format = self.requested_format or "auto",
    options = self.open_options or vim.empty_dict(),
  }, function(err, snap)
    if active_v then
      active_v.loading_message = nil
    end
    if self.closed then
      return
    end
    if err then
      vim.notify("Specio reconnect failed: " .. protocol.format_error(err), vim.log.levels.ERROR)
      if self:is_visible() and active_v and active_v.render then
        active_v:render()
      end
      if cb then
        cb(err, nil)
      end
      return
    end

    self.session_id = snap.session_id
    self.backend_lost = false
    self.format = snap.format or self.format
    self.capabilities = snap.capabilities or self.capabilities

    self:_apply_snapshot(snap)
    if not vim.tbl_contains(self.available_views, self.active_view) then
      self.active_view = snap.default_view or self.available_views[1] or "raw"
    end
    self:sync_buffer_vars()
    self.views[self.active_view]:activate()
    vim.notify("Specio: reconnected " .. (self.name or "session"), vim.log.levels.INFO)
    if cb then
      cb(nil, snap)
    end
  end)
end

---@param cb fun(err: table|nil, snapshot: table|nil)|nil
function Session:refresh(cb)
  if self.closed then
    return
  end
  if self.backend_lost then
    self:_reconnect(cb)
    return
  end

  local tv = self.views.table
  if tv then
    tv.loading_message = "Refreshing..."
    if self.active_view == "table" and self:is_visible() then
      tv:render()
    end
  end

  self.client:request("session.refresh", {
    session_id = self.session_id,
  }, function(err, snap)
    if tv then
      tv.loading_message = nil
    end
    if self.closed then
      return
    end
    if err then
      if err.code == "SESSION_NOT_FOUND" then
        self.backend_lost = true
        self:_reconnect(cb)
        return
      end
      vim.notify("Specio refresh failed: " .. protocol.format_error(err), vim.log.levels.ERROR)
      if tv and self.active_view == "table" and self:is_visible() then
        tv:render()
      end
      if cb then
        cb(err, nil)
      end
      return
    end

    self:_apply_snapshot(snap)
    self.views[self.active_view]:activate()
    vim.notify("Specio: refreshed " .. (self.name or "session"), vim.log.levels.INFO)
    if cb then
      cb(nil, snap)
    end
  end)
end

---@param source_loc table { path, line, byte_offset }
function Session:jump_to_source(source_loc)
  local path = source_loc and source_loc.path
  if not path or path == vim.NIL or path == "" then
    vim.notify("Specio: source has no backing file on disk", vim.log.levels.WARN)
    return
  end

  local line = math.max(1, tonumber(source_loc.line) or 1)
  local active_win = self:active_window()
  local target_win = self.workspace and self.workspace.origin_win

  if self.workspace and self.workspace.layout == "current" and active_win and vim.api.nvim_win_is_valid(active_win) then
    vim.api.nvim_set_current_win(active_win)
  elseif target_win and vim.api.nvim_win_is_valid(target_win) and target_win ~= active_win then
    vim.api.nvim_set_current_win(target_win)
  else
    vim.cmd("tabnew")
  end

  vim.cmd("edit " .. vim.fn.fnameescape(path))
  local max_line = vim.api.nvim_buf_line_count(0)
  pcall(vim.api.nvim_win_set_cursor, 0, { math.min(line, max_line), 0 })
  vim.cmd("normal! zz")
end

---@param opts table|nil
function Session:close(opts)
  opts = opts or {}
  if self.closed then
    return
  end
  self.closed = true
  self.visible = false

  if self.unsubscribe_client_exit then
    self.unsubscribe_client_exit()
    self.unsubscribe_client_exit = nil
  end
  self.views.analytics:cancel()
  if self.views and self.views.events and self.views.events.destroy then
    self.views.events:destroy()
  end
  if self.views and self.views.workbook and self.views.workbook.destroy then
    self.views.workbook:destroy()
  end
  inspector.close(self, { restore_focus = false })
  active_sessions[self.workspace_id] = nil
  if self.buf then
    buf_to_session[self.buf] = nil
  end
  if self.augroup then
    pcall(vim.api.nvim_del_augroup_by_id, self.augroup)
    self.augroup = nil
  end

  if not opts.skip_ui_close then
    layout.close_workspace(self.workspace)
  end

  if self.client and self.client:is_ready() and not self.backend_lost then
    self.client:request("session.close", { session_id = self.session_id }, function() end)
  end
end

---Open a file or buffer source asynchronously and create (or reuse) a Specio workspace.
---@param opts table { path?, bufnr?, format?, view?, layout?, delimiter?, has_header?, reuse?, client? }
---@param cb fun(err: table|nil, session: table|nil)|nil
function M.open(opts, cb)
  opts = opts or {}
  local client = opts.client or client_mod.shared()

  -- If called without a path on a buffer that is already a Specio workspace, focus/reuse it.
  if (not opts.path or opts.path == "") and opts.reuse ~= false then
    local target_buf = opts.bufnr or vim.api.nvim_get_current_buf()
    local existing_buf_sess = buf_to_session[target_buf]
    if existing_buf_sess and not existing_buf_sess.closed then
      if opts.view and opts.view ~= existing_buf_sess.active_view then
        existing_buf_sess:switch_view(opts.view)
      end
      existing_buf_sess:focus({ layout = opts.layout })
      if cb then
        vim.schedule(function()
          cb(nil, existing_buf_sess)
        end)
      end
      return
    end
  end

  local source_spec, source_key, source_bufnr, source_changedtick = resolve_source(opts)

  local existing = find_reusable_session(client, source_key, opts, source_changedtick)
  if existing then
    if opts.view and opts.view ~= existing.active_view then
      existing:switch_view(opts.view)
    end
    existing:focus({ layout = opts.layout })
    if cb then
      vim.schedule(function()
        cb(nil, existing)
      end)
    end
    return
  end

  local pending_key = nil
  if opts.reuse ~= false then
    pending_key = build_pending_key(client, source_key, opts)
    local inflight = opening_requests[pending_key]
    if inflight then
      table.insert(inflight.waiters, { cb = cb, opts = opts })
      return
    end
    opening_requests[pending_key] = {
      waiters = { { cb = cb, opts = opts } },
    }
  end

  local open_options = vim.empty_dict()
  if opts.delimiter ~= nil or opts.has_header ~= nil then
    open_options = {
      delimiter = opts.delimiter,
      has_header = opts.has_header,
    }
  end

  local function finish_waiters(err, sess)
    local waiters
    if pending_key then
      local entry = opening_requests[pending_key]
      opening_requests[pending_key] = nil
      waiters = entry and entry.waiters or {}
    else
      waiters = { { cb = cb, opts = opts } }
    end
    for idx, w in ipairs(waiters) do
      if not err and sess and idx > 1 and w.opts then
        if w.opts.view and w.opts.view ~= sess.active_view then
          sess:switch_view(w.opts.view)
        end
        if w.opts.layout then
          sess:focus({ layout = w.opts.layout })
        end
      end
      if w.cb then
        w.cb(err, sess)
      end
    end
  end

  client:request("session.open", {
    source = source_spec,
    format = opts.format or "auto",
    options = open_options,
  }, function(err, snap)
    if err then
      vim.notify("Specio open failed: " .. protocol.format_error(err), vim.log.levels.ERROR)
      finish_waiters(err, nil)
      return
    end
    local session = M.create(client, snap, {
      view = opts.view,
      layout = opts.layout,
      source_key = source_key,
      source_spec = source_spec,
      source_bufnr = source_bufnr,
      source_changedtick = source_changedtick,
      requested_format = opts.format or "auto",
      open_options = open_options,
    })
    finish_waiters(nil, session)
  end)
end

---@return table|nil
function M.current()
  local buf = vim.api.nvim_get_current_buf()
  local sess = buf_to_session[buf]
  if sess and not sess.closed then
    return sess
  end
  return nil
end

---@param bufnr integer
---@return table|nil
function M.find_by_buf(bufnr)
  local sess = buf_to_session[bufnr]
  if sess and not sess.closed then
    return sess
  end
  return nil
end

---Return all active Specio sessions ordered by most recently accessed.
---@return table[]
function M.list()
  local out = {}
  for _, s in pairs(active_sessions) do
    if not s.closed then
      table.insert(out, s)
    end
  end
  table.sort(out, function(a, b)
    if (a.last_accessed or 0) ~= (b.last_accessed or 0) then
      return (a.last_accessed or 0) > (b.last_accessed or 0)
    end
    return (a.created_seq or 0) > (b.created_seq or 0)
  end)
  return out
end

function M.close_all()
  for _, s in ipairs(M.list()) do
    s:close()
  end
end

return M
