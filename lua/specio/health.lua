local client_mod = require("specio.core.client")
local lifecycle = require("specio.core.lifecycle")
local protocol = require("specio.core.protocol")

local M = {}

function M.check()
  local health = vim.health
  health.start("Specio.nvim")

  -- 1. Neovim version
  local ver = vim.version()
  local ver_str = string.format("%d.%d.%d", ver.major, ver.minor, ver.patch)
  if vim.fn.has("nvim-0.11") == 1 then
    health.ok("Neovim version " .. ver_str .. " (>= 0.11 required)")
  else
    health.error("Neovim " .. ver_str .. " is unsupported; upgrade to Neovim 0.11 or newer")
    return
  end

  -- 2. Platform support
  local platform = lifecycle.platform_info()
  if platform.supported then
    health.ok("Platform supported: " .. platform.target)
  else
    health.warn(
      "Platform '" .. platform.target .. "' does not have prebuilt release targets; build specio-core from source"
    )
  end

  -- 3. Binary availability
  local bin_path, bin_source, searched = lifecycle.resolve_binary()
  if not bin_path then
    health.error(
      "specio-core binary not found",
      {
        "Download prebuilt binary: :Specio install",
        "Or build locally: cd core && cargo build --release",
        "Or set core.path in require('specio').setup({ core = { path = '/path/to/specio-core' } })",
        "Searched: " .. table.concat(searched, ", "),
      }
    )
    return
  end
  health.ok(string.format("specio-core binary found (%s): %s", bin_source, bin_path))
  if bin_source == "data-dir" then
    local meta = require("specio.core.installer").read_installed_meta()
    if meta and meta.version then
      health.info("Installed release: " .. tostring(meta.version))
    end
  end

  -- 4. Backend startup & protocol handshake
  local probe = client_mod.new({ binary_path = bin_path })
  local caps_res, err = probe:request_sync("core.capabilities", {}, 3000)
  local handshake = probe.handshake_info
  probe:stop_sync(1500)

  if err or not handshake then
    health.error(
      "Backend startup or handshake failed: " .. protocol.format_error(err or "no handshake"),
      probe:recent_stderr()
    )
    return
  end

  health.ok(
    string.format(
      "specio-core %s started cleanly (protocol v%d)",
      handshake.core_version or "unknown",
      handshake.protocol_version or -1
    )
  )

  if handshake.protocol_version == protocol.PROTOCOL_VERSION then
    health.ok("Protocol version compatible (v" .. tostring(protocol.PROTOCOL_VERSION) .. ")")
  else
    health.error(
      string.format(
        "Protocol version mismatch: frontend expects v%d, core reports v%d",
        protocol.PROTOCOL_VERSION,
        handshake.protocol_version or -1
      )
    )
  end

  -- 5. Supported format adapters & views
  local caps = (caps_res and caps_res.capabilities) or handshake.capabilities or {}
  local formats = caps.formats or {}
  local views = caps.views or {}
  health.info("Supported formats: " .. (#formats > 0 and table.concat(formats, ", ") or "none"))
  health.info("Supported views: " .. (#views > 0 and table.concat(views, ", ") or "none"))

  -- 6. Workbook presentation (ADR-008)
  local wcfg = require("specio.config").get().workbook
  if (tonumber(caps.presentation_version) or 0) >= 1 then
    health.ok(
      string.format(
        "Workbook source presentation supported (v%d); configured presentation: %s",
        tonumber(caps.presentation_version),
        wcfg.presentation
      )
    )
  elseif wcfg.presentation ~= "semantic" then
    health.warn(
      "This specio-core cannot send workbook layouts; Workbook view falls back to the semantic presentation",
      { "Rebuild specio-core from this checkout: cd core && cargo build --release" }
    )
  end
  local locale = (type(wcfg.locale) == "string" and wcfg.locale ~= "") and (wcfg.locale .. " (workbook.locale)")
    or ((vim.v.lc_time ~= "" and vim.v.lc_time or "C") .. " (v:lc_time)")
  health.info("Month and day names in workbook dates follow: " .. locale)
end

return M
