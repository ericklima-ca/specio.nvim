local config = require("specio.config")
local lifecycle = require("specio.core.lifecycle")
local protocol = require("specio.core.protocol")

local M = {}

local active_install = false
local nonce_seq = 0

---@param version string|nil
---@return boolean
function M.is_valid_version(version)
  if type(version) ~= "string" or version == "" then
    return false
  end
  if version:find("..", 1, true) then
    return false
  end
  return version == "latest" or version:match("^v[0-9A-Za-z._%-]+$") ~= nil
end

---@param repo string|nil
---@return boolean
function M.is_valid_repo(repo)
  return type(repo) == "string" and repo:match("^[%w._%-]+/[%w._%-]+$") ~= nil
end

---@param platform table|nil
---@return string|nil asset, string|nil err
function M.asset_name(platform)
  local info = platform or lifecycle.platform_info()
  if not info or not info.supported then
    local target = (info and info.target) or "unknown"
    return nil,
      string.format(
        "No prebuilt specio-core binary is available for platform '%s'. Build from source with `cd core && cargo build --release`.",
        target
      )
  end
  local suffix = info.os == "windows" and ".exe" or ""
  return string.format("specio-core-%s%s", info.target, suffix), nil
end

---Extract the resolved GitHub release tag from an effective download URL, if present.
---@param url string|nil
---@return string|nil
function M.extract_tag_from_url(url)
  if type(url) ~= "string" then
    return nil
  end
  local tag = url:match("/releases/download/([^/]+)/[^/]+$")
  if tag and M.is_valid_version(tag) and tag ~= "latest" then
    return tag
  end
  return nil
end

---Build GitHub Release URLs for `SHA256SUMS` and the platform binary.
---@param opts table|nil { repo?: string, version?: string, update?: boolean, platform?: table }
---@return table|nil info, string|nil err
function M.release_urls(opts)
  opts = opts or {}
  local cfg = config.get()
  local repo = opts.repo or cfg.core.repo or "ericklima-ca/specio.nvim"
  if not M.is_valid_repo(repo) then
    return nil, "Invalid core.repo '" .. tostring(repo) .. "' (expected 'owner/repo')"
  end

  local version = opts.version
  if version == nil or version == "" then
    if opts.update then
      version = cfg.core.version or "latest"
    else
      version = cfg.core.version or ("v" .. protocol.CLIENT_VERSION)
    end
  end
  if not M.is_valid_version(version) then
    return nil, "Invalid release version '" .. tostring(version) .. "' (expected 'latest' or a tag like 'v0.1.0')"
  end

  local asset, asset_err = M.asset_name(opts.platform)
  if not asset then
    return nil, asset_err
  end

  local base
  if version == "latest" then
    base = string.format("https://github.com/%s/releases/latest/download", repo)
  else
    base = string.format("https://github.com/%s/releases/download/%s", repo, version)
  end

  return {
    repo = repo,
    version = version,
    asset = asset,
    checksums_url = base .. "/SHA256SUMS",
    binary_url = base .. "/" .. asset,
  }, nil
end

---Parse GNU `sha256sum` / BSD `shasum -a 256` checksum files into `{ [filename] = hex }`.
---@param content string
---@return table<string, string>
function M.parse_sha256sums(content)
  local sums = {}
  if type(content) ~= "string" then
    return sums
  end
  for raw_line in content:gmatch("[^\r\n]+") do
    local line = vim.trim(raw_line)
    if line ~= "" and not vim.startswith(line, "#") then
      local hash, fname = line:match("^([0-9a-fA-F]+)%s+%*?(.+)$")
      if hash and #hash == 64 and fname then
        fname = vim.trim(fname):gsub("^%./", "")
        if fname ~= "" then
          sums[fname] = hash:lower()
        end
      end
    end
  end
  return sums
end

---Extract a 64-character lowercase SHA-256 hex digest from OS hash tool stdout
---(`sha256sum`, `shasum -a 256`, `openssl dgst -sha256`, PowerShell `Get-FileHash`, `certutil`).
---@param stdout string|nil
---@return string|nil
function M.parse_sha256_output(stdout)
  if type(stdout) ~= "string" then
    return nil
  end
  for raw_line in stdout:gmatch("[^\r\n]+") do
    local line = vim.trim(raw_line)
    -- `sha256sum` / `shasum -a 256` / PowerShell `Get-FileHash` / `certutil` hash line
    local leading = line:match("^([0-9a-fA-F]+)%s") or line:match("^([0-9a-fA-F]+)$")
    if leading and #leading == 64 then
      return leading:lower()
    end
    -- `openssl dgst -sha256`: `SHA2-256(file)= <64-hex>`
    local trailing = line:match("=%s*([0-9a-fA-F]+)$")
    if trailing and #trailing == 64 then
      return trailing:lower()
    end
  end
  return nil
