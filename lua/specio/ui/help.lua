local config = require("specio.config")
local text = require("specio.utils.text")

local M = {}

local NS = vim.api.nvim_create_namespace("specio_help")

---@param view_name string
function M.open(view_name)
  local cfg = config.get()
  local km = cfg.keymaps
  local g = text.glyphs(cfg.ui.icons)

  local rows
  if view_name == "raw" then
    rows = {
      { "j / k", "Move down / up (supports [count])" },
      { "Shift+Up / Down", "Jump previous / next page (or PageUp / PageDown)" },
      { "Ctrl-d / Ctrl-u", "Scroll half page down / up" },
      { "gg / G / [n]G", "First / last line or jump to line [n]" },
      { km.goto_row, "Prompt to jump to line number" },
      { "T", "Switch back to primary data view" },
      { km.workspaces, "Switch Specio workspace" },
      { km.refresh, "Refresh source" },
      { km.close, "Close workspace" },
      { km.help, "Toggle this help" },
    }
  elseif view_name == "events" then
    rows = {
      { "j / k", "Move down / up (scrolling up pauses live follow)" },
      { "Shift+Up / Down", "Jump previous / next page (or PageUp / PageDown)" },
      { "Ctrl-d / Ctrl-u", "Scroll half page down / up" },
      { "gg / G / [n]G", "First / last event (G resumes live follow if paused)" },
      { km.goto_row, "Prompt to jump to event number" },
      { "Space", "Toggle live follow / pause / resume" },
      { km.filter .. " / " .. km.clear_filters, "Filter by severity or text/regex / clear filters" },
      { "]e / [e", "Jump to next / previous ERROR or FATAL event" },
      { "]w / [w", "Jump to next / previous WARN event" },
      { km.inspect, "Inspect full event (stack trace & structured fields)" },
      { km.search, "Search events (prefix re: regex, cs: case-sensitive)" },
      { km.next_match .. " / " .. km.prev_match, "Jump to next / previous search match" },
      { km.yank, "Copy raw event text" },
      { km.goto_source, "Jump to original source file & line" },
      { "T / " .. km.raw, "Switch to Table view (JSONL) / Raw view" },
      { km.workspaces, "Switch Specio workspace" },
      { km.refresh .. " / " .. km.close, "Refresh log / close workspace" },
    }
  elseif view_name == "workbook" then
    rows = {
      { "h / j / k / l", "Navigate cells (supports [count])" },
      { "Shift+Up / Down", "Jump previous / next page of rows (or PageUp / PageDown)" },
      { "Shift+Left / Right", "Jump previous / next screen of columns" },
      { "gg / G / [n]G", "First / last row or jump to Excel row [n]" },
      { km.goto_row, "Jump to Excel cell (e.g. D5) or row number" },
      { "0 / $", "Jump to first / last column in used range" },
      { "]s / [s / w", "Next worksheet / previous worksheet / sheet picker" },
      { km.inspect, "Inspect cell (formula, stored cached value, metadata)" },
      { "d", "Project range into Dataset Mode (Table filter/sort)" },
      { km.search, "Search values & formulas (re:, cs:, nofx:)" },
      { km.next_match .. " / " .. km.prev_match, "Jump to next / previous match" },
      { km.select .. " / Esc", "Toggle rectangular range selection / clear" },
      { km.yank .. " / " .. km.export, "Copy cell or range / export (CSV, TSV, JSON)" },
      { km.resize_wider .. " / " .. km.resize_narrower, "Widen / narrow active column" },
      { km.autofit .. " / " .. km.autofit_all, "Fit active / visible columns to loaded text" },
      { km.freeze .. " / " .. km.unfreeze, "Freeze rows and columns before the cursor / unfreeze" },
      { km.toggle_hidden .. " / " .. km.toggle_wrap, "Show or hide hidden cells / toggle wrapping" },
      { km.workspaces, "Switch Specio workspace" },
      { km.refresh .. " / " .. km.close, "Refresh workbook / close workspace" },
    }
  elseif view_name == "tree" then
    rows = {
      { "j / k", "Move down / up (supports [count])" },
      { "Shift+Up / Down", "Jump previous / next page (or PageUp / PageDown)" },
      { "gg / G / [n]G", "First / last visible node or jump to line [n]" },
      { km.goto_row, "Prompt to jump to visible node line" },
      { "Space / l / Right", "Expand or collapse container node" },
      { "h / Left", "Collapse node or jump to parent node" },
      { "]n / [n (J / K)", "Jump to next / previous sibling node" },
      { "E / C", "Recursive expand (bounded) / collapse all" },
      { km.inspect, "Inspect node (full value, subtree, Pointer, Path)" },
      { km.search, "Search keys/values (key:, val:, re:, cs:)" },
      { km.next_match .. " / " .. km.prev_match, "Jump to next / previous match (auto-expands)" },
      { "y / Y", "Copy scalar value / copy complete JSON subtree" },
      { "gp / gP", "Copy JSON Pointer / copy JSONPath" },
      { km.goto_source, "Jump to original source file & line" },
      { "]r / [r", "Next / previous record (JSONL files)" },
      { "T / " .. km.raw, "Switch to Table view (if eligible) / Raw view" },
      { km.workspaces, "Switch Specio workspace" },
      { km.refresh .. " / " .. km.close, "Refresh source / close workspace" },
    }
  else
    rows = {
      { "h / j / k / l", "Navigate cells (supports [count])" },
      { "Shift+Up / Down", "Jump previous / next page of rows" },
      { "Shift+Left / Right", "Jump previous / next screen of columns" },
      { "gg / G / [n]G", "First / last row or jump to row [n]" },
      { km.goto_row, "Prompt to jump to row number" },
      { "0 / $", "Jump to first / last visible column" },
      { "Ctrl-d / Ctrl-u", "Scroll half page down / up" },
      { km.inspect, "Inspect selected cell (full value + metadata)" },
      { km.search, "Search (prefix re: regex, cs: case, col: column)" },
      { km.next_match .. " / " .. km.prev_match, "Jump to next / previous search match" },
      { km.filter .. " / " .. km.clear_filters, "Open filter builder / clear all filters" },
      { km.sort .. " / " .. km.clear_sort, "Open sort options / reset sort order" },
      { km.select .. " / Esc", "Toggle range selection / clear selection" },
      { km.yank .. " / " .. km.export, "Copy selection / export (CSV, TSV, JSON)" },
      { km.columns, "Column visibility and reordering" },
      { km.resize_wider .. " / " .. km.resize_narrower, "Widen / narrow current column" },
      { km.autofit .. " / " .. km.autofit_all, "Fit current / on-screen columns to loaded text" },
      { km.goto_source, "Jump to original source file & line" },
      { "T / " .. km.raw, "Switch to Tree view (JSON/JSONL) / Raw view" },
      { km.workspaces, "Switch Specio workspace" },
      { km.refresh .. " / " .. km.close, "Refresh source / close workspace" },
    }
  end

  local width = 68
  local lines = {
    " Specio Keymaps (" .. view_name:upper() .. ")",
    " " .. text.rule(g.rule, width - 2),
  }
  for _, item in ipairs(rows) do
    table.insert(lines, string.format(" %-20s %s", item[1], item[2]))
  end
  table.insert(lines, " " .. text.rule(g.rule, width - 2))
  table.insert(lines, " Press q or Esc to close")

  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].swapfile = false
  vim.bo[buf].buflisted = false
  vim.bo[buf].syntax = ""
  vim.b[buf].minihipatterns_disable = true
  vim.b[buf].snacks_statuscolumn = false
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false

  vim.api.nvim_buf_set_extmark(buf, NS, 0, 0, { end_col = #lines[1], hl_group = "SpecioTitle" })
  vim.api.nvim_buf_set_extmark(buf, NS, 1, 0, { end_col = #lines[2], hl_group = "SpecioSeparator" })
  for i = 3, #lines - 2 do
    vim.api.nvim_buf_set_extmark(buf, NS, i - 1, 1, { end_col = 21, hl_group = "SpecioHintKey" })
    vim.api.nvim_buf_set_extmark(buf, NS, i - 1, 21, { end_col = #lines[i], hl_group = "SpecioHintDesc" })
  end
  vim.api.nvim_buf_set_extmark(buf, NS, #lines - 2, 0, { end_col = #lines[#lines - 1], hl_group = "SpecioSeparator" })
  vim.api.nvim_buf_set_extmark(buf, NS, #lines - 1, 0, { end_col = #lines[#lines], hl_group = "SpecioStatus" })

  local height = math.min(#lines, math.max(8, vim.o.lines - 4))
  local row = math.max(1, math.floor((vim.o.lines - height) / 2) - 1)
  local col = math.max(1, math.floor((vim.o.columns - width) / 2))

  local win = vim.api.nvim_open_win(buf, true, {
    relative = "editor",
    width = width,
    height = height,
    row = row,
    col = col,
    style = "minimal",
    border = cfg.ui.border,
  })

  local function close()
    if vim.api.nvim_win_is_valid(win) then
      pcall(vim.api.nvim_win_close, win, true)
    end
  end

  local opts = { buffer = buf, silent = true, nowait = true }
  vim.keymap.set("n", "q", close, opts)
  vim.keymap.set("n", "<Esc>", close, opts)
  vim.keymap.set("n", "?", close, opts)
end

return M
