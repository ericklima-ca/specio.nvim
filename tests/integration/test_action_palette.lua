local h = require("tests.lua.harness")
local specio = require("specio")
local config = require("specio.config")
local context = require("specio.actions.context")
local registry = require("specio.actions.registry")
local icons = require("specio.ui.icons")

local function open(path, view)
  local session, err
  specio.open({ path = path, view = view }, function(e, s)
    err, session = e, s
  end)
  h.assert.truthy(vim.wait(5000, function() return session or err end, 5), "workspace open timed out")
  h.assert.eq(err, nil)
  return session
end

local function in_editor(opts, fn)
  local cols, height = vim.o.columns, vim.o.lines
  config.setup(opts)
  local ok, err = xpcall(fn, debug.traceback)
  if vim.bo.filetype == "specio_action_query" then
    vim.fn.maparg("<Esc>", "i", false, true).callback()
  end
  vim.cmd.stopinsert()
  specio.close({ all = true })
  config.reset()
  vim.o.columns, vim.o.lines = cols, height
  if not ok then error(err, 0) end
end

local function key(lhs, mode)
  local map = vim.fn.maparg(lhs, mode or "n", false, true)
  h.assert.eq(map.buffer, 1, "expected buffer-local mapping for " .. lhs)
  map.callback()
end

local function actions()
  local result = {}
  for _, action in ipairs(registry.list(context.current())) do result[action.id] = true end
  return result
end

local function results_buffer()
  for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    local buf = vim.api.nvim_win_get_buf(win)
    if vim.bo[buf].filetype == "specio_actions" then return buf end
  end
end

local function results()
  local buf = results_buffer()
  h.assert.truthy(buf)
  return table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
end

local function query(value)
  local buf = vim.api.nvim_get_current_buf()
  h.assert.eq(vim.bo[buf].filetype, "specio_action_query")
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, { value })
  vim.api.nvim_exec_autocmds("TextChangedI", { buffer = buf })
  return results()
end

