local M = {}

function M.for_view(session, view, controller)
  return { session = session, view = view, controller = controller, buf = session.workspace.buf }
end

function M.current()
  local sessions = require("specio.session")
  local win = vim.api.nvim_get_current_win()
  local buf = vim.api.nvim_win_get_buf(win)
  local session = sessions.find_by_buf(buf)
  local ctx
  if session then
    ctx = M.for_view(session, session.active_view, session.views[session.active_view])
  else
    ctx = { buf = buf }
    for _, item in ipairs(sessions.list()) do
      if item.inspector and item.inspector.buf == buf and item.inspector.win == win then
        ctx = { session = item, view = "inspector", panel = item.inspector, buf = buf }
        break
      end
    end
  end
  ctx.win = win
  return ctx
end

return M
