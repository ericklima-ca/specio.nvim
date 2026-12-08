local config = require("specio.config")
local client = require("specio.core.client")
local session = require("specio.session")

local M = {}

---Configure Specio.nvim (optional; sensible defaults apply with zero configuration).
---@param opts table|nil
---@return table active_config
function M.setup(opts)
  return config.setup(opts)
end

---Open a file or buffer in a Specio exploration workspace.
---@param opts table|nil { path?: string, bufnr?: integer, format?: string, view?: string, layout?: string, delimiter?: string, has_header?: boolean }
---@param cb fun(err: table|nil, sess: table|nil)|nil
function M.open(opts, cb)
  session.open(opts or {}, cb)
end

---Refresh the currently focused Specio session (or a specific session).
---@param sess table|nil
---@param cb fun(err: table|nil, snap: table|nil)|nil
function M.refresh(sess, cb)
  local target = sess or session.current()
  if target then
    target:refresh(cb)
  end
end

---Close the currently focused Specio session (or all sessions if `all == true`).
---@param opts table|nil { session?: table, all?: boolean }
function M.close(opts)
  opts = opts or {}
  if opts.all then
    session.close_all()
    return
  end
  local target = opts.session or session.current()
  if target then
    target:close()
  end
end

---Return all active Specio sessions.
---@return table[]
function M.sessions()
  return session.list()
end

---Return the shared MessagePack-RPC client (advanced / internal use).
---@return table
function M.client()
  return client.shared()
end

return M
