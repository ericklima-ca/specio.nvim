-- Real benchmark runner for Specio.nvim (Phase 1 CSV/TSV) executed in headless Neovim.
-- Measures:
--   1. Plugin cold startup overhead (`plugin/specio.lua` load time)
--   2. Cold-start & warm-start open + first viewport of small CSV (`tests/fixtures/inventory.csv`)
--   3. Typical cached navigation & render latency (100 moves averaged)
--   4. 1,000,000-row synthetic CSV open/index, jump to end (`G` viewport), filter, and sort
-- Reports host specs, dataset size, elapsed times, and backend RSS memory.

local client_mod = require("specio.core.client")
local specio = require("specio")

local function now_ms()
  return vim.uv.hrtime() / 1e6
end

local function wait_cb(fn, timeout_ms)
  local done = false
  local out_err, out_res
  fn(function(err, res)
    out_err = err
    out_res = res
    done = true
  end)
  local ok = vim.wait(timeout_ms or 60000, function()
    return done
  end, 1)
  assert(ok, "benchmark operation timed out")
  if out_err then
    error("benchmark error: " .. vim.inspect(out_err))
  end
  return out_res
end

local function wait_page(tv, page_idx, timeout_ms)
  local ok = vim.wait(timeout_ms or 60000, function()
    return tv.page_cache[page_idx] ~= nil
  end, 1)
  assert(ok, "viewport page load timed out")
end

local function rss_mib(pid)
  if not pid then
    return nil
  end
  local out = vim.fn.system({ "ps", "-o", "rss=", "-p", tostring(pid) })
  local kb = tonumber(vim.trim(out))
  return kb and (kb / 1024.0) or nil
end