h.describe("Unified Specio actions", function()
  h.it("uses local customized keys, searches aliases, and dispatches into the originating view", function()
    in_editor({ keymaps = { help = "g?", sort = "gs", raw = "gR", table = "gT" } }, function()
      local sess = open("tests/fixtures/inventory.csv")
      local origin = vim.api.nvim_get_current_win()
      h.assert.eq(vim.fn.maparg("?", "n"), "")
      key("g?")
      h.assert.matches(query("order by"), "Sort columns%s+gs")
      h.assert.falsy(results():find("Filter data", 1, true))

      h.assert.matches(query("open raw"), "Open Raw view%s+gR")
      key("<CR>", "i")
      h.assert.truthy(vim.wait(1000, function() return sess.active_view == "raw" end, 5))
      h.assert.eq(vim.api.nvim_get_current_win(), origin)
      h.assert.eq(results_buffer(), nil)
      key("gT")
      h.assert.eq(sess.active_view, "table")

      key("g?")
      h.assert.matches(query("no such action"), "No matching actions")
      key("<CR>", "i")
      h.assert.eq(vim.bo.filetype, "specio_action_query")
      query("shortcuts")
      key("<CR>", "i")
      h.assert.truthy(vim.wait(1000, function() return vim.bo.filetype == "specio_keyboard_reference" end, 5))
      local reference = table.concat(vim.api.nvim_buf_get_lines(0, 0, -1, false), "\n")
      h.assert.matches(reference, "gs%s+Sort columns")
      key("q")
      h.assert.eq(vim.api.nvim_get_current_win(), origin)
    end)
  end)

  h.it("offers compatible actions across all views and works from a narrow inspector", function()
    in_editor({ ui = { icon_style = "ascii" } }, function()
      vim.o.columns, vim.o.lines = 34, 14
      local tree = open("examples/api_response.json")
      h.assert.truthy(actions().copy_pointer)
      h.assert.falsy(actions().filter)
      key("?")
      h.assert.matches(query("json pointer"), "Copy JSON Pointer")
      key("<Esc>", "i")

      tree.views.tree:inspect_current()
      h.assert.truthy(vim.wait(2000, function() return tree.inspector ~= nil end, 5))
      h.assert.eq(context.current().view, "inspector")
      local inspector = vim.api.nvim_get_current_win()
      key("?")
      local found = query("copy jsonpath")
      h.assert.matches(found, "Copy JSONPath")
      for _, line in ipairs(vim.split(found, "\n", { plain = true })) do
        h.assert.truthy(vim.fn.strdisplaywidth(line) <= vim.o.columns - 4)
      end
      key("<CR>", "i")
      h.assert.truthy(vim.wait(1000, function() return vim.fn.getreg('"') == "$" end, 5))
      h.assert.eq(vim.api.nvim_get_current_win(), inspector)
      key("q")

      local event = open("examples/application.log")
      h.assert.truthy(actions().next_error)
      h.assert.falsy(actions().sort)
      key("?")
      h.assert.matches(query("tail"), "Start live follow")
      key("<Esc>", "i")
      h.assert.truthy(event:switch_view("raw"))
      h.assert.truthy(actions()["view.events"])
      h.assert.falsy(actions().follow)
      key("?")
      h.assert.matches(query("event stream"), "Open Event Stream view")
      key("<Esc>", "i")

      vim.cmd("runtime plugin/specio.lua")
      local workbook = open("examples/financial_report.xlsx")
      h.assert.truthy(actions().freeze)
      h.assert.truthy(actions().dataset)
      h.assert.falsy(actions().sort)
      key("?")
      h.assert.matches(query("autofit"), "Autofit column")
      key("<Esc>", "i")
      vim.cmd("Specio gridlines off")
      h.assert.eq(workbook.views.workbook.gridlines_override, false)
      vim.cmd("Specio presentation semantic")
      h.assert.eq(workbook.views.workbook:presentation(), "semantic")
      h.assert.falsy(actions().freeze)
      h.assert.falsy(actions().toggle_hidden)
      key("zh")
      h.assert.eq(workbook.views.workbook.reveal_hidden_override, nil)
    end)
  end)

  h.it("works globally without local mappings and only closes all through the explicit command", function()
    in_editor({ keymaps = { enabled = false } }, function()
      vim.cmd("runtime plugin/specio.lua")
      local sess = open("tests/fixtures/inventory.csv")
      h.assert.eq(vim.fn.maparg("?", "n"), "")
      vim.cmd("Specio actions")
      h.assert.matches(query("order by"), "Sort columns")
      h.assert.falsy(results():find("Sort columns%s+s"))
      key("<Esc>", "i")

      vim.api.nvim_win_set_buf(0, vim.api.nvim_create_buf(true, false))
      vim.cmd("Specio close")
      h.assert.falsy(sess.closed)
      vim.cmd("Specio actions")
      h.assert.matches(results(), "Open file")
      h.assert.falsy(results():find("Close workspace", 1, true))
      key("<Esc>", "i")
      vim.cmd("Specio close all")
      h.assert.truthy(sess.closed)
    end)
  end)

  h.it("fits palette redraws to the visible window without rendering or paging a 50,000-row table", function()
    in_editor({ ui = { icon_style = "nerd" } }, function()
      local path = "examples/transactions_50k.csv"
      if vim.fn.filereadable(path) == 0 then dofile("scripts/generate_large_example.lua") end
      local sess = open(path)
      local tv = sess.views.table
      h.assert.eq(tv:total_row_count(), 50000)
      h.assert.truthy(vim.wait(5000, function() return tv.pages:is_idle() end, 5))
      local tick = vim.api.nvim_buf_get_changedtick(sess.buf)
      local row = tv.cursor_row
      key("?")
      h.assert.truthy(vim.fn.strdisplaywidth(icons.get("actions")) > 0)
      local output = results_buffer()
      for _, term in ipairs({ "where", "order by", "workspaces", "clipboard", "autofit" }) do
        query(term)
        key("<Down>", "i")
      end
      local output_win = vim.fn.bufwinid(output)
      h.assert.eq(vim.api.nvim_buf_line_count(output), vim.api.nvim_win_get_height(output_win))
      key("<Esc>", "i")
      h.assert.eq(vim.api.nvim_buf_get_changedtick(sess.buf), tick)
      h.assert.eq(tv.cursor_row, row)
      h.assert.truthy(tv.pages:is_idle())
    end)
  end)
end)
