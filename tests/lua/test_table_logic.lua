local h = require("tests.lua.harness")
local table_view_mod = require("specio.views.table")

h.describe("specio.views.table pure helpers", function()
  h.it("parses search prefixes (re:, cs:, col:) cleanly", function()
    local p1 = table_view_mod.parse_search_input("laptop", 2)
    h.assert.eq(p1.query, "laptop")
    h.assert.eq(p1.mode, "plain")
    h.assert.eq(p1.case_sensitive, false)
    h.assert.eq(p1.column, nil)

    local p2 = table_view_mod.parse_search_input("re:cs:col:^001", 3)
    h.assert.eq(p2.query, "^001")
    h.assert.eq(p2.mode, "regex")
    h.assert.eq(p2.case_sensitive, true)
    h.assert.eq(p2.column, 3)
  end)

  h.it("rejects stale viewport responses when revisions advance", function()
    local mock_session = {
      session_id = "s-test",
      name = "mock.csv",
      source_revision = 1,
      view_revision = 2,
      active_view = "table",
      closed = false,
      table_meta = {
        total_rows = 10,
        filtered_rows = 10,
        total_cols = 2,
        columns = {
          { index = 0, name = "a", inferred_type = "integer", suggested_width = 8 },
          { index = 1, name = "b", inferred_type = "string", suggested_width = 12 },
        },
      },
      client = {
        request = function(_, _, _, cb)
          -- Simulate stale response arriving with old view_revision = 1
          cb(nil, {
            session_id = "s-test",
            source_revision = 1,
            view_revision = 1,
            row_offset = 0,
            rows = { { view_index = 0, cells = {} } },
          })
        end,
      },
    }

    local view = table_view_mod.new(mock_session)
    view:ensure_viewport_loaded()
    h.assert.eq(view.pages:has_page(0), false, "stale revision response must be discarded")
  end)
end)
