-- Worksheet-switch memory benchmark for Specio.nvim, executed in headless Neovim.
--
-- Opens a workbook, selects its sheets in a fixed order and prints, after each selection, the
-- time it took (including the first viewport page) and specio-core's RSS. Shows what the
-- bounded loaded-sheet cache keeps and what returning to a dropped sheet costs (design §10.1).
--
-- Environment:
--   SPECIO_BENCH_XLSX   workbook to open (required); e.g. from
--                       `python3 scripts/generate_large_xlsx.py OUT.xlsx --data-sheets 5`
--   SPECIO_BENCH_ORDER  comma-separated 0-based sheet indices (default "0,3,4,5,6,1,0,3")
--
-- Usage:
--   nvim --headless -u NONE --cmd "set rtp+=." -c "lua dofile('benchmarks/bench_sheet_memory.lua')"
local path = assert(vim.env.SPECIO_BENCH_XLSX, "set SPECIO_BENCH_XLSX to a workbook")
local order = vim.split(vim.env.SPECIO_BENCH_ORDER or "0,3,4,5,6,1,0,3", ",", { trimempty = true })
local specio = require("specio")
local client_mod = require("specio.core.client")

vim.o.columns, vim.o.lines = 120, 40

local function now_ms()
  return vim.uv.hrtime() / 1e6
end

local function wait_cb(fn)
  local done, out_err, out_res = false, nil, nil
  fn(function(err, res)
    out_err, out_res, done = err, res, true
  end)
  assert(vim.wait(180000, function()
    return done
  end, 1), "benchmark operation timed out")
  assert(not out_err, "benchmark error: " .. vim.inspect(out_err))
  return out_res
end

local function rss_mib()
  local out = vim.fn.system({ "ps", "-o", "rss=", "-p", tostring(client_mod.shared().pid) })
  return (tonumber(vim.trim(out)) or 0) / 1024
end

local function out(fmt, ...)
  io.stdout:write(string.format(fmt, ...) .. "\n")
end

out("=== Specio.nvim worksheet-switch memory ===")
local t0 = now_ms()
local sess = wait_cb(function(done)
  specio.open({ path = path }, done)
end)
local wb = sess.views.workbook
out("open                  %8.1f ms   RSS %7.1f MiB", now_ms() - t0, rss_mib())
for _, idx in ipairs(order) do
  idx = assert(tonumber(idx), "sheet indices must be numbers")
  t0 = now_ms()
  wait_cb(function(done)
    wb:select_sheet(idx, done)
  end)
  assert(vim.wait(60000, function()
    return wb.pages:has_page(0)
  end, 1), "first page timed out")
  local loaded = {}
  for _, s in ipairs(sess.workbook_meta.sheets) do
    if s.loaded then
      loaded[#loaded + 1] = s.name
    end
  end
  out("select %-14s %8.1f ms   RSS %7.1f MiB   loaded: %s", sess.workbook_meta.sheets[idx + 1].name, now_ms() - t0, rss_mib(), table.concat(loaded, ", "))
end
sess:close()
vim.cmd("qa!")
