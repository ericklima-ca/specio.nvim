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

  h.it("uses Specio's selector even with an earlier picker preference", function()
    local session_mod = require("specio.session")
    local modal = require("specio.ui.modal")
    local original = { select = modal.select, list = session_mod.list, current = session_mod.current }
    local focused
    local session = mock_session({
      name = "demo.csv",
      focus = function(self, opts) focused = { self = self, opts = opts } end,
    })
    config.setup({ ui = { picker = "snacks" } })
    session_mod.list = function() return { session } end
    session_mod.current = function() return nil end

    local ok, err = xpcall(function()
      modal.select = function(items, opts, confirm)
        h.assert.eq(items[1].session, session)
        h.assert.eq(opts.title, "Specio Workspaces")
        h.assert.eq(opts.format_entry(items[1]).icon, "table")
        confirm(items[1])
        h.assert.eq(focused.opts.prefer_current, true)
        opts.keys["<C-v>"](items[1])
        h.assert.eq(focused, {
          self = session,
          opts = { layout = "vsplit", prefer_current = false, force_layout = true },
        })
      end
      switcher.open({ picker = "telescope" })
      h.assert.truthy(focused)
    end, debug.traceback)
    modal.select, session_mod.list, session_mod.current = original.select, original.list, original.current
    config.reset()
    if not ok then error(err, 0) end
  end)
end)
