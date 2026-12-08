local h = require("tests.lua.harness")
local events_view = require("specio.views.events")
local highlights = require("specio.ui.highlights")

h.describe("Event Stream pure Lua logic", function()
  h.it("parses search/filter prefixes (re:, cs:) cleanly", function()
    local p1 = events_view.parse_search_input("timeout")
    h.assert.eq(p1.query, "timeout")
    h.assert.eq(p1.mode, "plain")
    h.assert.eq(p1.case_sensitive, false)

    local p2 = events_view.parse_search_input("re:cs:ERR_\\d+")
    h.assert.eq(p2.query, "ERR_\\d+")
    h.assert.eq(p2.mode, "regex")
    h.assert.eq(p2.case_sensitive, true)

    local p3 = events_view.parse_search_input("cs:re:Worker")
    h.assert.eq(p3.query, "Worker")
    h.assert.eq(p3.mode, "regex")
    h.assert.eq(p3.case_sensitive, true)
  end)

  h.it("parses severity lists with aliases and deduplication", function()
    local sevs = events_view.parse_severity_list("err, WARN, warning, fatal, invalid_tok, info")
    h.assert.eq(sevs, { "error", "warn", "fatal", "info" })

    local empty = events_view.parse_severity_list("   ")
    h.assert.eq(empty, {})
  end)

  h.it("formats active filter badges concisely", function()
    h.assert.eq(events_view.format_filter_badge({ severities = {} }), nil)
    h.assert.eq(
      events_view.format_filter_badge({ severities = { "error", "fatal" } }),
      "ERROR,FATAL"
    )
    h.assert.eq(
      events_view.format_filter_badge({
        severities = { "warn" },
        query = "timeout\\s+\\d+",
        mode = "regex",
      }),
      "WARN + /timeout\\s+\\d+/"
    )
    h.assert.eq(
      events_view.format_filter_badge({
        severities = {},
        query = "billing",
        mode = "plain",
      }),
      '"billing"'
    )
  end)

  h.it("maps every log severity to standardized SpecioLevel* highlight groups", function()
    highlights.setup()
    h.assert.eq(highlights.for_severity("trace"), "SpecioLevelTrace")
    h.assert.eq(highlights.for_severity("debug"), "SpecioLevelDebug")
    h.assert.eq(highlights.for_severity("info"), "SpecioLevelInfo")
    h.assert.eq(highlights.for_severity("warn"), "SpecioLevelWarn")
    h.assert.eq(highlights.for_severity("error"), "SpecioLevelError")
    h.assert.eq(highlights.for_severity("fatal"), "SpecioLevelFatal")
    h.assert.eq(highlights.for_severity("unknown"), "SpecioLevelUnknown")
  end)
end)
