local h = require("tests.lua.harness")
local protocol = require("specio.core.protocol")

h.describe("specio.core.protocol", function()
  h.it("encodes requests as MessagePack-RPC 4-element arrays with map params", function()
    local bytes = protocol.encode_request(7, "core.handshake", { protocol_version = 1 })
    local decoded = vim.mpack.decode(bytes)
    h.assert.eq(decoded[1], protocol.MSG_REQUEST)
    h.assert.eq(decoded[2], 7)
    h.assert.eq(decoded[3], "core.handshake")
    h.assert.eq(decoded[4][1].protocol_version, 1)
  end)

  h.it("encodes empty params as empty map rather than empty array", function()
    local bytes = protocol.encode_request(2, "core.capabilities", {})
    -- Last byte should be 0x80 (fixmap 0), NOT 0x90 (fixarray 0)
    local last_byte = string.byte(bytes, #bytes)
    h.assert.eq(last_byte, 0x80)
  end)

  h.it("normalizes structured and string errors consistently", function()
    local e1 = protocol.normalize_error({
      code = "NOT_FOUND",
      message = "missing file",
      retryable = false,
      details = vim.NIL,
    })
    h.assert.eq(e1.code, "NOT_FOUND")
    h.assert.eq(e1.message, "missing file")
    h.assert.eq(e1.details, nil)
    h.assert.eq(e1.retryable, false)
    h.assert.eq(protocol.format_error(e1), "[NOT_FOUND] missing file")

    local e2 = protocol.normalize_error("raw failure")
    h.assert.eq(e2.code, "INTERNAL_ERROR")
    h.assert.eq(e2.message, "raw failure")
  end)
end)