end

---@param install_dir string|nil
---@return string
function M.meta_path(install_dir)
  return vim.fs.joinpath(install_dir or lifecycle.install_dir(), ".install-meta.json")
end

---@param install_dir string|nil
---@return table|nil
function M.read_installed_meta(install_dir)
  local path = M.meta_path(install_dir)
  local f = io.open(path, "rb")
  if not f then
    return nil
  end
  local raw = f:read("*a")
  f:close()
  local ok, decoded = pcall(vim.json.decode, raw)
  if ok and type(decoded) == "table" then
    return decoded
  end
  return nil
end

---@param meta table
---@param install_dir string|nil
local function write_installed_meta(meta, install_dir)
  local path = M.meta_path(install_dir)
  local ok, encoded = pcall(vim.json.encode, meta)
  if not ok then
    return
  end
  local f = io.open(path, "wb")
  if f then
    f:write(encoded .. "\n")
    f:close()
  end
end

---Resolve the OS-native command used to compute a file's SHA-256 hash without invoking a shell.
---@param path string
---@return string[]|nil argv, string|nil err
local function sha256_command(path)
  if vim.fn.executable("sha256sum") == 1 then
    return { "sha256sum", path }, nil
  end
  if vim.fn.executable("shasum") == 1 then
    return { "shasum", "-a", "256", path }, nil
  end
  if vim.fn.executable("openssl") == 1 then
    return { "openssl", "dgst", "-sha256", path }, nil
  end
  if vim.fn.has("win32") == 1 then
    if vim.fn.executable("powershell") == 1 then
      return {
        "powershell",
        "-NoProfile",
        "-NonInteractive",
        "-Command",
        "(Get-FileHash -Algorithm SHA256 -LiteralPath $args[0]).Hash",
        path,
      }, nil
    end
    if vim.fn.executable("certutil") == 1 then
      return { "certutil", "-hashfile", path, "SHA256" }, nil
    end
  end
  return nil, "No SHA-256 verification tool found (tried sha256sum, shasum, openssl)"
end

---Compute the lowercase SHA-256 hex digest of `path` asynchronously.
---@param path string
---@param cb fun(err: string|nil, hash: string|nil)
function M.sha256_file(path, cb)
  local argv, cmd_err = sha256_command(path)
  if not argv then
    vim.schedule(function()
      cb(cmd_err, nil)
    end)
    return
  end
  vim.system(argv, { text = true }, function(res)
    vim.schedule(function()
      if res.code ~= 0 then
        local detail = vim.trim(res.stderr or res.stdout or "")
        cb("SHA-256 verification command failed: " .. (detail ~= "" and detail or ("exit " .. tostring(res.code))), nil)
        return
      end
      local hash = M.parse_sha256_output(res.stdout)
      if not hash then
        cb("Failed to parse SHA-256 output from " .. argv[1], nil)
        return
      end
      cb(nil, hash)
    end)
  end)
end

---Download an HTTPS URL to `dest_path` using `curl` (HTTPS + TLS >= 1.2 enforced, no shell).
---@param url string
---@param dest_path string
---@param cb fun(err: string|nil, effective_url: string|nil)
local function default_download(url, dest_path, cb)
  if vim.fn.executable("curl") ~= 1 then
    vim.schedule(function()
      cb("`curl` is required to download prebuilt specio-core binaries (or build from source with `cd core && cargo build --release`)", nil)
    end)
    return
  end
  if not vim.startswith(url, "https://") then
    vim.schedule(function()
      cb("Refusing non-HTTPS download URL: " .. tostring(url), nil)
    end)
    return
  end

  local argv = {
    "curl",
    "-fsSL",
    "--proto",
    "=https",
    "--tlsv1.2",
    "--connect-timeout",
    "15",
    "--max-time",
    "120",
    "-o",
    dest_path,
    "-w",
    "%{url_effective}",
    url,
  }
  vim.system(argv, { text = true }, function(res)
    vim.schedule(function()
      if res.code ~= 0 then
        local detail = vim.trim(res.stderr or "")
        cb(
          string.format(
            "Download failed for %s (curl exit %d%s)",
            url,
            res.code,
            detail ~= "" and (": " .. detail) or ""
          ),
          nil
        )
        return
      end
      local effective = vim.trim(res.stdout or "")
      cb(nil, effective ~= "" and effective or url)
    end)
  end)
end