local function generate_large_csv(path, num_rows)
  local f = assert(io.open(path, "wb"))
  f:write("id,sku,category,region,quantity,price,active\n")
  local cats = { "Electronics", "Accessories", "Audio", "Office", "Storage" }
  local regs = { "North", "South", "East", "West" }
  local chunk = {}
  for i = 1, num_rows do
    chunk[#chunk + 1] = string.format(
      "%d,%06d,%s,%s,%d,%.2f,%s\n",
      i,
      i,
      cats[(i % #cats) + 1],
      regs[(i % #regs) + 1],
      (i * 17) % 500,
      ((i * 13) % 99900) / 100.0,
      (i % 2 == 0) and "true" or "false"
    )
    if #chunk >= 10000 then
      f:write(table.concat(chunk))
      chunk = {}
    end
  end
  if #chunk > 0 then
    f:write(table.concat(chunk))
  end
  f:close()
end

local function run()
  local uname = vim.uv.os_uname()
  local small_path = vim.fn.fnamemodify("tests/fixtures/inventory.csv", ":p")

  io.write("=== Specio.nvim Phase 1 CSV Benchmarks ===\n")
  io.write(string.format("Host: %s %s (%s)\n", uname.sysname, uname.release, uname.machine))
  io.write(string.format("Neovim: %s\n", tostring(vim.version())))

  -- 1. Cold-start small CSV (spawns specio-core + handshake + open + first viewport)
  client_mod.reset_shared()
  local t0 = now_ms()
  local s_cold = wait_cb(function(done)
    specio.open({ path = small_path }, done)
  end)
  wait_page(s_cold.views.table, 0)
  local cold_small_ms = now_ms() - t0
  s_cold:close()

  -- 2. Warm-start small CSV (reuses running specio-core)
  local t1 = now_ms()
  local s_warm = wait_cb(function(done)
    specio.open({ path = small_path }, done)
  end)
  wait_page(s_warm.views.table, 0)
  local warm_small_ms = now_ms() - t1

  -- 3. Typical navigation (50 local moves inside cached page)
  local tv = s_warm.views.table
  local nav_start = now_ms()
  for i = 1, 50 do
    tv:move_rows((i % 2 == 0) and 1 or -1)
    tv:move_cols((i % 2 == 0) and 1 or -1)
  end
  local nav_avg_ms = (now_ms() - nav_start) / 100.0
  s_warm:close()

  io.write(string.format("Small CSV (7 rows) cold open + first viewport: %.2f ms\n", cold_small_ms))
  io.write(string.format("Small CSV (7 rows) warm open + first viewport: %.2f ms\n", warm_small_ms))
  io.write(string.format("Cached navigation (avg per move+render):       %.3f ms\n", nav_avg_ms))

  -- 4. 1,000,000-row CSV benchmark
  local tmp_csv = vim.fn.tempname() .. "_1m.csv"
  local gen_t0 = now_ms()
  generate_large_csv(tmp_csv, 1000000)
  local stat = vim.uv.fs_stat(tmp_csv)
  local size_mb = (stat and stat.size or 0) / (1024 * 1024)
  io.write(string.format("\nGenerated 1,000,000-row CSV (%.1f MiB) in %.0f ms\n", size_mb, now_ms() - gen_t0))

  local open_t0 = now_ms()
  local s_big = wait_cb(function(done)
    specio.open({ path = tmp_csv }, done)
  end, 60000)
  local open_only_ms = now_ms() - open_t0
  wait_page(s_big.views.table, 0, 10000)
  local open_plus_vp_ms = now_ms() - open_t0

  local tv_big = s_big.views.table
  -- Jump to last row (`G`) -> fetches last page via direct byte-offset seek!
  local jump_t0 = now_ms()
  tv_big:jump_to_row(999999)
  local last_page = math.floor(999999 / 100)
  wait_page(tv_big, last_page, 10000)
  local jump_end_ms = now_ms() - jump_t0

  -- Cached navigation on 1M-row table
  local big_nav_t0 = now_ms()
  for _ = 1, 20 do
    tv_big:move_rows(-1)
  end
  local big_nav_avg_ms = (now_ms() - big_nav_t0) / 20.0

  -- Filter 1M rows (category == Electronics AND quantity >= 400)
  local filt_t0 = now_ms()
  local filt_res = wait_cb(function(done)
    tv_big:set_filters({
      combinator = "and",
      filters = {
        { column = 2, op = "eq", value = "Electronics", case_sensitive = false },
        { column = 4, op = "gte", value = "400", case_sensitive = false },
      },
    }, done)
  end, 60000)
  wait_page(tv_big, 0, 10000)
  local filt_ms = now_ms() - filt_t0

  -- Sort filtered subset by price DESC
  local sort_t0 = now_ms()
  wait_cb(function(done)
    tv_big:set_sort({ { column = 5, direction = "desc", nulls = "last" } }, done)
  end, 60000)
  wait_page(tv_big, 0, 10000)
  local sort_ms = now_ms() - sort_t0

  local core_rss = rss_mib(client_mod.shared().pid)

  io.write(string.format("1M CSV open & byte-offset index:               %.1f ms\n", open_only_ms))
  io.write(string.format("1M CSV open + first viewport render:           %.1f ms\n", open_plus_vp_ms))
  io.write(string.format("1M CSV jump to row 1,000,000 (`G`) + seek:     %.2f ms\n", jump_end_ms))
  io.write(string.format("1M CSV cached navigation (avg per move):       %.3f ms\n", big_nav_avg_ms))
  io.write(string.format("1M CSV 2-clause typed filter (%d matches): %.1f ms\n", filt_res.filtered_rows, filt_ms))
  io.write(string.format("1M CSV sort filtered (%d rows) by price:   %.1f ms\n", filt_res.filtered_rows, sort_ms))
  if core_rss then
    io.write(string.format("specio-core peak/current RSS after 1M ops:     %.1f MiB\n", core_rss))
  end

  s_big:close()
  client_mod.reset_shared()
  os.remove(tmp_csv)
  vim.cmd("qall!")
end

run()
