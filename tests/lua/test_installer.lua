local h = require("tests.lua.harness")
local config = require("specio.config")
local installer = require("specio.core.installer")
local protocol = require("specio.core.protocol")

local function write_bytes(path, data)
  local f = assert(io.open(path, "wb"))
  f:write(data)
  f:close()
end

local function read_bytes(path)
  local f = assert(io.open(path, "rb"))
  local data = f:read("*a")
  f:close()
  return data
end

local function sha256_sync(path)
  local done, out_err, out_hash = false, nil, nil
  installer.sha256_file(path, function(err, hash)
    out_err = err
    out_hash = hash
    done = true
  end)
  h.assert.truthy(vim.wait(5000, function()
    return done
  end, 10), "sha256_file timed out")
  h.assert.eq(out_err, nil)
  return out_hash
end

h.describe("specio.core.installer", function()
  h.it("maps supported platforms to release asset names and rejects unsupported targets", function()
    local cases = {
      { { os = "macos", arch = "arm64", target = "macos-arm64", supported = true }, "specio-core-macos-arm64" },
      { { os = "macos", arch = "x86_64", target = "macos-x86_64", supported = true }, "specio-core-macos-x86_64" },
      { { os = "linux", arch = "arm64", target = "linux-arm64", supported = true }, "specio-core-linux-arm64" },
      { { os = "linux", arch = "x86_64", target = "linux-x86_64", supported = true }, "specio-core-linux-x86_64" },
      {
        { os = "windows", arch = "x86_64", target = "windows-x86_64", supported = true },
        "specio-core-windows-x86_64.exe",
      },
    }
    for _, tc in ipairs(cases) do
      local asset, err = installer.asset_name(tc[1])
      h.assert.eq(err, nil)
      h.assert.eq(asset, tc[2])
    end

    local bad, bad_err = installer.asset_name({ os = "freebsd", arch = "x86_64", target = "freebsd-x86_64", supported = false })
    h.assert.eq(bad, nil)
    h.assert.matches(bad_err, "cargo build %-%-release")
  end)

  h.it("builds pinned and latest GitHub Release URLs and rejects invalid repo/version inputs", function()
    config.reset()
    local plat = { os = "linux", arch = "x86_64", target = "linux-x86_64", supported = true }

    local pinned, err1 = installer.release_urls({ platform = plat })
    h.assert.eq(err1, nil)
    local expected_tag = "v" .. protocol.CLIENT_VERSION
    h.assert.eq(pinned.version, expected_tag)
    h.assert.eq(
      pinned.checksums_url,
      "https://github.com/ericklima-ca/specio.nvim/releases/download/" .. expected_tag .. "/SHA256SUMS"
    )
    h.assert.eq(
      pinned.binary_url,
      "https://github.com/ericklima-ca/specio.nvim/releases/download/" .. expected_tag .. "/specio-core-linux-x86_64"
    )

    local latest, err2 = installer.release_urls({ update = true, platform = plat })
    h.assert.eq(err2, nil)
    h.assert.eq(latest.version, "latest")
    h.assert.eq(latest.checksums_url, "https://github.com/ericklima-ca/specio.nvim/releases/latest/download/SHA256SUMS")

    local _, bad_repo = installer.release_urls({ repo = "https://evil.example/foo", platform = plat })
    h.assert.truthy(bad_repo ~= nil)

    local _, bad_ver = installer.release_urls({ version = "v0.1.0/../../etc", platform = plat })
    h.assert.truthy(bad_ver ~= nil)

    h.assert.eq(
      installer.extract_tag_from_url("https://github.com/ericklima-ca/specio.nvim/releases/download/v0.2.0/SHA256SUMS"),
      "v0.2.0"
    )
    h.assert.eq(
      installer.extract_tag_from_url("https://github.com/ericklima-ca/specio.nvim/releases/latest/download/SHA256SUMS"),
      nil
    )
  end)

  h.it("parses SHA256SUMS and output from sha256sum, shasum, openssl, powershell, and certutil", function()
    local h1 = string.rep("a", 64)
    local h2 = string.rep("B", 64)
    local sums = installer.parse_sha256sums(table.concat({
      "# Release checksums",
      "",
      h1 .. "  ./specio-core-macos-arm64",
      h2 .. " *specio-core-windows-x86_64.exe",
      "not-a-valid-hash  specio-core-linux-x86_64",
    }, "\n"))
    h.assert.eq(sums["specio-core-macos-arm64"], h1)
    h.assert.eq(sums["specio-core-windows-x86_64.exe"], string.rep("b", 64))
    h.assert.eq(sums["specio-core-linux-x86_64"], nil)

    local sample = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
    h.assert.eq(installer.parse_sha256_output(sample .. "  /tmp/specio-core\n"), sample)
    h.assert.eq(installer.parse_sha256_output("SHA2-256(/tmp/specio-core)= " .. sample:upper() .. "\n"), sample)
    h.assert.eq(installer.parse_sha256_output(sample:upper() .. "\r\n"), sample)
    h.assert.eq(
      installer.parse_sha256_output(
        "SHA256 hash of specio-core.exe:\r\n" .. sample .. "\r\nCertUtil: -hashfile command completed successfully.\r\n"
      ),
      sample
    )
  end)

  h.it("verifies SHA-256 before installing, skips up-to-date downloads, updates cleanly, and rejects tampered binaries", function()
    config.reset()
    local root = vim.fn.tempname()
    local install_dir = vim.fs.joinpath(root, "bin")
    vim.fn.mkdir(root, "p")

    local plat = { os = "macos", arch = "arm64", target = "macos-arm64", supported = true }
    local asset = "specio-core-macos-arm64"

    -- Create two realistic payload fixtures and compute their real OS SHA-256 digests.
    local payload_v1 = "#!/bin/sh\necho 'specio-core 0.1.0 (protocol v1)'\n"
    local payload_v2 = "#!/bin/sh\necho 'specio-core 0.2.0 (protocol v1)'\n"
    local p1_file = vim.fs.joinpath(root, "v1.bin")
    local p2_file = vim.fs.joinpath(root, "v2.bin")
    write_bytes(p1_file, payload_v1)
    write_bytes(p2_file, payload_v2)
    local hash_v1 = sha256_sync(p1_file)
    local hash_v2 = sha256_sync(p2_file)

    local requested_urls = {}
    local mode = "v1"

    local function mock_download(url, dest, cb)
      table.insert(requested_urls, url)
      vim.schedule(function()
        if url:match("/SHA256SUMS$") then
          if mode == "v1" then
            write_bytes(dest, hash_v1 .. "  " .. asset .. "\n")
            cb(nil, "https://github.com/ericklima-ca/specio.nvim/releases/download/v0.1.0/SHA256SUMS")
          elseif mode == "v2" or mode == "tampered" then
            write_bytes(dest, hash_v2 .. "  " .. asset .. "\n")
            cb(nil, "https://github.com/ericklima-ca/specio.nvim/releases/download/v0.2.0/SHA256SUMS")
          elseif mode == "missing_asset" then
            write_bytes(dest, hash_v2 .. "  specio-core-other-arch\n")
            cb(nil, "https://github.com/ericklima-ca/specio.nvim/releases/download/v0.2.0/SHA256SUMS")
          end
        else
          if mode == "v1" then
            write_bytes(dest, payload_v1)
          elseif mode == "v2" then
            write_bytes(dest, payload_v2)
          elseif mode == "tampered" then
            write_bytes(dest, "#!/bin/sh\necho 'TAMPERED PAYLOAD'\n")
          end
          cb(nil, url)
        end
      end)
    end

    -- 1. Fresh verified install of v0.1.0
    local res1, err1 = installer.install({
      version = "v0.1.0",
      platform = plat,
      install_dir = install_dir,
      download_fn = mock_download,
      skip_client_stop = true,
      silent = true,
      sync = true,
    })
    h.assert.eq(err1, nil)
    h.assert.eq(res1.version, "v0.1.0")
    h.assert.eq(res1.sha256, hash_v1)
    h.assert.eq(res1.up_to_date, false)
    h.assert.eq(read_bytes(res1.path), payload_v1)
    h.assert.eq(#requested_urls, 2)

    -- 2. Re-running install for the same pinned tag is a zero-network no-op
    requested_urls = {}
    local res_noop, err_noop = installer.install({
      version = "v0.1.0",
      platform = plat,
      install_dir = install_dir,
      download_fn = mock_download,
      skip_client_stop = true,
      silent = true,
      sync = true,
    })
    h.assert.eq(err_noop, nil)
    h.assert.eq(res_noop.up_to_date, true)
    h.assert.eq(#requested_urls, 0)

    -- 3. Update when latest still matches installed SHA-256 downloads only SHA256SUMS
    requested_urls = {}
    local res_same, err_same = installer.update({
      platform = plat,
      install_dir = install_dir,
      download_fn = mock_download,
      skip_client_stop = true,
      silent = true,
      sync = true,
    })
    h.assert.eq(err_same, nil)
    h.assert.eq(res_same.up_to_date, true)
    h.assert.eq(#requested_urls, 1)

    -- 4. Tampered binary MUST fail checksum verification and leave v0.1.0 completely untouched!
    mode = "tampered"
    requested_urls = {}
    local res_bad, err_bad = installer.update({
      platform = plat,
      install_dir = install_dir,
      download_fn = mock_download,
      skip_client_stop = true,
      silent = true,
      sync = true,
    })
    h.assert.eq(res_bad, nil)
    h.assert.truthy(err_bad ~= nil and err_bad.code == "CHECKSUM_MISMATCH")
    h.assert.eq(read_bytes(res1.path), payload_v1, "tampered download must never overwrite installed binary")
    -- Verify zero leftover temp files
    local leftover = vim.fn.glob(vim.fs.joinpath(install_dir, "*.tmp.*"), true, true)
    h.assert.eq(#leftover, 0, "failed install must clean up temporary files")

    -- 5. Missing asset in SHA256SUMS fails cleanly
    mode = "missing_asset"
    local res_miss, err_miss = installer.update({
      platform = plat,
      install_dir = install_dir,
      download_fn = mock_download,
      skip_client_stop = true,
      silent = true,
      sync = true,
    })
    h.assert.eq(res_miss, nil)
    h.assert.truthy(err_miss ~= nil and err_miss.code == "CHECKSUM_MISSING")

    -- 6. Valid update to v0.2.0 pins binary download URL to resolved tag and replaces binary atomically!
    mode = "v2"
    requested_urls = {}
    local res2, err2 = installer.update({
      platform = plat,
      install_dir = install_dir,
      download_fn = mock_download,
      skip_client_stop = true,
      silent = true,
      sync = true,
    })
    h.assert.eq(err2, nil)
    h.assert.eq(res2.version, "v0.2.0")
    h.assert.eq(res2.sha256, hash_v2)
    h.assert.eq(res2.up_to_date, false)
    h.assert.eq(read_bytes(res2.path), payload_v2)
    h.assert.eq(
      requested_urls[2],
      "https://github.com/ericklima-ca/specio.nvim/releases/download/v0.2.0/" .. asset,
      "binary download must pin to the resolved tag from SHA256SUMS"
    )
    local meta = installer.read_installed_meta(install_dir)
    h.assert.truthy(meta ~= nil and meta.version == "v0.2.0" and meta.sha256 == hash_v2)

    vim.fn.delete(root, "rf")
  end)
end)