---@param path string
---@return string|nil
local function read_file_text(path)
  local f = io.open(path, "rb")
  if not f then
    return nil
  end
  local data = f:read("*a")
  f:close()
  return data
end

---@param src string
---@param dest string
---@param is_windows boolean
---@return boolean ok, string|nil err
local function atomic_install_binary(src, dest, is_windows)
  if not is_windows then
    local chmod_ok, chmod_err = vim.uv.fs_chmod(src, tonumber("755", 8))
    if not chmod_ok then
      return false, "Failed to mark binary executable: " .. tostring(chmod_err)
    end
  end

  local ok, err = vim.uv.fs_rename(src, dest)
  if not ok and is_windows then
    -- On Windows, renaming over an existing file can fail; remove destination first.
    pcall(vim.uv.fs_unlink, dest)
    ok, err = vim.uv.fs_rename(src, dest)
  end
  if not ok then
    return false, "Failed to move verified binary into place: " .. tostring(err)
  end
  return true, nil
end

---Download, SHA-256 verify, and install the prebuilt `specio-core` binary into the Neovim data dir.
---Never executes or moves an unverified binary (ADR-007).
---@param opts table|nil { version?: string, repo?: string, update?: boolean, force?: boolean, sync?: boolean, silent?: boolean, install_dir?: string, platform?: table, download_fn?: fun(url: string, dest: string, cb: fun(err: string|nil, effective_url: string|nil)) }
---@param cb fun(err: table|nil, result: table|nil)|nil
---@return table|nil sync_result, table|nil sync_err
function M.install(opts, cb)
  opts = opts or {}
  local silent = opts.silent == true
  local function notify(msg, level)
    if not silent then
      vim.notify(msg, level or vim.log.levels.INFO)
    end
  end

  local sync = opts.sync == true
  local sync_done = false
  local sync_err, sync_res

  local function finish(err, result)
    active_install = false
    sync_err = err
    sync_res = result
    sync_done = true
    if cb then
      cb(err, result)
    end
  end

  local function fail(code, message)
    local err = { code = code, message = message }
    notify("Specio install failed: " .. message, vim.log.levels.ERROR)
    finish(err, nil)
  end

  if active_install then
    local err = { code = "BUSY", message = "A Specio binary installation is already in progress" }
    notify("Specio: " .. err.message, vim.log.levels.WARN)
    if cb then
      vim.schedule(function()
        cb(err, nil)
      end)
    end
    return nil, err
  end

  local rel, rel_err = M.release_urls(opts)
  if not rel then
    active_install = true
    fail("UNSUPPORTED", rel_err)
    return sync_res, sync_err
  end

  local platform = opts.platform or lifecycle.platform_info()
  local is_windows = platform.os == "windows"
  local install_dir = opts.install_dir or lifecycle.install_dir()
  local bin_name = is_windows and "specio-core.exe" or "specio-core"
  local dest_path = vim.fs.joinpath(install_dir, bin_name)

  -- Fast no-op if already installed at the requested pinned tag (unless update or force).
  local existing_meta = M.read_installed_meta(install_dir)
  local dest_exists = vim.uv.fs_stat(dest_path) ~= nil
  if
    not opts.force
    and not opts.update
    and rel.version ~= "latest"
    and dest_exists
    and existing_meta
    and existing_meta.version == rel.version
    and existing_meta.asset == rel.asset
  then
    local res = {
      path = dest_path,
      version = existing_meta.version,
      asset = existing_meta.asset,
      sha256 = existing_meta.sha256,
      up_to_date = true,
    }
    notify(string.format("Specio: specio-core %s is already installed (%s)", res.version, dest_path))
    if cb then
      vim.schedule(function()
        cb(nil, res)
      end)
    end
    return res, nil
  end

  if vim.fn.mkdir(install_dir, "p") ~= 1 and vim.fn.isdirectory(install_dir) ~= 1 then
    active_install = true
    fail("IO_ERROR", "Failed to create install directory: " .. install_dir)
    return sync_res, sync_err
  end

  active_install = true
  local download = opts.download_fn or default_download
  nonce_seq = nonce_seq + 1
  local nonce = string.format("%d.%d", vim.fn.getpid(), nonce_seq)
  local tmp_sums = vim.fs.joinpath(install_dir, ".SHA256SUMS.tmp." .. nonce)
  local tmp_bin = vim.fs.joinpath(install_dir, bin_name .. ".tmp." .. nonce)

  local function cleanup_temps()
    pcall(vim.uv.fs_unlink, tmp_sums)
    pcall(vim.uv.fs_unlink, tmp_bin)
  end

  notify(string.format("Specio: downloading %s (%s)...", rel.asset, rel.version))

  download(rel.checksums_url, tmp_sums, function(sums_err, effective_sums_url)
    if sums_err then
      cleanup_temps()
      fail(
        "DOWNLOAD_FAILED",
        sums_err .. ". Check that release '" .. rel.version .. "' is published or build from source with `cd core && cargo build --release`."
      )
      return
    end

    local sums_text = read_file_text(tmp_sums)
    pcall(vim.uv.fs_unlink, tmp_sums)
    if not sums_text or sums_text == "" then
      cleanup_temps()
      fail("INVALID_CHECKSUMS", "Downloaded SHA256SUMS file is empty")
      return
    end

    local sums = M.parse_sha256sums(sums_text)
    local expected_hash = sums[rel.asset]
    if not expected_hash then
      cleanup_temps()
      fail(
        "CHECKSUM_MISSING",
        string.format("Asset '%s' was not found in SHA256SUMS for release '%s'", rel.asset, rel.version)
      )
      return
    end

    local resolved_tag = M.extract_tag_from_url(effective_sums_url) or rel.version
    local binary_url = rel.binary_url
    -- Pin binary download to the exact tag resolved from SHA256SUMS to prevent latest-release races.
    if rel.version == "latest" and resolved_tag ~= "latest" then
      binary_url = string.format("https://github.com/%s/releases/download/%s/%s", rel.repo, resolved_tag, rel.asset)
    end

    -- For `:Specio update`, skip downloading the binary if the installed checksum already matches!
    if
      not opts.force
      and dest_exists
      and existing_meta
      and existing_meta.sha256 == expected_hash
      and existing_meta.asset == rel.asset
    then
      cleanup_temps()
      local res = {
        path = dest_path,
        version = resolved_tag,
        asset = rel.asset,
        sha256 = expected_hash,
        up_to_date = true,
      }
      notify(string.format("Specio: specio-core is already up to date (%s)", resolved_tag))
      finish(nil, res)
      return
    end

    download(binary_url, tmp_bin, function(bin_err)
      if bin_err then
        cleanup_temps()
        fail("DOWNLOAD_FAILED", bin_err)
        return
      end

      M.sha256_file(tmp_bin, function(hash_err, actual_hash)
        if hash_err then
          cleanup_temps()
          fail("VERIFY_FAILED", hash_err)
          return
        end
        if actual_hash ~= expected_hash then
          cleanup_temps()
          fail(
            "CHECKSUM_MISMATCH",
            string.format(
              "SHA-256 verification failed for %s (expected %s, got %s). Refusing to install.",
              rel.asset,
              expected_hash,
              actual_hash
            )
          )
          return
        end

        -- Stop running shared specio-core cleanly before replacing the binary on disk.
        local function finalize_swap()
          local ok, swap_err = atomic_install_binary(tmp_bin, dest_path, is_windows)
          if not ok then
            cleanup_temps()
            fail("INSTALL_FAILED", swap_err)
            return
          end

          write_installed_meta({
            version = resolved_tag,
            asset = rel.asset,
            sha256 = expected_hash,
            repo = rel.repo,
            installed_at = os.date("!%Y-%m-%dT%H:%M:%SZ"),
          }, install_dir)

          local res = {
            path = dest_path,
            version = resolved_tag,
            asset = rel.asset,
            sha256 = expected_hash,
            up_to_date = false,
          }

          local msg = string.format("Specio: installed %s (%s) to %s", rel.asset, resolved_tag, dest_path)
          if not opts.install_dir then
            local active_path, active_src = lifecycle.resolve_binary()
            if active_path and active_path ~= dest_path then
              msg = msg
                .. string.format(
                  " (note: '%s' at %s currently takes precedence over data-dir)",
                  tostring(active_src),
                  active_path
                )
            end
          end
          notify(msg)
          finish(nil, res)
        end

        if opts.skip_client_stop then
          finalize_swap()
          return
        end

        local client_mod = require("specio.core.client")
        local shared = client_mod.shared()
        if shared and shared.state ~= "stopped" then
          shared:stop(finalize_swap)
        else
          finalize_swap()
        end
      end)
    end)
  end)

  if sync then
    local waited = vim.wait(opts.timeout_ms or 120000, function()
      return sync_done
    end, 20)
    if not waited then
      local err = { code = "TIMEOUT", message = "Timed out waiting for specio-core installation" }
      return nil, err
    end
    return sync_res, sync_err
  end

  return nil, nil
end

---@param opts table|nil
---@param cb fun(err: table|nil, result: table|nil)|nil
---@return table|nil, table|nil
function M.update(opts, cb)
  opts = vim.tbl_extend("force", {}, opts or {}, { update = true })
  return M.install(opts, cb)
end

return M
