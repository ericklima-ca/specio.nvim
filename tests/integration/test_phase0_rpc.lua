local h = require("tests.lua.harness")
local client_mod = require("specio.core.client")
local lifecycle = require("specio.core.lifecycle")
local protocol = require("specio.core.protocol")

h.describe("Phase 0: Neovim <-> specio-core RPC lifecycle", function()
  h.it("resolves local specio-core binary", function()
    local path, source = lifecycle.resolve_binary()
    h.assert.truthy(path, "expected local specio-core binary to be found")
    h.assert.truthy(source == "local-release" or source == "local-debug")
  end)

  h.it("completes versioned handshake, queries capabilities, handles errors, and shuts down cleanly", function()
    local client = client_mod.new()

    local caps, err = client:request_sync("core.capabilities", {}, 5000)
    h.assert.eq(err, nil, "capabilities request should succeed")
    h.assert.truthy(client:is_ready(), "client should be ready after handshake")
    h.assert.eq(client.handshake_info.protocol_version, protocol.PROTOCOL_VERSION)
    h.assert.eq(caps.protocol_version, protocol.PROTOCOL_VERSION)
    h.assert.truthy(vim.tbl_contains(caps.capabilities.formats, "csv"))
    h.assert.truthy(vim.tbl_contains(caps.capabilities.views, "table"))

    -- Unknown method returns structured METHOD_NOT_FOUND error without crashing backend
    local res, bad_err = client:request_sync("does.not.exist", {}, 3000)
    h.assert.eq(res, nil)
    h.assert.truthy(bad_err ~= nil)
    h.assert.eq(bad_err.code, "METHOD_NOT_FOUND")
    h.assert.truthy(client:is_ready(), "backend stays healthy after structured error")

    -- Protocol mismatch returns structured PROTOCOL_MISMATCH
    local _, mismatch_err = client:request_sync("core.handshake", { protocol_version = 999 }, 3000)
    h.assert.truthy(mismatch_err ~= nil)
    h.assert.eq(mismatch_err.code, "PROTOCOL_MISMATCH")

    -- Graceful shutdown terminates cleanly
    client:stop_sync(3000)
    h.assert.eq(client.state, "stopped")
  end)

  h.it("recovers automatically after unexpected backend termination", function()
    local client = client_mod.new()
    local _, err1 = client:request_sync("core.capabilities", {}, 5000)
    h.assert.eq(err1, nil)
    local first_pid = client.pid
    h.assert.truthy(first_pid ~= nil)

    local exited = false
    client:on_exit(function()
      exited = true
    end)

    -- Simulate unexpected crash via SIGKILL
    client.handle:kill("sigkill")
    local ok = vim.wait(3000, function()
      return exited and client.state == "stopped"
    end, 10)
    h.assert.truthy(ok, "client should observe unexpected termination")

    -- Next request transparently restarts specio-core and completes handshake
    local caps, err2 = client:request_sync("core.capabilities", {}, 5000)
    h.assert.eq(err2, nil, "client should recover on next request")
    h.assert.truthy(caps ~= nil)
    h.assert.truthy(client.pid ~= first_pid, "restarted backend should have new PID")

    client:stop_sync(3000)
  end)
end)
