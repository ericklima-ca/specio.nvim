local context = require("specio.actions.context")
local registry = require("specio.actions.registry")
local modal = require("specio.ui.modal")
local icons = require("specio.ui.icons")
local config = require("specio.config")

local M = {}

function M.open(ctx)
  ctx = ctx or context.current()
  ctx.win = ctx.win or vim.api.nvim_get_current_win()
  local ellipsis = icons.glyphs(config.get().ui.icons).ellipsis
  modal.select(registry.list(ctx), {
    title = "Specio Actions",
    icon = "actions",
    badge = registry.view_label(ctx.view):upper(),
    placeholder = "Search actions" .. ellipsis,
    verb = "Execute",
    empty = "No matching actions",
    details = true,
    query_filetype = "specio_action_query",
    result_filetype = "specio_actions",
    format_entry = function(action)
      local keywords = { action.id, action.description or "" }
      vim.list_extend(keywords, action.aliases or {})
      vim.list_extend(keywords, action.keywords or {})
      return {
        label = registry.label(action, ctx),
        shortcut = registry.shortcut(action, ctx),
        description = action.description,
        icon = action.icon,
        category = action.category,
        search = table.concat(keywords, " "),
      }
    end,
  }, function(action)
    if not action then return end
    local current = context.current()
    if current.win == ctx.win and current.session == ctx.session and current.view == ctx.view then
      registry.run(action, current)
    end
  end)
end

return M
