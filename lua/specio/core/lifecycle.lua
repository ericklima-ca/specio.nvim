local config = require("specio.config")

local M = {}

local function binary_name()
  return vim.fn.has("win32") == 1 and "specio-core.exe" or "specio-core"
end

---@return string|nil
function M.plugin_root()
  local source = debug.getinfo(1, "S").source
  if type(source) ~= "string" or not vim.startswith(source, "@") then
    return nil
  end
  local file_path = vim.fs.normalize(source:sub(2))
  -- <root>/lua/specio/core/lifecycle.lua -> <root>
  return vim.fs.dirname(vim.fs.dirname(vim.fs.dirname(vim.fs.dirname(file_path))))
end

---@return string
function M.install_dir()
  return vim.fs.joinpath(vim.fn.stdpath("data"), "specio", "bin")
end

---@return string
function M.installed_binary_path()
  return vim.fs.joinpath(M.install_dir(), binary_name())
end

---@param path string|nil
---@return boolean
local function is_executable_file(path)
  if type(path) ~= "string" or path == "" then
    return false
  end
  return vim.fn.executable(path) == 1 and vim.fn.isdirectory(path) == 0
end

---@return table
function M.platform_info()
  local uname = vim.uv.os_uname()
  local sys = (uname.sysname or "unknown"):lower()
  local arch = (uname.machine or "unknown"):lower()

  local os_name = "unknown"
  if sys:find("darwin", 1, true) then
    os_name = "macos"
  elseif sys:find("linux", 1, true) then
    os_name = "linux"
  elseif sys:find("windows", 1, true) or vim.fn.has("win32") == 1 then
    os_name = "windows"
  end

  local arch_name = arch
  if arch == "arm64" or arch == "aarch64" then
    arch_name = "arm64"
  elseif arch == "x86_64" or arch == "amd64" then
    arch_name = "x86_64"
  end

  local target = os_name .. "-" .. arch_name
  local supported = {
    ["macos-arm64"] = true,
    ["macos-x86_64"] = true,
    ["linux-arm64"] = true,
    ["linux-x86_64"] = true,
    ["windows-x86_64"] = true,
  }

  return {
    os = os_name,
    arch = arch_name,
    target = target,
    supported = supported[target] == true,
  }
end

---Resolve the specio-core executable path according to ADR-007.
---@param override_path string|nil
---@return string|nil path, string|nil source_kind, string[] searched
function M.resolve_binary(override_path)
  local searched = {}
  local cfg = config.get()
  local explicit = override_path or cfg.core.path

  if explicit ~= nil and explicit ~= "" then
    local expanded = vim.fn.expand(explicit)
    table.insert(searched, expanded)
    if is_executable_file(expanded) then
      return expanded, "config", searched
    end
    return nil, nil, searched
  end

  local bin = binary_name()
  local root = M.plugin_root()
  if root then
    local release_path = vim.fs.joinpath(root, "core", "target", "release", bin)
    table.insert(searched, release_path)
    if is_executable_file(release_path) then
      return release_path, "local-release", searched
    end

    local debug_path = vim.fs.joinpath(root, "core", "target", "debug", bin)
    table.insert(searched, debug_path)
    if is_executable_file(debug_path) then
      return debug_path, "local-debug", searched
    end
  end

  local data_bin = M.installed_binary_path()
  table.insert(searched, data_bin)
  if is_executable_file(data_bin) then
    return data_bin, "data-dir", searched
  end

  local on_path = vim.fn.exepath(bin)
  if on_path ~= "" then
    table.insert(searched, on_path)
    if is_executable_file(on_path) then
      return on_path, "path", searched
    end
  end

  return nil, nil, searched
end

return M
