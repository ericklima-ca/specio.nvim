local M = {}

M.PROTOCOL_VERSION = 1
M.CLIENT_NAME = "specio.nvim"
M.CLIENT_VERSION = "0.1.0"

M.MSG_REQUEST = 0
M.MSG_RESPONSE = 1
M.MSG_NOTIFICATION = 2

---@param value any
---@return boolean
function M.is_nil(value)
  return value == nil or value == vim.NIL
end

---@param params table|nil
---@return table
local function normalize_map(params)
  if params == nil then
    return vim.empty_dict()
  end
  if type(params) == "table" and next(params) == nil then
    return vim.empty_dict()
  end
  return params
end

---@param id integer
---@param method string
---@param params table|nil
---@return string
function M.encode_request(id, method, params)
  return vim.mpack.encode({ M.MSG_REQUEST, id, method, { normalize_map(params) } })
end

---@param method string
---@param params table|nil
---@return string
function M.encode_notification(method, params)
  return vim.mpack.encode({ M.MSG_NOTIFICATION, method, { normalize_map(params) } })
end

---@param raw_err any
---@return table
function M.normalize_error(raw_err)
  if type(raw_err) == "table" then
    local details = nil
    if not M.is_nil(raw_err.details) then
      details = raw_err.details
    end
    return {
      code = raw_err.code or "INTERNAL_ERROR",
      message = raw_err.message or "Unknown backend error",
      details = details,
      retryable = raw_err.retryable == true,
    }
  end
  return {
    code = "INTERNAL_ERROR",
    message = tostring(raw_err),
    details = nil,
    retryable = false,
  }
end

---@param err table|string
---@return string
function M.format_error(err)
  if type(err) == "string" then
    return err
  end
  local code = err.code or "ERROR"
  local msg = err.message or "Unknown error"
  return string.format("[%s] %s", code, msg)
end

return M
