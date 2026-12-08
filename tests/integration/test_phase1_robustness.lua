local h = require("tests.lua.harness")
local client_mod = require("specio.core.client")
local specio = require("specio")

local function wait_cb(fn, timeout_ms)
  local done = false
  local out_err, out_res
  fn(function(err, res)
    out_err = err
    out_res = res
    done = true
  end)
  local ok = vim.wait(timeout_ms or 5000, function()
    return done
  end, 10)
  h.assert.truthy(ok, "async callback timed out")
  return out_res, out_err
end

h.describe("Phase 1: Robustness, security sanitization, and error recovery", function()
  h.it("sanitizes ANSI escape sequences and handles malformed UTF-8 safely", function()
    local tmp = vim.fn.tempname() .. "_adversarial 'file' $(id).csv"
    -- Write raw bytes containing ANSI color escapes, BiDi override, and invalid UTF-8 (0xFF 0xFE)
    local raw_bytes = "id,payload,status\n"
      .. "001,\x1b[31mINJECTED\x1b[0m\xe2\x80\xae,ok\n"
      .. "002,\xff\xfe,bad_utf8\n"
    local f = assert(io.open(tmp, "wb"))
    f:write(raw_bytes)
    f:close()

    local sess, err = wait_cb(function(done)
      specio.open({ path = tmp }, done)
    end)
    h.assert.eq(err, nil, "adversarial CSV should open without crashing")
    h.assert.eq(sess.table_meta.total_rows, 2)

    local tv = sess.views.table
    local loaded = vim.wait(3000, function()
      return tv.page_cache[0] ~= nil
    end, 10)
    h.assert.truthy(loaded)

    -- Rendered buffer must NOT contain raw ESC byte (0x1b)
    local rendered = table.concat(vim.api.nvim_buf_get_lines(sess.workspace.buf, 0, -1, false), "\n")
    h.assert.falsy(rendered:find("\27", 1, true), "ANSI ESC sequence must be stripped before rendering")
    h.assert.matches(rendered, "INJECTED")

    -- Row 2 invalid UTF-8 must be classified as kind = "invalid" with diagnostic
    local r1 = tv:_get_cached_row(1)
    h.assert.eq(r1.cells[2].kind, "invalid")

    local inspected, ierr = wait_cb(function(done)
      tv:jump_to_row(1)
      tv:jump_to_vis_col(1)
      tv:inspect_current_cell(done)
    end)
    h.assert.eq(ierr, nil)
    h.assert.eq(inspected.cell.kind, "invalid")
    h.assert.truthy(inspected.cell.diagnostic ~= nil, "invalid UTF-8 should report diagnostic")

    -- File remains byte-for-byte identical
    local rf = assert(io.open(tmp, "rb"))
    local after = rf:read("*a")
    rf:close()
    h.assert.eq(after, raw_bytes)

    sess:close()
    os.remove(tmp)
  end)

  h.it("returns structured errors for missing files, unsupported formats, and invalid regex", function()
    local _, missing_err = wait_cb(function(done)
      specio.open({ path = "/nonexistent/specio_missing_12345.csv" }, done)
    end)
    h.assert.truthy(missing_err ~= nil)
    h.assert.eq(missing_err.code, "NOT_FOUND")

    local tmp_unsup = vim.fn.tempname() .. ".parquet"
    local f = assert(io.open(tmp_unsup, "wb"))
    f:write("PAR1")
    f:close()
    local _, fmt_err = wait_cb(function(done)
      specio.open({ path = tmp_unsup }, done)
    end)
    os.remove(tmp_unsup)
    h.assert.truthy(fmt_err ~= nil)
    h.assert.eq(fmt_err.code, "UNSUPPORTED_FORMAT")

    -- Invalid regex in filter returns INVALID_REGEX cleanly
    local buf = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "k,v", "a,1" })
    local sess, oerr = wait_cb(function(done)
      specio.open({ bufnr = buf }, done)
    end)
    h.assert.eq(oerr, nil)

    local _, re_err = wait_cb(function(done)
      sess.views.table:set_filters({
        combinator = "and",
        filters = { { column = 0, op = "regex", value = "(broken[" } },
      }, done)
    end)
    h.assert.truthy(re_err ~= nil)
    h.assert.eq(re_err.code, "INVALID_REGEX")

    sess:close()
    pcall(vim.api.nvim_buf_delete, buf, { force = true })
    client_mod.reset_shared()
  end)
end)
