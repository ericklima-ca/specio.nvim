local modal = require("specio.ui.modal")

local M = {}

M.FILTER_OPERATORS = {
  { id = "eq", label = "Equals (=)", needs_value = true },
  { id = "neq", label = "Not equals (!=)", needs_value = true },
  { id = "contains", label = "Contains", needs_value = true },
  { id = "not_contains", label = "Does not contain", needs_value = true },
  { id = "starts_with", label = "Starts with", needs_value = true },
  { id = "ends_with", label = "Ends with", needs_value = true },
  { id = "gt", label = "Greater than (>)", needs_value = true },
  { id = "gte", label = "Greater than or equal (>=)", needs_value = true },
  { id = "lt", label = "Less than (<)", needs_value = true },
  { id = "lte", label = "Less than or equal (<=)", needs_value = true },
  { id = "is_null", label = "Is null / missing", needs_value = false },
  { id = "is_not_null", label = "Is not null", needs_value = false },
  { id = "regex", label = "Matches regular expression", needs_value = true },
}

---@param table_view table
function M.open_filter_builder(table_view)
  local session = table_view.session
  local meta = session.table_meta
  if not meta or not meta.columns or #meta.columns == 0 then
    vim.notify("Specio: no columns available to filter", vim.log.levels.WARN)
    return
  end

  local active = session.active_filters or { combinator = "and", filters = {} }
  local count = #(active.filters or {})

  local actions = {
    { id = "add", label = "+ Add filter condition" },
  }
  if count > 0 then
    local next_comb = active.combinator == "or" and "AND" or "OR"
    table.insert(actions, {
      id = "toggle_comb",
      label = string.format(
        "Switch combinator (current: %s -> %s)",
        (active.combinator or "and"):upper(),
        next_comb
      ),
    })
    for idx, cond in ipairs(active.filters) do
      local col_name = meta.columns[cond.column + 1] and meta.columns[cond.column + 1].name
        or ("col_" .. (cond.column + 1))
      local val_str = cond.value ~= nil and (" " .. vim.inspect(cond.value)) or ""
      table.insert(actions, {
        id = "remove",
        index = idx,
        label = string.format("Remove filter #%d: %s %s%s", idx, col_name, cond.op, val_str),
      })
    end
    table.insert(actions, { id = "clear", label = "Clear all filters" })
  end

  modal.select(actions, {
    title = "Specio Filters",
    badge = string.format("%d active", count),
    icon = "filter",
    format_item = function(item)
      return item.label
    end,
  }, function(choice)
    if not choice then
      return
    end
    if choice.id == "clear" then
      table_view:set_filters({ combinator = "and", filters = {} })
    elseif choice.id == "toggle_comb" then
      local updated = vim.deepcopy(active)
      updated.combinator = updated.combinator == "or" and "and" or "or"
      table_view:set_filters(updated)
    elseif choice.id == "remove" then
      local updated = vim.deepcopy(active)
      table.remove(updated.filters, choice.index)
      table_view:set_filters(updated)
    elseif choice.id == "add" then
      M._add_filter_step_column(table_view)
    end
  end)
end

function M._add_filter_step_column(table_view)
  local columns = table_view.session.table_meta.columns
  -- Put currently focused column first for rapid keyboard workflow.
  local focused_col = table_view:current_actual_col()
  local ordered = {}
  if focused_col ~= nil and columns[focused_col + 1] then
    table.insert(ordered, columns[focused_col + 1])
  end
  for _, col in ipairs(columns) do
    if col.index ~= focused_col then
      table.insert(ordered, col)
    end
  end

  modal.select(ordered, {
    title = "Choose filter column",
    icon = "filter",
    format_item = function(col)
      return string.format("%s (%s)", col.name, col.inferred_type or "string")
    end,
  }, function(col)
    if not col then
      return
    end
    modal.select(M.FILTER_OPERATORS, {
      prompt = string.format("Operator for '%s':", col.name),
      format_item = function(op)
        return op.label
      end,
    }, function(op)
      if not op then
        return
      end
      local function commit(val)
        local active = vim.deepcopy(table_view.session.active_filters or { combinator = "and", filters = {} })
        active.filters = active.filters or {}
        table.insert(active.filters, {
          column = col.index,
          op = op.id,
          value = val,
          case_sensitive = false,
        })
        table_view:set_filters(active)
      end

      if not op.needs_value then
        commit(nil)
      else
        modal.input({
          prompt = string.format("Value (%s %s): ", col.name, op.id),
        }, function(input)
          if input == nil then
            return
          end
          commit(input)
        end)
      end
    end)
  end)
end

