local config = require("specio.config")
local help_ui = require("specio.ui.help")
local layout = require("specio.ui.layout")
local protocol = require("specio.core.protocol")
local text = require("specio.utils.text")

local M = {}

local NS = vim.api.nvim_create_namespace("specio_raw_view")
local PAGE_SIZE = 150

local RawView = {}
RawView.__index = RawView

---@param session table
---@return table
function M.new(session)
  return setmetatable({
    session = session,
    line_offset = 0,
    cursor_line = 0,
    total_lines = 0,
    cached_offset = nil,
    cached_lines = {},
    loading = false,
    error_message = nil,
  }, RawView)
end

function RawView:_metrics()
  local cfg = config.get()
  local win = self.session.active_window and self.session:active_window()
    or (self.session.workspace and self.session.workspace.win)
  local win_w, win_h = layout.window_dimensions(win)
  local header_lines = 2
  local footer_lines = 0
  if cfg.ui.show_status or cfg.ui.show_help then
    footer_lines = 1 + (cfg.ui.show_status and 1 or 0) + (cfg.ui.show_help and 1 or 0)
  end
  local body_h = math.max(1, win_h - header_lines - footer_lines)
  return body_h, win_w, header_lines
end

function RawView:invalidate()
  self.cached_offset = nil
  self.cached_lines = {}
end

