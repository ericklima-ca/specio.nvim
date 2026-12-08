if vim.g.loaded_specio == 1 then
  return
end
vim.g.loaded_specio = 1

if vim.fn.has("nvim-0.11") ~= 1 then
  vim.notify("specio.nvim requires Neovim 0.11 or newer", vim.log.levels.ERROR)
  return
end

vim.api.nvim_create_user_command("Specio", function(cmd_opts)
  require("specio.commands").execute(cmd_opts)
end, {
  nargs = "*",
  complete = function(arg_lead, cmd_line, cursor_pos)
    return require("specio.commands").complete(arg_lead, cmd_line, cursor_pos)
  end,
  desc = "Specio data exploration and visualization workspace",
})
