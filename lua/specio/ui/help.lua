local config = require("specio.config")
local frame = require("specio.ui.frame")
local registry = require("specio.actions.registry")
local text = require("specio.utils.text")

local M = {}
local NS = vim.api.nvim_create_namespace("specio_help")

function M.open(ctx)
  ctx = ctx or require("specio.actions.context").current()
  local cfg = config.get()
  local g = text.glyphs(cfg.ui.icons)
  local width = math.max(1, math.min(76, vim.o.columns - 4))
  local key_width = math.max(1, math.min(22, math.floor(width * 0.35)))
  local lines, marks = {}, {}
  local function line(value, hl)
    local value_fit = text.truncate_display(value, width, g.ellipsis)
    lines[#lines + 1] = value_fit
    marks[#lines] = { { 0, #value_fit, hl } }
  end
  local function row(key, label)
    local prefix = text.fit_cell(" " .. key, key_width, "left", g.ellipsis, false)
    local desc = text.truncate_display(" " .. label, width - key_width, g.ellipsis)
    lines[#lines + 1] = prefix .. desc
    marks[#lines] = { { 0, #prefix, "SpecioHintKey" }, { #prefix, #prefix + #desc, "SpecioHintDesc" } }
  end

  line(" Specio Keyboard Reference" .. g.sep .. registry.view_label(ctx.view), "SpecioTitle")
  if cfg.keymaps.enabled and ctx.view and ctx.view ~= "inspector" then
    line(" Navigation", "SpecioHeader")
    local grid = ctx.view == "table" or ctx.view == "workbook"
    row(grid and "h / j / k / l" or "j / k", grid and "Move between cells" or "Move down or up")
    row("gg / G / [n]G", "First / last item or jump to item [n]")
    row("Shift+Up / Down", "Previous / next page")
    if grid then
      row("Shift+Left / Right", "Previous / next screen of columns")
      row("0 / $", "First / last column")
    end
  end

  local category
  for _, action in ipairs(registry.list(ctx, true)) do
    local shortcut = registry.shortcut(action, ctx, true)
    if shortcut ~= "" then
      if action.category ~= category then
        category = action.category
        line(" " .. category, "SpecioHeader")
      end
      row(shortcut, registry.label(action, ctx))
    end
  end
  line(" Esc or q closes this reference", "SpecioStatus")

  local buf = frame.buffer("specio_keyboard_reference")
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
  for i, spans in ipairs(marks) do
    for _, m in ipairs(spans) do
      vim.api.nvim_buf_set_extmark(buf, NS, i - 1, m[1], { end_col = m[2], hl_group = m[3] })
    end
  end

  local height = math.max(1, math.min(#lines, vim.o.lines - vim.o.cmdheight - 4))
  local win = frame.open(buf, true, frame.center(width, height))
  frame.style(win)
  for _, key in ipairs({ "q", "<Esc>" }) do
    vim.keymap.set("n", key, function() vim.api.nvim_win_close(win, true) end, { buffer = buf, silent = true })
  end
end

return M
