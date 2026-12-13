local h = require("tests.lua.harness")
local config = require("specio.config")
local switcher = require("specio.ui.switcher")

local function mock_session(fields)
  local visible = fields.visible == true
  return vim.tbl_extend("force", {
    session_id = fields.session_id or "s1",
    buf = fields.buf or 10,
    name = fields.name or "inventory.csv",
    format = fields.format or "csv",
    active_view = fields.active_view or "table",
    source_info = fields.source_info or { kind = "file", path = fields.path },
    stale = fields.stale == true,
    backend_lost = fields.backend_lost == true,
    is_visible = function()
      return visible
    end,
  }, fields)
end

h.describe("specio.ui.switcher", function()
  h.it("formats filename, format, and view without noisy paths when filenames are unique", function()
    config.reset()
    local sessions = {
      mock_session({
        session_id = "s1",
        name = "inventory.csv",
        path = "/work/proj/data/inventory.csv",
        format = "csv",
        active_view = "table",
        visible = true,
      }),
      mock_session({
        session_id = "s2",
        name = "report.xlsx",
        path = "/work/proj/reports/report.xlsx",
        format = "xlsx",
        active_view = "workbook",
        visible = false,
      }),
    }

    local items = switcher.build_items(sessions, "s1", { cwd = "/work/proj", icons = true })
    h.assert.eq(#items, 2)
    h.assert.eq(items[1].disambiguation, nil)
    h.assert.eq(items[1].label, "inventory.csv  [csv · table]  (current)")
    h.assert.eq(items[2].disambiguation, nil)
    h.assert.eq(items[2].label, "report.xlsx  [xlsx · workbook]  (hidden)")
  end)

  h.it("adds shortened path disambiguation only for colliding filenames", function()
    local sessions = {
      mock_session({
        session_id = "s1",
        name = "sales.csv",
        path = "/work/proj/2025/sales.csv",
        format = "csv",
        active_view = "table",
        visible = true,
      }),
      mock_session({
        session_id = "s2",
        name = "sales.csv",
        path = "/work/proj/2026/sales.csv",
        format = "csv",
        active_view = "raw",
        visible = false,
      }),
      mock_session({
        session_id = "s3",
        name = "events.log",
        path = "/work/proj/logs/events.log",
        format = "log",
        active_view = "events",
        visible = false,
        stale = true,
      }),
    }

    local items = switcher.build_items(sessions, nil, { cwd = "/work/proj", icons = false })
    h.assert.eq(items[1].disambiguation, "2025")
    h.assert.eq(items[1].label, "sales.csv  (2025)  [csv | table]")
    h.assert.eq(items[2].disambiguation, "2026")
    h.assert.eq(items[2].label, "sales.csv  (2026)  [csv | raw]  (hidden)")
    h.assert.eq(items[3].disambiguation, nil)
    h.assert.eq(items[3].label, "events.log  [log | events]  (hidden, stale)")
  end)

  h.it("filters items case-insensitively across filename, path, format, and view", function()
    local sessions = {
      mock_session({ session_id = "s1", name = "sales.csv", path = "/a/west/sales.csv", format = "csv", active_view = "table" }),
      mock_session({ session_id = "s2", name = "sales.csv", path = "/a/east/sales.csv", format = "csv", active_view = "raw" }),
      mock_session({ session_id = "s3", name = "api.json", path = "/a/api.json", format = "json", active_view = "tree" }),
    }
    local items = switcher.build_items(sessions, nil, { cwd = "/a" })
    h.assert.eq(#switcher.filter_items(items, "WEST"), 1)
    h.assert.eq(switcher.filter_items(items, "WEST")[1].session_id, "s1")
    h.assert.eq(#switcher.filter_items(items, "tree"), 1)
    h.assert.eq(switcher.filter_items(items, "tree")[1].session_id, "s3")
    h.assert.eq(#switcher.filter_items(items, "csv"), 2)
  end)

  h.it("resolves native, snacks, and auto picker backends safely without mandatory plugins", function()
    config.reset()
    local saved_snacks = _G.Snacks
    _G.Snacks = nil

    local backend, warned = switcher.resolve_backend("native")
    h.assert.eq(backend, "native")
    h.assert.eq(warned, false)

    backend, warned = switcher.resolve_backend("snacks")
    h.assert.eq(backend, "native")
    h.assert.eq(warned, true)

    _G.Snacks = {
      picker = {
        pick = function() end,
      },
    }
    backend, warned = switcher.resolve_backend("auto")
    h.assert.eq(backend, "snacks")
    h.assert.eq(warned, false)

    backend, warned = switcher.resolve_backend("native")
    h.assert.eq(backend, "native")
    h.assert.eq(warned, false)

    _G.Snacks = saved_snacks
    config.reset()
  end)

  h.it("integrates with Snacks picker when available and falls back to native on error", function()
    config.reset()
    local saved_snacks = _G.Snacks
    local saved_select = vim.ui.select
    local session_mod = require("specio.session")
    local orig_list = session_mod.list
    local orig_current = session_mod.current

    local focused = nil
    local s1 = mock_session({
      session_id = "s1",
      name = "a.csv",
      path = "/tmp/a.csv",
      visible = false,
      focus = function(self, opts)
        focused = { self = self, opts = opts }
        return true
      end,
    })
    session_mod.list = function()
      return { s1 }
    end
    session_mod.current = function()
      return nil
    end

    local snacks_called = false
    local formatted_chunks = nil
    _G.Snacks = {
      picker = {
        pick = function(opts)
          snacks_called = true
          formatted_chunks = opts.format(opts.items[1])
          opts.confirm({ close = function() end }, opts.items[1])
        end,
      },
    }

    switcher.open({ picker = "snacks" })
    h.assert.eq(snacks_called, true)
    h.assert.truthy(formatted_chunks ~= nil and #formatted_chunks >= 2)
    h.assert.truthy(focused ~= nil and focused.self == s1)
    h.assert.eq(focused.opts.prefer_current, true)

    -- If Snacks throws, gracefully fall back to native `vim.ui.select`.
    focused = nil
    local native_called = false
    _G.Snacks = {
      picker = {
        pick = function()
          error("simulated snacks api mismatch")
        end,
      },
    }
    vim.ui.select = function(items, _opts, cb)
      native_called = true
      cb(items[1])
    end

    switcher.open({ picker = "snacks" })
    h.assert.eq(native_called, true)
    h.assert.truthy(focused ~= nil and focused.self == s1)

    session_mod.list = orig_list
    session_mod.current = orig_current
    _G.Snacks = saved_snacks
    vim.ui.select = saved_select
    config.reset()
  end)
end)
