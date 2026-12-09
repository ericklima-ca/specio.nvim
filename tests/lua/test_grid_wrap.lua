-- Word wrapping for wrap-enabled cells.
local h = require("tests.lua.harness")
local wrap = require("specio.ui.grid.wrap")

h.describe("specio.ui.grid.wrap", function()
  h.it("wraps at word boundaries by display width", function()
    h.assert.eq(wrap.lines("A long sentence that has to wrap", 13), { "A long", "sentence that", "has to wrap" })
    h.assert.eq(wrap.lines("fits", 10), { "fits" })
    h.assert.eq(wrap.lines("", 5), { "" })
  end)

  h.it("keeps explicit newlines, empty lines included", function()
    h.assert.eq(wrap.lines("one\n\nthree", 10), { "one", "", "three" })
  end)

  h.it("splits words wider than the line, and text without spaces", function()
    h.assert.eq(wrap.lines("abcdefghij", 4), { "abcd", "efgh", "ij" })
    h.assert.eq(wrap.lines("数据分析报告", 5), { "数据", "分析", "报告" }, "wide characters never split")
    h.assert.eq(wrap.lines("ab 数据分析", 4), { "ab", "数据", "分析" })
    h.assert.eq(wrap.lines("e\u{301}e\u{301}e\u{301}", 2), { "e\u{301}e\u{301}", "e\u{301}" }, "combining")
  end)

  h.it("stops at max_lines", function()
    h.assert.eq(wrap.lines("a b c d e f", 1, 3), { "a", "b", "c" })
    local long = string.rep("word ", 100000)
    h.assert.eq(#wrap.lines(long, 10, 9), 9)
  end)
end)