function RawView:fetch_if_needed()
  if self.session.closed or self.session.backend_lost then
    return
  end
  if self.session.is_visible and not self.session:is_visible() then
    return
  end
  local body_h = self:_metrics()
  if
    self.cached_offset ~= nil
    and self.line_offset >= self.cached_offset
    and (self.line_offset + body_h) <= (self.cached_offset + #self.cached_lines)
  then
    self:render()
    return
  end

  local expected_rev = self.session.source_revision
  local req_offset = math.max(0, self.line_offset - 20)
  self.loading = true
  self:render()

  self.session.client:request("raw.viewport", {
    session_id = self.session.session_id,
    line_offset = req_offset,
    line_limit = math.max(PAGE_SIZE, body_h + 40),
    max_line_chars = 2048,
  }, function(err, res)
    self.loading = false
    if self.session.closed then
      return
    end
    if err then
      self.error_message = protocol.format_error(err)
      self:render()
      return
    end
    if res.source_revision ~= expected_rev then
      return
    end
    self.error_message = nil
    self.total_lines = res.total_lines or 0
    self.cached_offset = res.line_offset or 0
    self.cached_lines = res.lines or {}
    self.session.stale = res.stale == true
    if self.session.active_view == "raw" then
      self:render()
    end
  end)
end

function RawView:render()
  local ws = self.session.workspace
  if not ws or not ws.buf or not vim.api.nvim_buf_is_valid(ws.buf) then
    return
  end
  if self.session.is_visible and not self.session:is_visible() then
    self.session.render_dirty = true
    return
  end

  local cfg = config.get()
  local g = text.glyphs(cfg.ui.icons)
  local active_win = self.session.active_window and self.session:active_window() or ws.win
  local win_w_dim, win_h_dim = layout.window_dimensions(active_win)
  if self.session.note_rendered_size then
    self.session:note_rendered_size(win_w_dim, win_h_dim)
  end
  local body_h, win_w, header_lines = self:_metrics()
  local rule = text.rule(g.rule, win_w)

  local lines = {}
  local marks = {}
  local function mark(l, s, e, hl)
    if e > s then
      table.insert(marks, { line = l, s = s, e = e, hl = hl })
    end
  end

  local title = " Specio / " .. (self.session.name or "Untitled")
  local badge = (self.session.stale and (g.stale .. "  ") or "") .. "RAW "
  local gap = string.rep(" ", math.max(1, win_w - vim.api.nvim_strwidth(title) - vim.api.nvim_strwidth(badge)))
  local header_line = title .. gap .. badge
  table.insert(lines, header_line)
  mark(0, 0, #title, "SpecioTitle")
  mark(0, #header_line - #"RAW ", #header_line, "SpecioBadge")

  table.insert(lines, rule)
  mark(1, 0, #rule, "SpecioSeparator")

  local num_w = math.max(4, #text.format_int(math.max(1, self.total_lines)))

  if self.error_message then
    table.insert(lines, " Error: " .. self.error_message)
    mark(#lines - 1, 0, #lines[#lines], "SpecioError")
    for _ = 2, body_h do
      table.insert(lines, "")
    end
  elseif self.loading and #self.cached_lines == 0 then
    table.insert(lines, " Loading raw source...")
    mark(#lines - 1, 0, #lines[#lines], "SpecioLoading")
    for _ = 2, body_h do
      table.insert(lines, "")
    end
  else
    for i = 0, body_h - 1 do
      local target = self.line_offset + i
      local idx = self.cached_offset and (target - self.cached_offset + 1) or nil
      local item = idx and self.cached_lines[idx] or nil
      if item then
        local num = text.fit_cell(tostring(item.line_number), num_w, "right", g.ellipsis, false)
        local body_max = math.max(10, win_w - num_w - 4)
        local content = text.truncate_display(item.text or "", body_max, g.ellipsis)
        local full = " " .. num .. "  " .. content
        local lidx = #lines
        table.insert(lines, full)
        mark(lidx, 1, 1 + #num, "SpecioRowNumber")
        if target == self.cursor_line then
          mark(lidx, 0, #full, "SpecioRowActive")
        end
      else
        table.insert(lines, "")
      end
    end
  end

  if cfg.ui.show_status or cfg.ui.show_help then
    table.insert(lines, rule)
    mark(#lines - 1, 0, #rule, "SpecioSeparator")
    if cfg.ui.show_status then
      local s = string.format(
        " Line %s / %s%sRaw (read-only)",
        text.format_int(self.total_lines > 0 and (self.cursor_line + 1) or 0),
        text.format_int(self.total_lines),
        g.sep
      )
      table.insert(lines, s)
      mark(#lines - 1, 0, #s, "SpecioStatus")
    end
    if cfg.ui.show_help then
      local back_label = vim.tbl_contains(self.session.available_views, "table") and "Table"
        or (vim.tbl_contains(self.session.available_views, "events") and "Events" or "Tree")
      local h = string.format(
        " j/k Scroll  gg/G Top/Bottom  T %s view  r Refresh  ? Help  q Close",
        back_label
      )
      table.insert(lines, h)
      mark(#lines - 1, 0, #h, "SpecioHintDesc")
    end
  end

  vim.bo[ws.buf].modifiable = true
  vim.api.nvim_buf_set_lines(ws.buf, 0, -1, false, lines)
  vim.bo[ws.buf].modifiable = false

  vim.api.nvim_buf_clear_namespace(ws.buf, NS, 0, -1)
  for _, m in ipairs(marks) do
    pcall(vim.api.nvim_buf_set_extmark, ws.buf, NS, m.line, m.s, { end_col = m.e, hl_group = m.hl })
  end

  local row = math.min(#lines, header_lines + (self.cursor_line - self.line_offset) + 1)
  if self.session.sync_cursor_in_windows then
    self.session:sync_cursor_in_windows(math.max(1, row), 0)
  elseif ws.win and vim.api.nvim_win_is_valid(ws.win) then
    layout.set_cursor_locked(ws.win, math.max(1, row), 0, ws.buf)
  end
end

function RawView:move(delta)
  if self.total_lines == 0 then
    return
  end
  local body_h = self:_metrics()
  self.cursor_line = math.max(0, math.min(self.total_lines - 1, self.cursor_line + delta))
  if self.cursor_line < self.line_offset then
    self.line_offset = self.cursor_line
  elseif self.cursor_line >= self.line_offset + body_h then
    self.line_offset = self.cursor_line - body_h + 1
  end
  self:fetch_if_needed()
end

function RawView:jump_to_line(line_idx)
  if self.total_lines == 0 then
    return
  end
  local body_h = self:_metrics()
  self.cursor_line = math.max(0, math.min(self.total_lines - 1, line_idx))
  if self.cursor_line < self.line_offset or self.cursor_line >= self.line_offset + body_h then
    self.line_offset = math.max(0, math.min(math.max(0, self.total_lines - body_h), self.cursor_line))
  end
  self:fetch_if_needed()
end

function RawView:prompt_goto_line()
  if self.total_lines == 0 then
    return
  end
  vim.ui.input({
    prompt = string.format("Go to line (1..%s): ", text.format_int(self.total_lines)),
  }, function(input)
    if not input or vim.trim(input) == "" then
      return
    end
    local num = tonumber((vim.trim(input):gsub(",", "")))
    if not num or num ~= math.floor(num) or num < 1 then
      vim.notify("Specio: enter a valid positive line number", vim.log.levels.WARN)
      return
    end
    self:jump_to_line(num - 1)
  end)
end

function RawView:activate()
  local ws = self.session.workspace
  if ws and ws.buf and vim.api.nvim_buf_is_valid(ws.buf) then
    local buf = ws.buf
    local cfg = config.get()
    local km = cfg.keymaps
    local function map(lhs, rhs)
      if type(lhs) == "string" and lhs ~= "" then
        vim.keymap.set("n", lhs, rhs, { buffer = buf, silent = true, nowait = true })
      end
    end
    map("j", function() self:move(math.max(1, vim.v.count)) end)
    map("<Down>", function() self:move(math.max(1, vim.v.count)) end)
    map("k", function() self:move(-math.max(1, vim.v.count)) end)
    map("<Up>", function() self:move(-math.max(1, vim.v.count)) end)
    map("<S-Down>", function() self:move(self:_metrics()) end)
    map("<PageDown>", function() self:move(self:_metrics()) end)
    map("<S-Up>", function() self:move(-self:_metrics()) end)
    map("<PageUp>", function() self:move(-self:_metrics()) end)
    map("gg", function()
      if vim.v.count > 0 then
        self:jump_to_line(vim.v.count - 1)
      else
        self:jump_to_line(0)
      end
    end)
    map("G", function()
      if vim.v.count > 0 then
        self:jump_to_line(vim.v.count - 1)
      else
        self:jump_to_line(math.max(0, self.total_lines - 1))
      end
    end)
    map(km.goto_row, function() self:prompt_goto_line() end)
    map("<C-d>", function() self:move(math.max(1, math.floor(self:_metrics() / 2))) end)
    map("<C-u>", function() self:move(-math.max(1, math.floor(self:_metrics() / 2))) end)
    map("T", function()
      local target
      if vim.tbl_contains(self.session.available_views, "table") then
        target = "table"
      elseif vim.tbl_contains(self.session.available_views, "events") then
        target = "events"
      elseif vim.tbl_contains(self.session.available_views, "tree") then
        target = "tree"
      else
        target = self.session.available_views[1]
      end
      if target and target ~= "raw" then
        self.session:switch_view(target)
      end
    end)
    map(km.workspaces, function() require("specio.ui.switcher").open() end)
    map(km.refresh, function() self.session:refresh() end)
    map(km.help, function() help_ui.open("raw") end)
    map(km.close, function() self.session:close() end)
  end
  self:fetch_if_needed()
end

function RawView:ensure_viewport_loaded()
  self:fetch_if_needed()
end

return M
