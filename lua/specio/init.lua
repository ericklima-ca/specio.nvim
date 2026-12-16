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

---Open a file or buffer in a Specio exploration workspace (reusing an existing workspace by default).
---@param opts table|nil { path?: string, bufnr?: integer, format?: string, view?: string, layout?: string, delimiter?: string, has_header?: boolean, reuse?: boolean }
---@param cb fun(err: table|nil, sess: table|nil)|nil
function M.open(opts, cb)
  session.open(opts or {}, cb)
end

---Open the action palette for the current buffer.
function M.actions()
  require("specio.ui.palette").open()
end

---Open the Specio workspace switcher.
---@param opts table|nil { query?: string, layout?: string }
function M.switch(opts)
  require("specio.ui.switcher").open(opts)
end

---Focus an existing Specio workspace (revealing its buffer if currently hidden).
---@param sess table
---@param opts table|nil { layout?: string, prefer_current?: boolean, force_layout?: boolean }
---@return boolean
function M.focus(sess, opts)
  if sess and sess.focus then
    return sess:focus(opts)
  end
  return false
end

---Return the Specio workspace associated with the current buffer, or nil.
---@return table|nil
function M.current()
  return session.current()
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

---Return all active Specio sessions ordered by most recently accessed.
---@return table[]
function M.sessions()
  return session.list()
end

---Return all active Specio workspaces (alias for `sessions()`).
---@return table[]
function M.workspaces()
  return session.list()
end

---Return the shared MessagePack-RPC client (advanced / internal use).
---@return table
function M.client()
  return client.shared()
end

---Download, SHA-256 verify, and install the prebuilt `specio-core` binary from GitHub Releases.
---@param opts table|nil { version?: string, repo?: string, force?: boolean, sync?: boolean, silent?: boolean }
---@param cb fun(err: table|nil, result: table|nil)|nil
---@return table|nil, table|nil
function M.install(opts, cb)
  return require("specio.core.installer").install(opts, cb)
end

---Update the installed `specio-core` binary to the latest (or specified) GitHub Release.
---@param opts table|nil { version?: string, repo?: string, force?: boolean, sync?: boolean, silent?: boolean }
---@param cb fun(err: table|nil, result: table|nil)|nil
---@return table|nil, table|nil
function M.update(opts, cb)
  return require("specio.core.installer").update(opts, cb)
end

return M
