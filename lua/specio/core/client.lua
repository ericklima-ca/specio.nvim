local config = require("specio.config")
local lifecycle = require("specio.core.lifecycle")
local protocol = require("specio.core.protocol")

local M = {}

local Client = {}
Client.__index = Client

local MAX_STDERR_LINES = 100

---@param opts table|nil
---@return table
function M.new(opts)
  opts = opts or {}
  local self = setmetatable({
    binary_path_override = opts.binary_path,
    log_level_override = opts.log_level,
    state = "stopped", -- "stopped" | "starting" | "ready" | "stopping"
    handle = nil,
    pid = nil,
    stdin = nil,
    stdout = nil,
    stderr = nil,
    unpacker = nil,
    next_id = 1,
    pending = {}, -- [id] = { cb, timer, method }
    start_waiters = {}, -- list of fn(err, info)
    notification_handlers = {}, -- [method] = list of fn(params)
    exit_handlers = {}, -- list of fn(code, signal)
    stderr_lines = {},
    stderr_partial = "",
    handshake_info = nil,
    binary_path = nil,
    binary_source = nil,
  }, Client)
  return self
end

---@return boolean
function Client:is_ready()
  return self.state == "ready" and self.handle ~= nil and not self.handle:is_closing()
end

---@return string[]
function Client:recent_stderr()
  return vim.deepcopy(self.stderr_lines)
end

---@param method string
---@param handler fun(params: table)
---@return fun() unsubscribe
function Client:on_notification(method, handler)
  self.notification_handlers[method] = self.notification_handlers[method] or {}
  table.insert(self.notification_handlers[method], handler)
  return function()
    local list = self.notification_handlers[method]
    if not list then
      return
    end
    for i = #list, 1, -1 do
      if list[i] == handler then
        table.remove(list, i)
      end
    end
  end
end

---@param handler fun(code: integer, signal: integer)
---@return fun() unsubscribe
function Client:on_exit(handler)
  table.insert(self.exit_handlers, handler)
  return function()
    for i = #self.exit_handlers, 1, -1 do
      if self.exit_handlers[i] == handler then
        table.remove(self.exit_handlers, i)
      end
    end
  end
end

---@param err table
function Client:_fail_all_pending(err)
  local pending = self.pending
  self.pending = {}
  for _, entry in pairs(pending) do
    if entry.timer and not entry.timer:is_closing() then
      entry.timer:stop()
      entry.timer:close()
    end
    vim.schedule(function()
      entry.cb(err, nil)
    end)
  end

  local waiters = self.start_waiters
  self.start_waiters = {}
  for _, cb in ipairs(waiters) do
    vim.schedule(function()
      cb(err, nil)
    end)
  end
end

function Client:_close_handles()
  for _, pipe in ipairs({ self.stdin, self.stdout, self.stderr }) do
    if pipe and not pipe:is_closing() then
      pcall(pipe.read_stop, pipe)
      pipe:close()
    end
  end
  self.stdin = nil
  self.stdout = nil
  self.stderr = nil

  if self.handle and not self.handle:is_closing() then
    self.handle:close()
  end
  self.handle = nil
  self.pid = nil
end

---@param chunk string
function Client:_append_stderr(chunk)
  local combined = self.stderr_partial .. chunk
  local lines = vim.split(combined, "\n", { plain = true })
  self.stderr_partial = table.remove(lines) or ""
  for _, line in ipairs(lines) do
    if line ~= "" then
      table.insert(self.stderr_lines, line)
      if #self.stderr_lines > MAX_STDERR_LINES then
        table.remove(self.stderr_lines, 1)
      end
    end
  end
end

