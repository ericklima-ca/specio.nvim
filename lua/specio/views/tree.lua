local config = require("specio.config")
local help_ui = require("specio.ui.help")
local highlights = require("specio.ui.highlights")
local inspector = require("specio.ui.inspector")
local layout = require("specio.ui.layout")
local protocol = require("specio.core.protocol")
local text = require("specio.utils.text")

local M = {}

local NS = vim.api.nvim_create_namespace("specio_tree_view")
local CHILDREN_PAGE_SIZE = 200

local TreeView = {}
TreeView.__index = TreeView

---@param session table
---@return table
function M.new(session)
  local self = setmetatable({
    session = session,
    nodes = {}, -- [node_id] = TreeNodeDto
    children_by_id = {}, -- [node_id] = { list = TreeNodeDto[], total = int, has_more = bool }
    expanded = {}, -- [node_id] = true
    loading_nodes = {}, -- [node_id] = true
    visible_rows = {}, -- flattened list of { kind = "node"|"load_more", node_id, parent_id, depth, next_offset, remaining }
    cursor_idx = 0, -- 0-based into visible_rows
    row_offset = 0, -- 0-based viewport top
    -- Search state
    last_search_input = "",
    search_query = nil,
    search_matches = {},
    search_match_map = {}, -- [node_id] = match_idx
    search_total = 0,
    search_truncated = false,
    current_match_idx = nil,
    -- UI state
    loading_message = nil,
    error_message = nil,
    initialized_rev = nil,
  }, TreeView)

  self:reset_from_session()
  return self
end

function TreeView:reset_from_session()
  self.nodes = {}
  self.children_by_id = {}
  self.expanded = {}
  self.loading_nodes = {}
  self.visible_rows = {}
  self.cursor_idx = 0
  self.row_offset = 0
  self.error_message = nil
  self:clear_search()

  if self.session.tree_root then
    self.nodes[self.session.tree_root.node_id] = self.session.tree_root
    self:rebuild_visible_rows()
  end
  self.initialized_rev = nil
end

function TreeView:clear_search()
  self.search_query = nil
  self.search_matches = {}
  self.search_match_map = {}
  self.search_total = 0
  self.search_truncated = false
  self.current_match_idx = nil
end

---@return integer body_height, integer win_width, integer header_lines
function TreeView:_metrics()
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

