local M = {}

function M.buffer(filetype)
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "wipe"
  vim.b[buf].completion = false
  vim.b[buf].minihipatterns_disable = true
  vim.b[buf].snacks_statuscolumn = false
  vim.bo[buf].filetype = filetype
  return buf
end

function M.center(width, height)
  local cfg = require("specio.config").get().ui
  return {
    relative = "editor",
    style = "minimal",
    border = cfg.border,
    width = width,
    height = height,
    row = math.max(0, math.floor((vim.o.lines - vim.o.cmdheight - height - 2) / 2)),
    col = math.max(0, math.floor((vim.o.columns - width - 2) / 2)),
  }
end

function M.open(buf, enter, opts)
  local ok, win = pcall(vim.api.nvim_open_win, buf, enter, opts)
  if not ok then
    if vim.api.nvim_buf_is_valid(buf) then
      vim.api.nvim_buf_delete(buf, { force = true })
    end
    error(win, 0)
  end
  return win
end

function M.style(win, highlight)
  local surface = highlight or "SpecioSurface"
  vim.wo[win].winhighlight = "Normal:" .. surface .. ",NormalFloat:" .. surface .. ",FloatBorder:SpecioFloatBorder"
end

return M