---@param table_view table
function M.open_sort_builder(table_view)
  local session = table_view.session
  local meta = session.table_meta
  if not meta or not meta.columns or #meta.columns == 0 then
    return
  end

  local cur_col = table_view:current_actual_col() or 0
  local cur_schema = meta.columns[cur_col + 1]
  local cur_name = cur_schema and cur_schema.name or ("col_" .. (cur_col + 1))
  local active_sort = session.active_sort or {}

  local items = {
    {
      id = "cur_asc",
      label = string.format("Sort %s ascending", cur_name),
      icon = "sort_asc",
      description = "Order from A to Z or smallest to largest.",
    },
    {
      id = "cur_desc",
      label = string.format("Sort %s descending", cur_name),
      icon = "sort_desc",
      description = "Order from Z to A or largest to smallest.",
    },
    {
      id = "add_col",
      label = "Add secondary sort column",
      icon = "columns",
      description = "Break ties using another column.",
    },
    {
      id = "toggle_nulls",
      label = "Toggle null placement",
      icon = "sort",
      description = "Move null values between the start and end of the sort.",
    },
  }
  if #active_sort > 0 then
    table.insert(items, { id = "clear", label = "Restore source order", icon = "refresh" })
  end

  modal.select(items, {
    title = "Specio Sort",
    icon = "sort",
    badge = #active_sort > 0 and string.format("%d sort keys", #active_sort) or nil,
    details = true,
    format_entry = function(item)
      return { label = item.label, icon = item.icon, description = item.description }
    end,
  }, function(choice)
    if not choice then
      return
    end
    if choice.id == "cur_asc" then
      table_view:set_sort({ { column = cur_col, direction = "asc", nulls = "last" } })
    elseif choice.id == "cur_desc" then
      table_view:set_sort({ { column = cur_col, direction = "desc", nulls = "last" } })
    elseif choice.id == "clear" then
      table_view:set_sort({})
    elseif choice.id == "toggle_nulls" then
      if #active_sort == 0 then
        table_view:set_sort({ { column = cur_col, direction = "asc", nulls = "first" } })
      else
        local updated = vim.deepcopy(active_sort)
        for _, k in ipairs(updated) do
          k.nulls = (k.nulls == "first") and "last" or "first"
        end
        table_view:set_sort(updated)
      end
    elseif choice.id == "add_col" then
      modal.select(meta.columns, {
        title = "Choose secondary sort column",
        icon = "columns",
        format_item = function(col)
          return string.format("%s (%s)", col.name, col.inferred_type or "string")
        end,
      }, function(col)
        if not col then
          return
        end
        modal.select({
          { id = "asc", label = "Ascending" },
          { id = "desc", label = "Descending" },
        }, {
          title = "Sort direction for " .. col.name,
          icon = "sort",
          format_item = function(d)
            return d.label
          end,
        }, function(dir)
          if not dir then
            return
          end
          local updated = vim.deepcopy(active_sort)
          -- Replace existing entry for same column if present
          for i = #updated, 1, -1 do
            if updated[i].column == col.index then
              table.remove(updated, i)
            end
          end
          table.insert(updated, { column = col.index, direction = dir.id, nulls = "last" })
          table_view:set_sort(updated)
        end)
      end)
    end
  end)
end

---@param table_view table
function M.open_column_manager(table_view)
  local meta = table_view.session.table_meta
  if not meta or not meta.columns or #meta.columns == 0 then
    return
  end

  local cur_col = table_view:current_actual_col()
  local cur_name = (cur_col ~= nil and meta.columns[cur_col + 1]) and meta.columns[cur_col + 1].name or ""

  local items = {
    { id = "toggle_vis", label = "Toggle column visibility..." },
    { id = "move_left", label = string.format("Move '%s' left", cur_name) },
    { id = "move_right", label = string.format("Move '%s' right", cur_name) },
    { id = "reset", label = "Reset column order, visibility, and widths" },
  }

  modal.select(items, {
    title = "Specio Columns",
    icon = "columns",
    format_item = function(item)
      return item.label
    end,
  }, function(choice)
    if not choice then
      return
    end
    if choice.id == "move_left" then
      table_view:move_current_column(-1)
    elseif choice.id == "move_right" then
      table_view:move_current_column(1)
    elseif choice.id == "reset" then
      table_view:reset_columns()
    elseif choice.id == "toggle_vis" then
      modal.select(meta.columns, {
        title = "Toggle column visibility",
        icon = "columns",
        format_item = function(col)
          local hidden = table_view.hidden_cols[col.index] == true
          return string.format("[%s] %s", hidden and " " or "x", col.name)
        end,
      }, function(col)
        if col then
          table_view:toggle_column_visibility(col.index)
        end
      end)
    end
  end)
end

---@param table_view table
function M.open_export_builder(table_view)
  local formats = {
    { id = "csv", label = "CSV (.csv)" },
    { id = "tsv", label = "TSV (.tsv)" },
    { id = "json", label = "JSON (.json)" },
  }

  modal.select(formats, {
    title = "Export format",
    icon = "export",
    format_item = function(f)
      return f.label
    end,
  }, function(fmt)
    if not fmt then
      return
    end
    local scopes = {
      { id = "selection", label = table_view.selection and "Selected range" or "Current row" },
      { id = "all_filtered", label = "All visible/filtered rows" },
    }
    modal.select(scopes, {
      title = "Export scope",
      icon = "export",
      format_item = function(s)
        return s.label
      end,
    }, function(scope)
      if not scope then
        return
      end
      modal.select({
        { id = "clipboard", label = "Copy to register / clipboard" },
        { id = "file", label = "Write to a new file..." },
      }, {
        title = "Export destination",
        icon = "export",
        format_item = function(d)
          return d.label
        end,
      }, function(dest)
        if not dest then
          return
        end
        if dest.id == "clipboard" then
          table_view:export_data(fmt.id, scope.id, nil)
        else
          modal.input({ title = "Export file path", icon = "export", completion = "file" }, function(path)
            if path and vim.trim(path) ~= "" then
              table_view:export_data(fmt.id, scope.id, vim.fn.expand(vim.trim(path)))
            end
          end)
        end
      end)
    end)
  end)
end

---@param table_view table
function M.open_search_prompt(table_view)
  modal.input({
    title = "Search values",
    icon = "search",
    hint = "re: regex   cs: case-sensitive   col: current column",
    default = table_view.last_search_input or "",
  }, function(input)
    if input == nil then
      return
    end
    table_view:run_search_input(input)
  end)
end

return M