function TreeView:rebuild_visible_rows()
  local rows = {}
  local root = self.session.tree_root
  if not root then
    self.visible_rows = rows
    self.cursor_idx = 0
    self.row_offset = 0
    return
  end

  self.nodes[root.node_id] = self.nodes[root.node_id] or root

  local function walk(node_id, depth)
    table.insert(rows, {
      kind = "node",
      node_id = node_id,
      depth = depth,
    })

    if self.expanded[node_id] then
      local cinfo = self.children_by_id[node_id]
      if cinfo then
        for _, child in ipairs(cinfo.list) do
          self.nodes[child.node_id] = child
          walk(child.node_id, depth + 1)
        end
        if cinfo.has_more then
          table.insert(rows, {
            kind = "load_more",
            parent_id = node_id,
            depth = depth + 1,
            next_offset = #cinfo.list,
            remaining = math.max(0, (cinfo.total or 0) - #cinfo.list),
          })
        end
      end
    end
  end

  walk(root.node_id, 0)
  self.visible_rows = rows
  self:clamp_cursor()
end

function TreeView:clamp_cursor()
  local total = #self.visible_rows
  if total == 0 then
    self.cursor_idx = 0
    self.row_offset = 0
    return
  end
  self.cursor_idx = math.max(0, math.min(total - 1, self.cursor_idx))
  local body_h = self:_metrics()
  if self.cursor_idx < self.row_offset then
    self.row_offset = self.cursor_idx
  elseif self.cursor_idx >= self.row_offset + body_h then
    self.row_offset = self.cursor_idx - body_h + 1
  end
  self.row_offset = math.max(0, math.min(math.max(0, total - body_h), self.row_offset))
end

---@return table|nil visible row entry
function TreeView:current_row_entry()
  return self.visible_rows[self.cursor_idx + 1]
end

---@return table|nil TreeNodeDto
function TreeView:current_node()
  local entry = self:current_row_entry()
  if not entry or entry.kind ~= "node" then
    return nil
  end
  return self.nodes[entry.node_id]
end

---@param node_id integer
---@param offset integer
---@param cb fun(err: table|nil, page: table|nil)|nil
function TreeView:fetch_children(node_id, offset, cb)
  if self.loading_nodes[node_id] then
    return
  end
  self.loading_nodes[node_id] = true

  local expected_src_rev = self.session.source_revision
  local expected_view_rev = self.session.view_revision

  self.session.client:request("tree.children", {
    session_id = self.session.session_id,
    node_id = node_id,
    offset = offset,
    limit = CHILDREN_PAGE_SIZE,
    max_preview_chars = 160,
  }, function(err, res)
    self.loading_nodes[node_id] = nil
    if self.session.closed then
      return
    end
    if err then
      self.error_message = protocol.format_error(err)
      self:render()
      if cb then
        cb(err, nil)
      end
      return
    end
    if
      res.session_id ~= self.session.session_id
      or res.source_revision ~= expected_src_rev
      or res.view_revision ~= expected_view_rev
    then
      return
    end

    self.error_message = nil
    self.session.stale = res.stale == true
    local page = res.page
    local existing = self.children_by_id[node_id]
    if offset == 0 or not existing then
      existing = { list = {}, total = page.total_children, has_more = page.has_more }
      self.children_by_id[node_id] = existing
    end
    for _, child in ipairs(page.children or {}) do
      self.nodes[child.node_id] = child
      table.insert(existing.list, child)
    end
    existing.total = page.total_children
    existing.has_more = page.has_more

    self:rebuild_visible_rows()
    if self.session.active_view == "tree" then
      self:render()
    end
    if cb then
      cb(nil, page)
    end
  end)
end

---@param node_id integer
---@param cb fun(err: table|nil)|nil
function TreeView:expand_node(node_id, cb)
  local node = self.nodes[node_id]
  if not node or not node.is_container then
    if cb then
      cb(nil)
    end
    return
  end
  self.expanded[node_id] = true
  if self.children_by_id[node_id] then
    self:rebuild_visible_rows()
    self:render()
    if cb then
      cb(nil)
    end
    return
  end
  self:fetch_children(node_id, 0, function(err)
    if cb then
      cb(err)
    end
  end)
end

function TreeView:collapse_node(node_id)
  if self.expanded[node_id] then
    self.expanded[node_id] = nil
    self:rebuild_visible_rows()
    self:render()
  end
end

function TreeView:toggle_current(cb)
  local entry = self:current_row_entry()
  if not entry then
    return
  end
  if entry.kind == "load_more" then
    self:fetch_children(entry.parent_id, entry.next_offset, cb)
    return
  end
  local node = self.nodes[entry.node_id]
  if not node or not node.is_container then
    return
  end
  if self.expanded[node.node_id] then
    self:collapse_node(node.node_id)
    if cb then
      cb(nil)
    end
  else
    self:expand_node(node.node_id, cb)
  end
end

function TreeView:collapse_or_parent()
  local entry = self:current_row_entry()
  if not entry then
    return
  end
  if entry.kind == "load_more" then
    self:focus_node_id(entry.parent_id)
    return
  end
  local node = self.nodes[entry.node_id]
  if not node then
    return
  end
  if node.is_container and self.expanded[node.node_id] then
    self:collapse_node(node.node_id)
  elseif node.parent_id ~= nil and node.parent_id ~= vim.NIL then
    self:focus_node_id(node.parent_id)
  end
end

function TreeView:expand_recursive_current(max_depth, cb)
  local node = self:current_node()
  if not node or not node.is_container then
    return
  end
  self.loading_message = "Expanding..."
  self:render()

  local expected_src_rev = self.session.source_revision
  local expected_view_rev = self.session.view_revision

  self.session.client:request("tree.expand_recursive", {
    session_id = self.session.session_id,
    node_id = node.node_id,
    max_depth = max_depth or 4,
    max_nodes = 500,
    max_preview_chars = 160,
  }, function(err, res)
    self.loading_message = nil
    if self.session.closed then
      return
    end
    if err then
      vim.notify("Specio expand failed: " .. protocol.format_error(err), vim.log.levels.ERROR)
      self:render()
      if cb then
        cb(err, nil)
      end
      return
    end
    if
      res.source_revision ~= expected_src_rev
      or res.view_revision ~= expected_view_rev
    then
      return
    end

    for _, group in ipairs(res.groups or {}) do
      self.expanded[group.parent_id] = true
      local list = {}
      for _, child in ipairs(group.children or {}) do
        self.nodes[child.node_id] = child
        table.insert(list, child)
      end
      self.children_by_id[group.parent_id] = {
        list = list,
        total = group.total_children,
        has_more = group.has_more,
      }
    end

    self:rebuild_visible_rows()
    self:render()
    if res.truncated then
      vim.notify(
        "Specio: recursive expansion reached safety limit (500 nodes / depth 4); expand subtrees individually",
        vim.log.levels.INFO
      )
    end
    if cb then
      cb(nil, res)
    end
  end)
end

function TreeView:collapse_all()
  self.expanded = {}
  local root = self.session.tree_root
  if root and root.is_container then
    self.expanded[root.node_id] = true
  end
  self:rebuild_visible_rows()
  self.cursor_idx = 0
  self.row_offset = 0
  self:render()
end

---@param target_node_id integer
---@return boolean found
function TreeView:focus_node_id(target_node_id)
  for i, row in ipairs(self.visible_rows) do
    if row.kind == "node" and row.node_id == target_node_id then
      self.cursor_idx = i - 1
      self:clamp_cursor()
      self:render()
      return true
    end
  end
  return false
end

function TreeView:jump_sibling(step)
  local entry = self:current_row_entry()
  if not entry or entry.kind ~= "node" then
    return
  end
  local cur = self.nodes[entry.node_id]
  if not cur or cur.parent_id == nil or cur.parent_id == vim.NIL then
    return
  end
  local pinfo = self.children_by_id[cur.parent_id]
  if not pinfo or #pinfo.list == 0 then
    return
  end
  for i, child in ipairs(pinfo.list) do
    if child.node_id == cur.node_id then
      local target = pinfo.list[i + step]
      if target then
        self:focus_node_id(target.node_id)
      end
      return
    end
  end
end

-- === Navigation ===

function TreeView:move(delta)
  if #self.visible_rows == 0 then
    return
  end
  self.cursor_idx = math.max(0, math.min(#self.visible_rows - 1, self.cursor_idx + delta))
  self:clamp_cursor()
  self:render()
end

function TreeView:jump_to_row(idx)
  if #self.visible_rows == 0 then
    return
  end
  self.cursor_idx = math.max(0, math.min(#self.visible_rows - 1, idx))
  self:clamp_cursor()
  self:render()
end

function TreeView:scroll_page(factor)
  local body_h = self:_metrics()
  local mag = math.max(1, math.floor(body_h * math.abs(factor)))
  local step = factor < 0 and -mag or mag
  self:move(step)
end

function TreeView:prompt_goto_row()
  local total = #self.visible_rows
  if total == 0 then
    return
  end
  vim.ui.input({
    prompt = string.format("Go to visible node line (1..%s): ", text.format_int(total)),
  }, function(input)
    if not input or vim.trim(input) == "" then
      return
    end
    local num = tonumber((vim.trim(input):gsub(",", "")))
    if not num or num ~= math.floor(num) or num < 1 then
      vim.notify("Specio: enter a valid positive line number", vim.log.levels.WARN)
      return
    end
    self:jump_to_row(num - 1)
  end)
end

-- === Inspect, Copy, Source Jump, JSONL Record Stepping ===

function TreeView:inspect_current(cb)
  local entry = self:current_row_entry()
  if not entry then
    return
  end
  if entry.kind == "load_more" then
    self:fetch_children(entry.parent_id, entry.next_offset, cb)
    return
  end

  self.session.client:request("tree.inspect_node", {
    session_id = self.session.session_id,
    node_id = entry.node_id,
  }, function(err, res)
    if self.session.closed then
      return
    end
    if err then
      vim.notify("Specio inspect failed: " .. protocol.format_error(err), vim.log.levels.ERROR)
      if cb then
        cb(err, nil)
      end
      return
    end
    if not self.session.is_visible or self.session:is_visible() then
      inspector.open_node(self.session, res.inspection)
    end
    if cb then
      cb(nil, res.inspection)
    end
  end)
end

function TreeView:yank_current(subtree, cb)
  local node = self:current_node()
  if not node then
    return
  end
  self.session.client:request("tree.inspect_node", {
    session_id = self.session.session_id,
    node_id = node.node_id,
  }, function(err, res)
    if self.session.closed then
      return
    end
    if err or not res or not res.inspection then
      vim.notify("Specio copy failed: " .. protocol.format_error(err or "unknown"), vim.log.levels.ERROR)
      if cb then
        cb(err, nil)
      end
      return
    end
    local val = subtree and res.inspection.subtree_json or res.inspection.raw_value
    vim.fn.setreg('"', val or "")
    pcall(vim.fn.setreg, "+", val or "")
    vim.notify(
      string.format("Specio: copied %s (%d bytes)", subtree and "JSON subtree" or "node value", #(val or "")),
      vim.log.levels.INFO
    )
    if cb then
      cb(nil, val)
    end
  end)
end

function TreeView:yank_path(as_jsonpath)
  local node = self:current_node()
  if not node then
    return
  end
  local val = as_jsonpath and (node.jsonpath or "$") or (node.pointer or "")
  vim.fn.setreg('"', val)
  pcall(vim.fn.setreg, "+", val)
  vim.notify(
    string.format("Specio: copied %s: %s", as_jsonpath and "JSONPath" or "JSON Pointer", val == "" and "(root)" or val),
    vim.log.levels.INFO
  )
end

function TreeView:goto_source()
  local node = self:current_node()
  if not node then
    return
  end
  local path = self.session.source_info and self.session.source_info.path
  self.session:jump_to_source({
    path = path,
    line = node.source_line or 1,
    byte_offset = node.byte_offset or 0,
  })
end

function TreeView:select_jsonl_record(params, cb)
  if self.session.format ~= "jsonl" then
    vim.notify("Specio: record stepping is only available for JSONL sources", vim.log.levels.INFO)
    return
  end
  self.loading_message = "Loading record..."
  self:render()

  self.session.client:request("tree.select_record", vim.tbl_extend("force", {
    session_id = self.session.session_id,
  }, params), function(err, res)
    self.loading_message = nil
    if self.session.closed then
      return
    end
    if err then
      vim.notify("Specio record load failed: " .. protocol.format_error(err), vim.log.levels.ERROR)
      self:render()
      if cb then
        cb(err, nil)
      end
      return
    end
    self.session.source_revision = res.source_revision
    self.session.view_revision = res.view_revision
    self.session.jsonl_record_index = res.jsonl_record_index
    self.session.jsonl_total_records = res.jsonl_total_records
    self.session.tree_meta = res.tree_meta
    self.session.tree_root = res.tree_root
    self:reset_from_session()
    self:_auto_expand_initial(function()
      if cb then
        cb(nil, res)
      end
    end)
  end)
end

function TreeView:step_jsonl_record(delta)
  if self.session.format ~= "jsonl" then
    return
  end
  local total = self.session.jsonl_total_records or 0
  if total == 0 then
    return
  end
  local cur = self.session.jsonl_record_index or 0
  local next_idx = math.max(0, math.min(total - 1, cur + delta))
  if next_idx ~= cur then
    self:select_jsonl_record({ record_index = next_idx })
  end
end

-- === Structural Search (auto-expanding ancestors to reveal deep matches) ===

---@param input string
---@return table parsed
function M.parse_search_input(input)
  local mode = "plain"
  local case_sensitive = false
  local target = "both"
  local rest = input

  while true do
    if vim.startswith(rest, "re:") then
      mode = "regex"
      rest = rest:sub(4)
    elseif vim.startswith(rest, "cs:") then
      case_sensitive = true
      rest = rest:sub(4)
    elseif vim.startswith(rest, "key:") then
      target = "keys"
      rest = rest:sub(5)
    elseif vim.startswith(rest, "val:") then
      target = "values"
      rest = rest:sub(5)
    else
      break
    end
  end

  return {
    query = rest,
    mode = mode,
    case_sensitive = case_sensitive,
    target = target,
  }
end

function TreeView:prompt_search()
  vim.ui.input({
    prompt = "Tree Search (prefix key:, val:, re:, cs:): ",
    default = self.last_search_input or "",
  }, function(input)
    if input == nil then
      return
    end
    self:run_search_input(input)
  end)
end

function TreeView:run_search_input(input, cb)
  self.last_search_input = input
  if vim.trim(input) == "" then
    self:clear_search()
    self:render()
    if cb then
      cb(nil, nil)
    end
    return
  end
  local parsed = M.parse_search_input(input)
  self:search(parsed, cb)
end

function TreeView:search(opts, cb)
  self.loading_message = "Searching..."
  self:render()

  local expected_src_rev = self.session.source_revision
  local expected_view_rev = self.session.view_revision

  self.session.client:request("tree.search", {
    session_id = self.session.session_id,
    query = opts.query,
    mode = opts.mode or "plain",
    target = opts.target or "both",
    case_sensitive = opts.case_sensitive == true,
    max_matches = opts.max_matches or 5000,
  }, function(err, res)
    self.loading_message = nil
    if self.session.closed then
      return
    end
    if err then
      vim.notify("Specio tree search error: " .. protocol.format_error(err), vim.log.levels.ERROR)
      self:render()
      if cb then
        cb(err, nil)
      end
      return
    end
    if
      res.source_revision ~= expected_src_rev
      or res.view_revision ~= expected_view_rev
    then
      return
    end

    self.search_query = opts
    self.search_matches = res.matches or {}
    self.search_total = res.total_matches or #self.search_matches
    self.search_truncated = res.truncated == true
    self.search_match_map = {}
    for i, m in ipairs(self.search_matches) do
      self.search_match_map[m.node_id] = i
    end

    if #self.search_matches > 0 then
      self:jump_to_match(1, function()
        if cb then
          cb(nil, res)
        end
      end)
    else
      self.current_match_idx = nil
      vim.notify("Specio: no matches for '" .. opts.query .. "'", vim.log.levels.INFO)
      self:render()
      if cb then
        cb(nil, res)
      end
    end
  end)
end

function TreeView:_ensure_chain_expanded(ancestors, target_node_id, idx, done)
  if idx > #ancestors then
    self:rebuild_visible_rows()
    self:focus_node_id(target_node_id)
    if done then
      done()
    end
    return
  end

  local aid = ancestors[idx]
  local next_needed = ancestors[idx + 1] or target_node_id
  self.expanded[aid] = true

  local function check_or_load_more()
    local cinfo = self.children_by_id[aid]
    if not cinfo then
      self:fetch_children(aid, 0, function(err)
        if err then
          if done then
            done()
          end
          return
        end
        check_or_load_more()
      end)
      return
    end

    -- Check if `next_needed` is already loaded among `aid`'s fetched children
    for _, ch in ipairs(cinfo.list) do
      if ch.node_id == next_needed then
        self:_ensure_chain_expanded(ancestors, target_node_id, idx + 1, done)
        return
      end
    end

    if cinfo.has_more then
      self:fetch_children(aid, #cinfo.list, function(err)
        if err then
          if done then
            done()
          end
          return
        end
        check_or_load_more()
      end)
    else
      self:_ensure_chain_expanded(ancestors, target_node_id, idx + 1, done)
    end
  end

  check_or_load_more()
end

function TreeView:jump_to_match(idx, done)
  if #self.search_matches == 0 then
    if done then
      done()
    end
    return
  end
  local wrapped = ((idx - 1) % #self.search_matches) + 1
  self.current_match_idx = wrapped
  local m = self.search_matches[wrapped]
  self:_ensure_chain_expanded(m.ancestor_ids or {}, m.node_id, 1, done)
end

function TreeView:next_match(step)
  if #self.search_matches == 0 then
    vim.notify("Specio: no active search matches", vim.log.levels.INFO)
    return
  end
  local base = self.current_match_idx or 0
  self:jump_to_match(base + step)
end

-- === Rendering ===

function TreeView:render()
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
  local function add_mark(line_idx, s, e, hl, prio)
    if e > s then
      table.insert(marks, { line = line_idx, s = s, e = e, hl = hl, prio = prio or 100 })
    end
  end

  -- Title bar
  local left_title = " Specio / " .. (self.session.name or "Untitled")
  local right_parts = {}
  if self.session.stale then
    table.insert(right_parts, g.stale)
  end
  if self.loading_message then
    table.insert(right_parts, self.loading_message)
  end
  if self.session.format == "jsonl" and self.session.jsonl_total_records then
    table.insert(
      right_parts,
      string.format(
        "Record %s/%s",
        text.format_int((self.session.jsonl_record_index or 0) + 1),
        text.format_int(self.session.jsonl_total_records)
      )
    )
  end
  table.insert(right_parts, "TREE")
  local right_badge = table.concat(right_parts, "  ") .. " "

  local lw = vim.api.nvim_strwidth(left_title)
  local rw = vim.api.nvim_strwidth(right_badge)
  if lw + rw + 2 > win_w then
    left_title = text.truncate_display(left_title, math.max(10, win_w - rw - 2), g.ellipsis)
    lw = vim.api.nvim_strwidth(left_title)
  end
  local title_gap = string.rep(" ", math.max(1, win_w - lw - rw))
  local title_line = left_title .. title_gap .. right_badge
  table.insert(lines, title_line)
  add_mark(0, 0, #left_title, "SpecioTitle", 110)
  add_mark(0, #title_line - #"TREE ", #title_line, "SpecioBadge", 120)

  table.insert(lines, rule)
  add_mark(1, 0, #rule, "SpecioSeparator", 100)

  -- Dynamic left-column alignment width for crisp key : value columns
  local key_col_w = math.max(24, math.min(44, math.floor(win_w * 0.42)))

  if self.error_message then
    table.insert(lines, " Error: " .. self.error_message)
    add_mark(#lines - 1, 0, #lines[#lines], "SpecioError", 130)
    for _ = 2, body_h do
      table.insert(lines, "")
    end
  elseif #self.visible_rows == 0 then
    table.insert(lines, " (Empty JSON document)")
    add_mark(#lines - 1, 0, #lines[#lines], "SpecioStatus", 110)
    for _ = 2, body_h do
      table.insert(lines, "")
    end
  else
    for i = 0, body_h - 1 do
      local row_idx = self.row_offset + i
      local entry = self.visible_rows[row_idx + 1]
      local lnum = #lines
      if not entry then
        table.insert(lines, "")
      elseif entry.kind == "load_more" then
        local indent = " " .. string.rep("  ", entry.depth)
        local txt = string.format(
          "%s%s Load more (%s remaining — press Enter or Space)",
          indent,
          g.ellipsis,
          text.format_int(entry.remaining)
        )
        table.insert(lines, txt)
        add_mark(lnum, 0, #txt, "SpecioStatus", 110)
        if row_idx == self.cursor_idx then
          add_mark(lnum, 0, #txt, "SpecioRowActive", 140)
        end
      else
        local node = self.nodes[entry.node_id]
        local is_active = (row_idx == self.cursor_idx)
        local indent = " " .. string.rep("  ", entry.depth)
        local toggle_str
        if node.is_container then
          toggle_str = (self.expanded[node.node_id] and g.expanded or g.collapsed) .. " "
        else
          toggle_str = "  "
        end

        local label_str = node.label or ""
        local left_raw = indent .. toggle_str .. label_str
        local left_disp_w = vim.api.nvim_strwidth(left_raw)
        local left_text = left_raw
        if left_disp_w > key_col_w - 2 then
          left_text = text.truncate_display(left_raw, math.max(8, key_col_w - 2), g.ellipsis)
          left_disp_w = vim.api.nvim_strwidth(left_text)
        end
        local pad = string.rep(" ", math.max(2, key_col_w - left_disp_w))

        local val_max = math.max(12, win_w - left_disp_w - #pad - 2)
        local preview = node.preview or ""
        if node.is_container and not cfg.tree.show_counts then
          preview = node.kind == "object" and "Object" or "Array"
        end

        local suffix = ""
        if node.duplicate_key then
          suffix = suffix .. "  " .. g.dup_warn
        end
        if node.precision_warning then
          suffix = suffix .. "  " .. g.prec_warn
        end

        local preview_fit, was_trunc = text.truncate_display(
          preview,
          math.max(8, val_max - vim.api.nvim_strwidth(suffix)),
          g.ellipsis
        )
        if node.truncated and not was_trunc then
          was_trunc = true
        end

        local full_line = left_text .. pad .. preview_fit .. suffix
        table.insert(lines, full_line)

        -- Byte-accurate highlights
        local toggle_start = #indent
        local toggle_end = toggle_start + #toggle_str
        local label_start = toggle_end
        local label_end = #left_text
        local val_start = #left_text + #pad
        local val_end = val_start + #preview_fit

        if node.is_container then
          add_mark(lnum, toggle_start, toggle_end, "SpecioTreeToggle", 115)
        end
        local key_hl = (node.key ~= nil and node.key ~= vim.NIL) and "SpecioTreeKey" or "SpecioTreeIndex"
        if node.node_id == 0 then
          key_hl = "SpecioTitle"
        end
        add_mark(lnum, label_start, label_end, key_hl, 115)

        local val_hl = highlights.for_value(node.kind or "string", node.preview)
        add_mark(lnum, val_start, val_end, val_hl, 115)
        if was_trunc and #preview_fit >= #g.ellipsis then
          add_mark(lnum, val_end - #g.ellipsis, val_end, "SpecioTruncated", 120)
        end
        if #suffix > 0 then
          add_mark(lnum, val_end, #full_line, "SpecioTreeWarn", 120)
        end

        local match_idx = self.search_match_map[node.node_id]
        if match_idx then
          local mhl = (match_idx == self.current_match_idx) and "SpecioMatchCurrent" or "SpecioMatch"
          add_mark(lnum, label_start, val_end, mhl, 130)
        end

        if is_active then
          add_mark(lnum, 0, #full_line, "SpecioRowActive", 95)
          add_mark(lnum, label_start, label_end, "SpecioCellActive", 145)
        end
      end
    end
  end

  -- Footer
  if cfg.ui.show_status or cfg.ui.show_help then
    table.insert(lines, rule)
    add_mark(#lines - 1, 0, #rule, "SpecioSeparator", 100)

    if cfg.ui.show_status then
      local cur = self:current_node()
      local parts = {}
      if cur then
        table.insert(parts, "Path: " .. (cur.jsonpath or "$"))
        table.insert(
          parts,
          "Pointer: " .. ((cur.pointer and cur.pointer ~= "") and cur.pointer or "/")
        )
        table.insert(parts, "Line " .. text.format_int(cur.source_line or 1))
      end
      table.insert(
        parts,
        string.format(
          "%s / %s visible",
          text.format_int(#self.visible_rows > 0 and (self.cursor_idx + 1) or 0),
          text.format_int(#self.visible_rows)
        )
      )
      if self.search_query then
        table.insert(
          parts,
          string.format(
            "Match %d/%d%s",
            self.current_match_idx or 0,
            self.search_total,
            self.search_truncated and "+" or ""
          )
        )
      end
      local status_line = " " .. table.concat(parts, g.sep)
      table.insert(lines, status_line)
      add_mark(#lines - 1, 0, #status_line, "SpecioStatus", 110)
    end

    if cfg.ui.show_help then
      local hints = {
        { "Space", "Toggle" },
        { "E", "Expand" },
        { "Enter", "Inspect" },
        { "/", "Search" },
        { "y/Y", "Copy/Subtree" },
        { "gp", "Pointer" },
      }
      if vim.tbl_contains(self.session.available_views, "table") then
        table.insert(hints, { "T", "Table" })
      end
      if self.session.format == "jsonl" then
        table.insert(hints, { "[r/]r", "Record" })
      end
      table.insert(hints, { "?", "Help" })

      local hparts = { " " }
      local hline_idx = #lines
      local bpos = 1
      for idx, item in ipairs(hints) do
        if idx > 1 then
          table.insert(hparts, "  ")
          bpos = bpos + 2
        end
        local k = item[1]
        local d = " " .. item[2]
        table.insert(hparts, k)
        add_mark(hline_idx, bpos, bpos + #k, "SpecioHintKey", 110)
        bpos = bpos + #k
        table.insert(hparts, d)
        add_mark(hline_idx, bpos, bpos + #d, "SpecioHintDesc", 110)
        bpos = bpos + #d
      end
      table.insert(lines, table.concat(hparts))
    end
  end

  vim.bo[ws.buf].modifiable = true
  vim.api.nvim_buf_set_lines(ws.buf, 0, -1, false, lines)
  vim.bo[ws.buf].modifiable = false

  vim.api.nvim_buf_clear_namespace(ws.buf, NS, 0, -1)
  for _, m in ipairs(marks) do
    pcall(vim.api.nvim_buf_set_extmark, ws.buf, NS, m.line, m.s, {
      end_col = m.e,
      hl_group = m.hl,
      priority = m.prio,
    })
  end

  if #self.visible_rows > 0 then
    local target_line = math.min(#lines, header_lines + (self.cursor_idx - self.row_offset) + 1)
    if self.session.sync_cursor_in_windows then
      self.session:sync_cursor_in_windows(target_line, 0)
    elseif ws.win and vim.api.nvim_win_is_valid(ws.win) then
      layout.set_cursor_locked(ws.win, target_line, 0, ws.buf)
    end
  end
end

function TreeView:_auto_expand_initial(cb)
  local root = self.session.tree_root
  local depth = math.max(0, config.get().tree.initial_depth or 1)
  if not root or not root.is_container or depth == 0 then
    self:rebuild_visible_rows()
    self:render()
    if cb then
      cb()
    end
    return
  end
  if depth == 1 then
    self:expand_node(root.node_id, function()
      if cb then
        cb()
      end
    end)
  else
    self:expand_recursive_current(depth, function()
      if cb then
        cb()
      end
    end)
  end
end

function TreeView:activate()
  self:bind_keymaps()
  local rev_key = string.format(
    "%d:%d:%s",
    self.session.source_revision or 0,
    self.session.view_revision or 0,
    tostring(self.session.jsonl_record_index or "")
  )
  if self.initialized_rev ~= rev_key then
    self.initialized_rev = rev_key
    self:reset_from_session()
    self:render()
    self:_auto_expand_initial()
  else
    self:rebuild_visible_rows()
    self:render()
  end
end

function TreeView:bind_keymaps()
  local ws = self.session.workspace
  if not ws or not ws.buf or not vim.api.nvim_buf_is_valid(ws.buf) then
    return
  end
  local cfg = config.get()
  if not cfg.keymaps.enabled then
    return
  end

  local buf = ws.buf
  local km = cfg.keymaps
  local function map(lhs, rhs, desc)
    if type(lhs) == "string" and lhs ~= "" then
      vim.keymap.set("n", lhs, rhs, { buffer = buf, silent = true, nowait = true, desc = desc })
    end
  end

  map("j", function() self:move(math.max(1, vim.v.count)) end, "Specio Tree: next node")
  map("<Down>", function() self:move(math.max(1, vim.v.count)) end, "Specio Tree: next node")
  map("k", function() self:move(-math.max(1, vim.v.count)) end, "Specio Tree: previous node")
  map("<Up>", function() self:move(-math.max(1, vim.v.count)) end, "Specio Tree: previous node")
  map("<S-Down>", function() self:scroll_page(1.0) end, "Specio Tree: next page")
  map("<PageDown>", function() self:scroll_page(1.0) end, "Specio Tree: next page")
  map("<S-Up>", function() self:scroll_page(-1.0) end, "Specio Tree: previous page")
  map("<PageUp>", function() self:scroll_page(-1.0) end, "Specio Tree: previous page")
  map("<C-d>", function() self:scroll_page(0.5) end, "Specio Tree: half page down")
  map("<C-u>", function() self:scroll_page(-0.5) end, "Specio Tree: half page up")
  map("gg", function()
    if vim.v.count > 0 then
      self:jump_to_row(vim.v.count - 1)
    else
      self:jump_to_row(0)
    end
  end, "Specio Tree: first node or [count]")
  map("G", function()
    if vim.v.count > 0 then
      self:jump_to_row(vim.v.count - 1)
    else
      self:jump_to_row(#self.visible_rows - 1)
    end
  end, "Specio Tree: last node or [count]")
  map(km.goto_row, function() self:prompt_goto_row() end, "Specio Tree: jump to visible line")

  -- Hierarchy controls
  map("<Space>", function() self:toggle_current() end, "Specio Tree: expand/collapse")
  map("l", function() self:toggle_current() end, "Specio Tree: expand/collapse")
  map("<Right>", function() self:toggle_current() end, "Specio Tree: expand/collapse")
  map("h", function() self:collapse_or_parent() end, "Specio Tree: collapse or parent")
  map("<Left>", function() self:collapse_or_parent() end, "Specio Tree: collapse or parent")
  map("]n", function() self:jump_sibling(1) end, "Specio Tree: next sibling")
  map("[n", function() self:jump_sibling(-1) end, "Specio Tree: previous sibling")
  map("J", function() self:jump_sibling(1) end, "Specio Tree: next sibling")
  map("K", function() self:jump_sibling(-1) end, "Specio Tree: previous sibling")
  map("E", function() self:expand_recursive_current(4) end, "Specio Tree: recursive expand")
  map("C", function() self:collapse_all() end, "Specio Tree: collapse all")

  -- Inspection, Search, Copy, Navigation
  map(km.inspect, function() self:inspect_current() end, "Specio Tree: inspect node")
  map(km.search, function() self:prompt_search() end, "Specio Tree: search keys/values")
  map(km.next_match, function() self:next_match(1) end, "Specio Tree: next match")
  map(km.prev_match, function() self:next_match(-1) end, "Specio Tree: previous match")
  map("<Esc>", function()
    if self.search_query then
      self:clear_search()
      self:render()
    end
  end, "Specio Tree: clear search")
  map("y", function() self:yank_current(false) end, "Specio Tree: copy value")
  map("Y", function() self:yank_current(true) end, "Specio Tree: copy subtree JSON")
  map("gp", function() self:yank_path(false) end, "Specio Tree: copy JSON Pointer")
  map("gP", function() self:yank_path(true) end, "Specio Tree: copy JSONPath")
  map(km.goto_source, function() self:goto_source() end, "Specio Tree: jump to source")
  map("]r", function() self:step_jsonl_record(1) end, "Specio Tree: next JSONL record")
  map("[r", function() self:step_jsonl_record(-1) end, "Specio Tree: previous JSONL record")

  -- View switching & lifecycle
  map("T", function()
    local ok, reason = self.session:switch_view("table")
    if not ok then
      vim.notify("Specio: " .. reason, vim.log.levels.INFO)
    end
  end, "Specio Tree: switch to Table view")
  map(km.raw, function() self.session:switch_view("raw") end, "Specio Tree: raw view")
  map(km.workspaces, function() require("specio.ui.switcher").open() end, "Specio Tree: switch workspace")
  map(km.refresh, function() self.session:refresh() end, "Specio Tree: refresh")
  map(km.help, function() help_ui.open("tree") end, "Specio Tree: help")
  map(km.close, function() self.session:close() end, "Specio Tree: close")
end

return M
