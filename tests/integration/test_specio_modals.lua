local h = require("tests.lua.harness")
local config = require("specio.config")
local specio = require("specio")
local modal = require("specio.ui.modal")

local function key(lhs)
  local mapping = vim.fn.maparg(lhs, "i", false, true)
  h.assert.eq(mapping.buffer, 1, "expected a native modal mapping for " .. lhs)
  mapping.callback()
end

local function body()
  h.assert.eq(vim.bo.filetype, "specio_modal_query")
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    local buf = vim.api.nvim_win_get_buf(win)
    if vim.bo[buf].filetype == "specio_modal" then
      return table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
    end
  end
  error("missing Specio modal result window")
end

local function dialog(title)
  local ready = vim.wait(1500, function()
    return vim.bo.filetype == "specio_modal_query" and body():find(title, 1, true)
  end, 5)
  h.assert.truthy(ready, "expected dialog " .. title)
end

local function fill(value)
  vim.api.nvim_buf_set_lines(0, 0, -1, false, { value })
end

local function with_specio(fn)
  config.reset()
  local select, input = vim.ui.select, vim.ui.input
  vim.ui.select = function() error("Specio reached the global select provider") end
  vim.ui.input = function() error("Specio reached the global input provider") end
  local ok, err = xpcall(fn, debug.traceback)
  if vim.bo.filetype == "specio_modal_query" then key("<Esc>") end
  vim.cmd.stopinsert()
  specio.close({ all = true })
  vim.ui.select, vim.ui.input = select, input
  config.reset()
  if not ok then error(err, 0) end
end

h.describe("Specio-owned modal workflows", function()
  h.it("releases both scratch buffers when the input float fails to open", function()
    with_specio(function()
      local open_win = vim.api.nvim_open_win
      local buffers = vim.api.nvim_list_bufs()
      local windows = vim.api.nvim_list_wins()
      vim.api.nvim_open_win = function(buf, enter, opts)
        if enter then error("input float failed") end
        return open_win(buf, enter, opts)
      end
      local ok, err = pcall(modal.input, { title = "Interrupted input" }, function() end)
      vim.api.nvim_open_win = open_win
      h.assert.falsy(ok)
      h.assert.matches(err, "input float failed")
      h.assert.eq(vim.api.nvim_list_bufs(), buffers)
      h.assert.eq(vim.api.nvim_list_wins(), windows)
    end)
  end)

  h.it("runs a multi-stage filter and sort with fzf-style global providers bypassed", function()
    with_specio(function()
      local session, err
      specio.open({ path = "tests/fixtures/inventory.csv" }, function(e, result)
        err, session = e, result
      end)
      h.assert.truthy(vim.wait(5000, function() return session or err end, 5))
      h.assert.eq(err, nil)
      local view = session.views.table
      local origin = vim.api.nvim_get_current_win()

      vim.fn.maparg("s", "n", false, true).callback()
      dialog("Specio Sort")
      h.assert.matches(body(), "Sort SKU ascending")
      h.assert.matches(body(), "Esc Cancel")
      fill("secondary")
      key("<CR>")
      dialog("Choose secondary sort column")
      fill("Price")
      key("<CR>")
      dialog("Sort direction for Price")
      fill("descending")
      key("<CR>")
      h.assert.truthy(vim.wait(3000, function()
        return session.active_sort[1] and session.active_sort[1].direction == "desc"
      end, 5))
      h.assert.eq(session.active_sort[1].column, 4)
      h.assert.eq(vim.api.nvim_get_current_win(), origin)

      vim.fn.maparg("f", "n", false, true).callback()
      dialog("Specio Filters")
      key("<CR>")
      dialog("Choose filter column")
      fill("Category")
      key("<CR>")
      dialog("Operator for 'Category'")
      fill("equals (=)")
      key("<CR>")
      dialog("Value (Category eq)")
      fill("Electronics")
      key("<CR>")
      h.assert.truthy(vim.wait(3000, function()
        return (session.active_filters.filters or {})[1] ~= nil
      end, 5))
      h.assert.eq(session.active_filters.filters[1].value, "Electronics")
    end)
  end)

  h.it("preserves a default, completes file paths containing spaces and distinguishes cancel from empty input", function()
    with_specio(function()
      local parent = vim.fn.tempname() .. " local files"
      vim.fn.mkdir(parent, "p")
      local path = parent .. "/sample file.csv"
      vim.fn.writefile({ "id,value", "1,a" }, path)
      local ok, err = xpcall(function()
        local answer, calls = nil, 0
        local function capture(value)
          answer = value
          calls = calls + 1
        end
        modal.input({ title = "Choose file", completion = "file", default = parent .. "/sam" }, capture)
        h.assert.eq(vim.api.nvim_get_current_line(), parent .. "/sam")
        key("<Tab>")
        h.assert.eq(vim.api.nvim_get_current_line(), path)
        key("<CR>")
        h.assert.truthy(vim.wait(1000, function() return calls == 1 end, 5))
        h.assert.eq(answer, path)
        modal.input({ title = "Optional text" }, capture)
        key("<CR>")
        h.assert.truthy(vim.wait(1000, function() return calls == 2 end, 5))
        h.assert.eq(answer, "")
        modal.input({ title = "Optional text", default = "unchanged" }, capture)
        key("<Esc>")
        h.assert.truthy(vim.wait(1000, function() return calls == 3 end, 5))
        h.assert.eq(answer, nil)
      end, debug.traceback)
      vim.fn.delete(parent, "rf")
      if not ok then error(err, 0) end
    end)
  end)
end)
