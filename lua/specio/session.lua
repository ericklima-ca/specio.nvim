local client_mod = require("specio.core.client")
local events_view_mod = require("specio.views.events")
local inspector = require("specio.ui.inspector")
local layout = require("specio.ui.layout")
local protocol = require("specio.core.protocol")
local raw_view_mod = require("specio.views.raw")
local table_view_mod = require("specio.views.table")
local tree_view_mod = require("specio.views.tree")
local workbook_view_mod = require("specio.views.workbook")

local M = {}

local active_sessions = {} -- [session_id] = Session
local buf_to_session = {} -- [bufnr] = Session

local Session = {}
Session.__index = Session

---@param client table
---@param snapshot table SessionSnapshot from `session.open`
---@param opts table|nil
---@return table
function M.create(client, snapshot, opts)
  opts = opts or {}
  local ws = layout.open_workspace(snapshot.name or "dataset", opts.layout)

  local self = setmetatable({
    client = client,
    session_id = snapshot.session_id,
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
    workspace = ws,
    inspector = nil,
    active_view = opts.view or snapshot.default_view or "table",
    views = {},
    closed = false,
    augroup = nil,
  }, Session)

  self.views.table = table_view_mod.new(self)
  self.views.tree = tree_view_mod.new(self)
  self.views.workbook = workbook_view_mod.new(self)
  self.views.events = events_view_mod.new(self)
  self.views.raw = raw_view_mod.new(self)

  active_sessions[self.session_id] = self
  buf_to_session[ws.buf] = self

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

function Session:_register_autocmds()
  local group = vim.api.nvim_create_augroup("SpecioSession_" .. self.session_id:gsub("%W", "_"), {
    clear = true,
  })
  self.augroup = group

  vim.api.nvim_create_autocmd({ "VimResized", "WinResized" }, {
    group = group,
    callback = function()
      if self.closed then
        return
      end
      local v = self.views[self.active_view]
      if v and v.render then
        if v.clamp_cursor then
          v:clamp_cursor()
        end
        v:render()
        if v.ensure_viewport_loaded then
          v:ensure_viewport_loaded()
        end
      end
    end,
  })

  vim.api.nvim_create_autocmd("BufWipeout", {
    group = group,
    buffer = self.workspace.buf,
    once = true,
    callback = function()
      if not self.closed then
        self:close({ skip_ui_close = true })
      end
    end,
  })
end

function Session:_clear_buffer_keymaps()
  local ws = self.workspace
  if not ws or not ws.buf or not vim.api.nvim_buf_is_valid(ws.buf) then
    return
  end
  for _, km in ipairs(vim.api.nvim_buf_get_keymap(ws.buf, "n")) do
    pcall(vim.keymap.del, "n", km.lhs, { buffer = ws.buf })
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
  inspector.close(self)
  self:_clear_buffer_keymaps()
  self.active_view = view_name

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

---@param cb fun(err: table|nil, snapshot: table|nil)|nil
function Session:refresh(cb)
  if self.closed then
    return
  end
  local tv = self.views.table
  if tv then
    tv.loading_message = "Refreshing..."
    if self.active_view == "table" then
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
      vim.notify("Specio refresh failed: " .. protocol.format_error(err), vim.log.levels.ERROR)
      if tv and self.active_view == "table" then
        tv:render()
      end
      if cb then
        cb(err, nil)
      end
      return
    end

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
      self.views.table:sync_columns_from_meta()
      self.views.table:invalidate_cache()
    end
    if self.views.tree then
      self.views.tree:reset_from_session()
    end
    if self.views.workbook then
      self.views.workbook:reset_for_sheet_change()
    end
    if self.views.events then
      self.views.events:reset_from_session()
    end
    if self.views.raw then
      self.views.raw:invalidate()
    end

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
  local target_win = self.workspace and self.workspace.origin_win

  if target_win and vim.api.nvim_win_is_valid(target_win) and target_win ~= self.workspace.win then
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

  if self.views and self.views.events and self.views.events.destroy then
    self.views.events:destroy()
  end
  if self.views and self.views.workbook and self.views.workbook.destroy then
    self.views.workbook:destroy()
  end
  inspector.close(self)
  active_sessions[self.session_id] = nil
  if self.workspace and self.workspace.buf then
    buf_to_session[self.workspace.buf] = nil
  end
  if self.augroup then
    pcall(vim.api.nvim_del_augroup_by_id, self.augroup)
    self.augroup = nil
  end

  if not opts.skip_ui_close then
    layout.close_workspace(self.workspace)
  end

  if self.client and self.client:is_ready() then
    self.client:request("session.close", { session_id = self.session_id }, function() end)
  end
end

---Open a file or buffer source asynchronously and create a Specio session.
---@param opts table { path?, bufnr?, format?, view?, layout?, delimiter?, has_header?, client? }
---@param cb fun(err: table|nil, session: table|nil)|nil
function M.open(opts, cb)
  opts = opts or {}
  local client = opts.client or client_mod.shared()
  local source_spec

  if opts.path and opts.path ~= "" then
    source_spec = {
      kind = "file",
      path = vim.fn.fnamemodify(vim.fn.expand(opts.path), ":p"),
    }
  else
    local bufnr = opts.bufnr or vim.api.nvim_get_current_buf()
    local buf_name = vim.api.nvim_buf_get_name(bufnr)
    local is_modified = vim.bo[bufnr].modified
    if buf_name ~= "" and not is_modified and vim.fn.filereadable(buf_name) == 1 then
      source_spec = {
        kind = "file",
        path = vim.fn.fnamemodify(buf_name, ":p"),
      }
    else
      local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
      local display_name = buf_name ~= "" and vim.fn.fnamemodify(buf_name, ":t") or "[Buffer]"
      source_spec = {
        kind = "buffer",
        name = display_name,
        content = table.concat(lines, "\n") .. "\n",
        path = buf_name ~= "" and vim.fn.fnamemodify(buf_name, ":p") or nil,
      }
    end
  end

  local open_options = vim.empty_dict()
  if opts.delimiter ~= nil or opts.has_header ~= nil then
    open_options = {
      delimiter = opts.delimiter,
      has_header = opts.has_header,
    }
  end

  client:request("session.open", {
    source = source_spec,
    format = opts.format or "auto",
    options = open_options,
  }, function(err, snap)
    if err then
      vim.notify("Specio open failed: " .. protocol.format_error(err), vim.log.levels.ERROR)
      if cb then
        cb(err, nil)
      end
      return
    end
    local session = M.create(client, snap, {
      view = opts.view,
      layout = opts.layout,
    })
    if cb then
      cb(nil, session)
    end
  end)
end

---@return table|nil
function M.current()
  local buf = vim.api.nvim_get_current_buf()
  return buf_to_session[buf]
end

---@return table[]
function M.list()
  local out = {}
  for _, s in pairs(active_sessions) do
    table.insert(out, s)
  end
  return out
end

function M.close_all()
  for _, s in ipairs(M.list()) do
    s:close()
  end
end

return M