---@param frame any
function Client:_handle_frame(frame)
  if type(frame) ~= "table" then
    return
  end

  local msg_type = frame[1]
  if msg_type == protocol.MSG_RESPONSE then
    local id = frame[2]
    local raw_err = frame[3]
    local raw_res = frame[4]
    local entry = self.pending[id]
    if not entry then
      return
    end
    self.pending[id] = nil
    if entry.timer and not entry.timer:is_closing() then
      entry.timer:stop()
      entry.timer:close()
    end

    local err = nil
    local res = nil
    if not protocol.is_nil(raw_err) then
      err = protocol.normalize_error(raw_err)
    elseif not protocol.is_nil(raw_res) then
      res = raw_res
    end

    vim.schedule(function()
      entry.cb(err, res)
    end)
  elseif msg_type == protocol.MSG_NOTIFICATION then
    local method = frame[2]
    local args = frame[3]
    local params = (type(args) == "table" and not protocol.is_nil(args[1])) and args[1] or {}
    local handlers = self.notification_handlers[method]
    if handlers and #handlers > 0 then
      local snapshot = vim.list_slice(handlers, 1, #handlers)
      vim.schedule(function()
        for _, fn in ipairs(snapshot) do
          pcall(fn, params)
        end
      end)
    end
  end
end

---@param chunk string
function Client:_on_stdout_chunk(chunk)
  if not self.unpacker or chunk == "" then
    return
  end
  local pos = 1
  local len = #chunk
  while pos <= len do
    local ok, val, next_pos = pcall(self.unpacker, chunk, pos)
    if not ok then
      local err = {
        code = "INTERNAL_ERROR",
        message = "Failed to decode backend MessagePack frame: " .. tostring(val),
        retryable = true,
      }
      self:_close_handles()
      self.state = "stopped"
      self:_fail_all_pending(err)
      return
    end
    if val == nil then
      break
    end
    self:_handle_frame(val)
    pos = next_pos
  end
end

---@param method string
---@param params table|nil
---@param cb fun(err: table|nil, result: table|nil)
---@param opts table|nil
---@return integer|nil request_id
function Client:_send_request_raw(method, params, cb, opts)
  opts = opts or {}
  if not self.stdin or self.stdin:is_closing() then
    vim.schedule(function()
      cb({
        code = "INTERNAL_ERROR",
        message = "Backend process is not running",
        retryable = true,
      }, nil)
    end)
    return nil
  end

  local id = self.next_id
  self.next_id = self.next_id + 1

  local encoded = protocol.encode_request(id, method, params)
  local timeout_ms = opts.timeout_ms or config.get().core.request_timeout_ms
  local timer = vim.uv.new_timer()

  self.pending[id] = {
    cb = cb,
    timer = timer,
    method = method,
  }

  timer:start(timeout_ms, 0, function()
    local entry = self.pending[id]
    if not entry then
      return
    end
    self.pending[id] = nil
    if not timer:is_closing() then
      timer:stop()
      timer:close()
    end
    self:notify("operation.cancel", { request_id = id })
    vim.schedule(function()
      entry.cb({
        code = "CANCELLED",
        message = string.format("Request '%s' timed out after %d ms", method, timeout_ms),
        retryable = true,
      }, nil)
    end)
  end)

  self.stdin:write(encoded, function(write_err)
    if write_err then
      local entry = self.pending[id]
      if entry then
        self.pending[id] = nil
        if entry.timer and not entry.timer:is_closing() then
          entry.timer:stop()
          entry.timer:close()
        end
        vim.schedule(function()
          entry.cb({
            code = "INTERNAL_ERROR",
            message = "Failed to write to specio-core stdin: " .. tostring(write_err),
            retryable = true,
          }, nil)
        end)
      end
    end
  end)

  return id
end

---@param cb fun(err: table|nil, handshake: table|nil)
function Client:ensure_started(cb)
  if self:is_ready() then
    vim.schedule(function()
      cb(nil, self.handshake_info)
    end)
    return
  end

  table.insert(self.start_waiters, cb)
  if self.state == "starting" then
    return
  end

  local bin_path, bin_source, searched = lifecycle.resolve_binary(self.binary_path_override)
  if not bin_path then
    if config.get().core.auto_install == true and not self.binary_path_override and not self._auto_install_attempted then
      self._auto_install_attempted = true
      self.state = "starting"
      require("specio.core.installer").install({ skip_client_stop = true }, function(inst_err)
        if inst_err then
          self.state = "stopped"
          self:_fail_all_pending({
            code = "NOT_FOUND",
            message = "specio-core auto-install failed: " .. tostring(inst_err.message or inst_err),
            retryable = true,
          })
          return
        end
        local waiters = self.start_waiters
        self.start_waiters = {}
        self.state = "stopped"
        if #waiters == 0 then
          return
        end
        self:ensure_started(function(start_err, info)
          for _, w in ipairs(waiters) do
            w(start_err, info)
          end
        end)
      end)
      return
    end
    local err = {
      code = "NOT_FOUND",
      message = "specio-core binary not found. Run `:Specio install` to download a prebuilt binary, "
        .. "build from source with `cd core && cargo build --release`, or configure `core.path`. Searched: "
        .. table.concat(searched, ", "),
      retryable = false,
    }
    self.state = "stopped"
    self:_fail_all_pending(err)
    return
  end

  self.state = "starting"
  self.binary_path = bin_path
  self.binary_source = bin_source
  self.stderr_lines = {}
  self.stderr_partial = ""
  self.unpacker = vim.mpack.Unpacker()

  local stdin = vim.uv.new_pipe(false)
  local stdout = vim.uv.new_pipe(false)
  local stderr = vim.uv.new_pipe(false)
  self.stdin = stdin
  self.stdout = stdout
  self.stderr = stderr

  local log_level = self.log_level_override or config.get().core.log_level
  local args = { "--log-level", log_level }

  local handle, pid_or_err = vim.uv.spawn(bin_path, {
    args = args,
    stdio = { stdin, stdout, stderr },
    hide = true,
  }, function(code, signal)
    local was_stopping = self.state == "stopping"
    self:_close_handles()
    self.state = "stopped"
    self.handshake_info = nil

    local err = {
      code = "INTERNAL_ERROR",
      message = string.format(
        "specio-core exited unexpectedly (code=%d, signal=%d)",
        code or -1,
        signal or 0
      ),
      retryable = not was_stopping,
    }
    self:_fail_all_pending(err)

    local handlers = vim.list_slice(self.exit_handlers, 1, #self.exit_handlers)
    vim.schedule(function()
      for _, fn in ipairs(handlers) do
        pcall(fn, code or -1, signal or 0, was_stopping)
      end
    end)
  end)

  if not handle then
    self:_close_handles()
    self.state = "stopped"
    self:_fail_all_pending({
      code = "INTERNAL_ERROR",
      message = "Failed to spawn specio-core: " .. tostring(pid_or_err),
      retryable = false,
    })
    return
  end

  self.handle = handle
  self.pid = pid_or_err

  stdout:read_start(function(read_err, data)
    if read_err then
      self:_append_stderr("stdout read error: " .. tostring(read_err) .. "\n")
      return
    end
    if data then
      self:_on_stdout_chunk(data)
    end
  end)

  stderr:read_start(function(read_err, data)
    if not read_err and data then
      self:_append_stderr(data)
    end
  end)

  self:_send_request_raw("core.handshake", {
    protocol_version = protocol.PROTOCOL_VERSION,
    client_name = protocol.CLIENT_NAME,
    client_version = protocol.CLIENT_VERSION,
  }, function(err, result)
    if err then
      self:stop()
      local waiters = self.start_waiters
      self.start_waiters = {}
      for _, waiter in ipairs(waiters) do
        waiter(err, nil)
      end
      return
    end

    self.state = "ready"
    self.handshake_info = result
    local waiters = self.start_waiters
    self.start_waiters = {}
    for _, waiter in ipairs(waiters) do
      waiter(nil, result)
    end
  end, { timeout_ms = 5000 })
end

---@param method string
---@param params table|nil
---@param cb fun(err: table|nil, result: table|nil)
---@param opts table|nil
---@return integer|nil request_id
function Client:request(method, params, cb, opts)
  if self:is_ready() then
    return self:_send_request_raw(method, params, cb, opts)
  end

  local holder = { id = nil, cancelled = false }
  self:ensure_started(function(start_err)
    if start_err then
      cb(start_err, nil)
      return
    end
    if holder.cancelled then
      cb({ code = "CANCELLED", message = "Operation cancelled before dispatch", retryable = true }, nil)
      return
    end
    holder.id = self:_send_request_raw(method, params, cb, opts)
  end)
  return nil
end

---@param method string
---@param params table|nil
function Client:notify(method, params)
  if not self.stdin or self.stdin:is_closing() then
    return
  end
  local encoded = protocol.encode_notification(method, params)
  pcall(function()
    self.stdin:write(encoded)
  end)
end

---@param request_id integer
function Client:cancel(request_id)
  if type(request_id) == "number" then
    self:notify("operation.cancel", { request_id = request_id })
  end
end

---@param cb fun()|nil
function Client:stop(cb)
  if self.state == "stopped" then
    if cb then
      vim.schedule(cb)
    end
    return
  end

  local handle = self.handle
  local timeout_ms = config.get().core.shutdown_timeout_ms or 2000

  local function finish()
    if cb then
      local fn = cb
      cb = nil
      vim.schedule(fn)
    end
  end

  if self.state == "ready" and self.stdin and not self.stdin:is_closing() then
    self.state = "stopping"
    local kill_timer = vim.uv.new_timer()
    local done = false

    local function cleanup_timer()
      if kill_timer and not kill_timer:is_closing() then
        kill_timer:stop()
        kill_timer:close()
      end
    end

    kill_timer:start(timeout_ms, 0, function()
      if done then
        return
      end
      done = true
      cleanup_timer()
      if handle and not handle:is_closing() then
        pcall(handle.kill, handle, "sigterm")
      end
      self:_close_handles()
      self.state = "stopped"
      finish()
    end)

    self:_send_request_raw("core.shutdown", {}, function()
      if done then
        return
      end
      done = true
      cleanup_timer()
      if self.stdin and not self.stdin:is_closing() then
        pcall(self.stdin.shutdown, self.stdin)
      end
      finish()
    end, { timeout_ms = math.min(timeout_ms, 1500) })
  else
    self.state = "stopping"
    if handle and not handle:is_closing() then
      pcall(handle.kill, handle, "sigterm")
    end
    self:_close_handles()
    self.state = "stopped"
    finish()
  end
end

---Blocking request helper intended ONLY for `:checkhealth` and headless tests.
---@param method string
---@param params table|nil
---@param timeout_ms integer|nil
---@return table|nil result, table|nil err
function Client:request_sync(method, params, timeout_ms)
  timeout_ms = timeout_ms or 5000
  local finished = false
  local out_err = nil
  local out_res = nil

  self:request(method, params, function(err, res)
    out_err = err
    out_res = res
    finished = true
  end, { timeout_ms = timeout_ms })

  local ok = vim.wait(timeout_ms + 200, function()
    return finished
  end, 5)

  if not ok then
    return nil, { code = "CANCELLED", message = "Synchronous wait timed out", retryable = true }
  end
  return out_res, out_err
end

---Blocking stop helper intended for VimLeavePre and headless tests.
---@param timeout_ms integer|nil
function Client:stop_sync(timeout_ms)
  timeout_ms = timeout_ms or 2000
  if self.state == "stopped" then
    return
  end
  self:stop()
  vim.wait(timeout_ms, function()
    return self.state == "stopped"
  end, 5)
  if self.state ~= "stopped" and self.handle and not self.handle:is_closing() then
    pcall(self.handle.kill, self.handle, "sigkill")
    self:_close_handles()
    self.state = "stopped"
  end
end

-- Shared default singleton client for the Neovim session
local shared_client = nil
local autocmd_registered = false

---@return table
function M.shared()
  if not shared_client then
    shared_client = M.new()
  end
  if not autocmd_registered then
    autocmd_registered = true
    local group = vim.api.nvim_create_augroup("SpecioCoreLifecycle", { clear = true })
    vim.api.nvim_create_autocmd("VimLeavePre", {
      group = group,
      callback = function()
        if shared_client then
          shared_client:stop_sync(1500)
        end
      end,
    })
  end
  return shared_client
end

function M.reset_shared()
  if shared_client then
    shared_client:stop_sync(1500)
    shared_client = nil
  end
end

return M
