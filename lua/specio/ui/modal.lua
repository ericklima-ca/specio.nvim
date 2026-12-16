local config = require("specio.config")
local frame = require("specio.ui.frame")
local icons = require("specio.ui.icons")
local text = require("specio.utils.text")

local M = {}
local api = vim.api
local NS = api.nvim_create_namespace("specio_modal")
local active

local function single_line(value)
  return (value:gsub("%c", " "))
end

local function matches(haystack, words)
  for _, word in ipairs(words) do
    if not haystack:find(word, 1, true) then
      return false
    end
  end
  return true
end

local function open(opts, entries, callback)
  if active then active() end
  local win = api.nvim_get_current_win()
  local origin = api.nvim_win_get_buf(win)
  local list = entries ~= nil
  local title_text = opts.title or (opts.prompt or (list and "Select option" or "Enter value")):gsub(":%s*$", "")
  local cfg = config.get().ui
  local g = text.glyphs(cfg.icons)
  require("specio.ui.highlights").setup()

  local rows = 0
  local category
  for _, entry in ipairs(entries or {}) do
    rows = rows + 1
    if entry.category and entry.category ~= category then
      rows = rows + 1
      category = entry.category
    end
  end

  local width, height, details
  local function dimensions()
    width = math.max(1, math.min(opts.width or (list and 74 or 64), vim.o.columns - 4))
    local desired = 3 + (list and math.max(1, rows) or 0) + ((opts.details or opts.hint) and 1 or 0)
    height = math.max(list and 4 or 3, math.min(18, desired, vim.o.lines - vim.o.cmdheight - 3))
    details = (opts.details and height >= 6) or (opts.hint and height >= 4)
    return frame.center(width, height)
  end

  local result = frame.buffer(opts.result_filetype or "specio_modal")
  local result_win = frame.open(result, false, vim.tbl_extend("force", dimensions(), {
    focusable = false,
    mouse = true,
    zindex = 65,
  }))

  local function input_geometry()
    local prompt = (list and icons.get("search") or icons.get("goto"))
    local col = math.min(1 + api.nvim_strwidth(prompt) + 1, width - 1)
    return {
      relative = "win",
      win = result_win,
      width = math.max(1, width - col - 1),
      height = 1,
      row = 1,
      col = col,
    }
  end

  local input = frame.buffer(opts.query_filetype or "specio_modal_query")
  vim.bo[input].undolevels = -1
  api.nvim_buf_set_lines(input, 0, -1, false, { single_line(opts.default or "") })

  local opened, input_win = pcall(frame.open, input, true, vim.tbl_extend("force", input_geometry(), {
    style = "minimal",
    border = "none",
    zindex = 66,
  }))
  if not opened then
    if api.nvim_win_is_valid(result_win) then api.nvim_win_close(result_win, true) end
    error(input_win, 0)
  end
  frame.style(result_win)
  frame.style(input_win, "SpecioActionInput")
  vim.wo[input_win].wrap = false
  vim.wo[result_win].wrap = false

  local group = api.nvim_create_augroup("SpecioModal", { clear = true })
  local closed, last_query = false, nil
  local filtered, row_index, selection, first = {}, {}, 1, 1
  local indicator = icons.get("selection")
  local empty_indicator = string.rep(" ", api.nvim_strwidth(indicator))

  local function close(restore, value, index, action)
    if closed then return end
    closed, active = true, nil
    api.nvim_del_augroup_by_id(group)
    if api.nvim_get_current_win() == input_win then
      vim.cmd.stopinsert()
    end
    for _, float in ipairs({ input_win, result_win }) do
      if api.nvim_win_is_valid(float) then api.nvim_win_close(float, true) end
    end
    if restore and api.nvim_win_is_valid(win) and api.nvim_win_get_buf(win) == origin then
      api.nvim_set_current_win(win)
    end
    vim.schedule(function()
      if api.nvim_get_current_win() ~= win or api.nvim_win_get_buf(win) ~= origin then
        callback(nil)
      else
        (action or callback)(value, index)
      end
    end)
  end
  active = function() close(true) end

  local function render()
    local lines, marks = {}, {}
    row_index = {}
    local function push(value, hl)
      lines[#lines + 1] = text.fit_cell(single_line(value), width, "left", g.ellipsis, false)
      marks[#lines] = { { 0, #lines[#lines], hl } }
    end

    local title = " " .. icons.get(opts.icon or (list and "actions" or "goto")) .. " " .. single_line(title_text)
    local right = opts.badge or (list and string.format("%d/%d", #filtered, #entries) or "")
    if right ~= "" and api.nvim_strwidth(title .. "  " .. right) + 1 <= width then
      push(text.fit_cell(title, width - api.nvim_strwidth(right) - 1, "left", g.ellipsis, false) .. right .. " ", "SpecioTitle")
      marks[1][1][2] = #title
      marks[1][2] = { #lines[1] - #right - 1, #lines[1], "SpecioStatus" }
    else
      push(title, "SpecioTitle")
    end
    push(" " .. icons.get(list and "search" or "goto"), "SpecioActionInput")

    local room = height - (details and 4 or 3)
    local function layout_rows(start)
      local out, previous = {}, nil
      for i = start, #filtered do
        local entry = filtered[i]
        if entry.category and entry.category ~= previous and room >= 2 then
          if #out + 2 > room then break end
          previous = entry.category
          out[#out + 1] = { category = previous }
        end
        out[#out + 1] = { index = i, entry = entry }
        if #out == room then break end
      end
      return out
    end

    if list and #filtered == 0 then
      push("  " .. (opts.empty or "No matching options"), "SpecioStatus")
    elseif list then
      first = math.min(first, selection)
      local visible = layout_rows(first)
      while visible[#visible].index < selection do
        first = first + 1
        visible = layout_rows(first)
      end
      for _, row in ipairs(visible) do
        if row.category then
          push(" " .. row.category:upper(), "SpecioStatus")
        else
          local entry = row.entry
          local chosen = row.index == selection
          local prefix = (chosen and indicator or empty_indicator) .. " "
          local icon = entry.icon and (icons.get(entry.icon) .. " ") or ""
          local label = prefix .. icon .. single_line(entry.label)
          local hint = entry.shortcut and entry.shortcut ~= "" and (" " .. entry.shortcut .. " ") or ""
          local hint_width = api.nvim_strwidth(hint)
          if hint_width + 12 <= width then
            label = text.fit_cell(label, width - hint_width, "left", g.ellipsis, false) .. hint
          end
          push(label, chosen and "SpecioActionSelected" or "SpecioText")
          row_index[#lines] = row.index
          if not chosen and hint ~= "" and vim.endswith(lines[#lines], hint) then
            marks[#lines][2] = { #lines[#lines] - #hint, #lines[#lines], "SpecioHintKey" }
          end
        end
      end
    end

    while #lines < room + 2 do push("", "SpecioSurface") end
    if details then
      local entry = filtered[selection]
      local hint = (entry and entry.description) or opts.hint
      push(hint and (" " .. hint) or "", "SpecioStatus")
    end
    local navigation = icons.unicode(cfg.icons) and "↑↓" or "Up/Down"
    local footer = "Enter " .. (opts.verb or "Confirm") .. "   Esc Cancel"
    if list and width >= 43 then
      footer = navigation .. " Navigate   " .. footer
    elseif opts.completion and width >= 44 then
      footer = "Tab Complete   " .. footer
    end
    if opts.footer and api.nvim_strwidth(opts.footer) + 1 <= width then
      footer = opts.footer
    end
    push(" " .. footer, "SpecioHintDesc")

    vim.bo[result].modifiable = true
    api.nvim_buf_clear_namespace(result, NS, 0, -1)
    api.nvim_buf_set_lines(result, 0, -1, false, lines)
    vim.bo[result].modifiable = false
    for line, spans in ipairs(marks) do
      for i, mark in ipairs(spans) do
        api.nvim_buf_set_extmark(result, NS, line - 1, mark[1], {
          end_col = mark[2],
          hl_group = mark[3],
          priority = 100 + i,
        })
      end
    end
  end

  local function field()
    return table.concat(api.nvim_buf_get_lines(input, 0, -1, false), " ")
  end

  local function update(resized)
    if closed then return end
    local query = field()
    if query == last_query and not resized then return end
    local changed = query ~= last_query
    last_query = query
    if api.nvim_buf_line_count(input) > 1 then
      api.nvim_buf_set_lines(input, 0, -1, false, { query })
      api.nvim_win_set_cursor(input_win, { 1, #query })
    end
    if changed and list then
      filtered, selection, first = {}, 1, 1
      local words = vim.split(query:lower(), "%s+", { trimempty = true })
      for _, entry in ipairs(entries) do
        if matches(entry.search, words) then filtered[#filtered + 1] = entry end
      end
    end
    api.nvim_buf_clear_namespace(input, NS, 0, -1)
    local placeholder = opts.placeholder or (list and ("Search" .. g.ellipsis) or "")
    if query == "" and placeholder ~= "" then
      api.nvim_buf_set_extmark(input, NS, 0, 0, {
        virt_text = { { text.truncate_display(placeholder, input_geometry().width, g.ellipsis), "SpecioStatus" } },
        virt_text_pos = "overlay",
      })
    end
    render()
  end

  local function move(step)
    update()
    if #filtered == 0 then return end
    selection = ((selection - 1 + step) % #filtered) + 1
    render()
  end

  local function submit(action)
    update()
    if not list then
      close(true, field())
      return
    end
    local entry = filtered[selection]
    if entry then close(true, entry.value, entry.index, action) end
  end

  local function click(execute)
    local mouse = vim.fn.getmousepos()
    local cell = vim.fn.screenpos(result_win, 1, 1)
    local in_query = cell.row > 0 and mouse.screenrow == cell.row + 1
    if in_query then
      local geometry = input_geometry()
      local column = mouse.screencol - cell.col - geometry.col
      if column >= 0 and column < geometry.width then
        local left = api.nvim_win_call(input_win, function() return vim.fn.winsaveview().leftcol end)
        local byte = vim.fn.virtcol2col(input_win, 1, left + column + 1)
        api.nvim_win_set_cursor(input_win, { 1, math.max(0, byte - 1) })
      end
      return
    end
    local inside = cell.row > 0 and mouse.screencol >= cell.col and mouse.screencol < cell.col + width
    local index = inside and row_index[mouse.screenrow - cell.row + 1]
    if index then
      selection = index
      if execute then submit() else render() end
    end
  end

  local completion, completed, completion_index
  local function complete(step)
    local value = field()
    if value ~= completed or not completion then
      completion = vim.fn.getcompletion(value, opts.completion)
      completed = value
      completion_index = step == 1 and 0 or 1
    end
    if #completion == 0 then return end
    completion_index = (completion_index + step - 1) % #completion + 1
    completed = completion[completion_index]
    api.nvim_buf_set_lines(input, 0, -1, false, { completed })
    api.nvim_win_set_cursor(input_win, { 1, #completed })
    update()
  end

  local function map(keys, fn)
    for _, key in ipairs(keys) do
      vim.keymap.set({ "n", "i" }, key, fn, { buffer = input, silent = true, nowait = true })
    end
  end
  if list then
    map({ "<Down>", "<C-n>", "<Tab>", "<ScrollWheelDown>" }, function() move(1) end)
    map({ "<Up>", "<C-p>", "<S-Tab>", "<ScrollWheelUp>" }, function() move(-1) end)
    for key, action in pairs(opts.keys or {}) do
      map({ key }, function() submit(action) end)
    end
  elseif opts.completion then
    map({ "<Tab>" }, function() complete(1) end)
    map({ "<S-Tab>" }, function() complete(-1) end)
  end
  map({ "<CR>" }, function() submit() end)
  map({ "<Esc>", "<C-c>" }, function() close(true) end)
  map({ "<LeftMouse>" }, function() click(false) end)
  map({ "<2-LeftMouse>" }, function() click(true) end)

  api.nvim_create_autocmd({ "TextChanged", "TextChangedI", "TextChangedP" }, {
    group = group, buffer = input, callback = function() update() end,
  })
  api.nvim_create_autocmd("WinLeave", {
    group = group,
    buffer = input,
    callback = function()
      vim.schedule(function()
        if api.nvim_get_current_win() ~= input_win then close(false) end
      end)
    end,
  })
  api.nvim_create_autocmd("WinClosed", {
    group = group,
    pattern = { tostring(input_win), tostring(result_win), tostring(win) },
    callback = function() vim.schedule(function() close(false) end) end,
  })
  api.nvim_create_autocmd("VimResized", {
    group = group,
    callback = function()
      if closed or not api.nvim_win_is_valid(result_win) or not api.nvim_win_is_valid(input_win) then return end
      local geometry = dimensions()
      geometry.border, geometry.style = nil, nil
      api.nvim_win_set_config(result_win, geometry)
      api.nvim_win_set_config(input_win, input_geometry())
      update(true)
    end,
  })
  update()
  vim.cmd.startinsert({ bang = true })
end

function M.select(items, opts, callback)
  local entries = {}
  for i, item in ipairs(items) do
    local entry = opts.format_entry and opts.format_entry(item) or {}
    entry.label = entry.label or (opts.format_item and opts.format_item(item) or tostring(item))
    entry.search = (entry.label .. " " .. (entry.search or "")):lower()
    entry.value, entry.index = item, i
    entries[i] = entry
  end
  open(opts, entries, callback)
end

function M.input(opts, callback)
  open(opts, nil, callback)
end

return M
