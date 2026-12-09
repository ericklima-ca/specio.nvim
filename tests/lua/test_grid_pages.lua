local h = require("tests.lua.harness")
local pages_mod = require("specio.ui.grid.pages")

---A `fetch` that records requests and answers only when told to.
local function recorder()
  local rec = { requests = {} }
  rec.fetch = function(req, done)
    rec.requests[#rec.requests + 1] = { req = req, done = done }
  end
  return rec
end

---A payload of `n` rows for `req`, with cells named "r<row>c<col>" and one per-row field.
local function payload_for(req, n)
  local rows = {}
  for i = 1, n or req.row_limit do
    local row = req.row_offset + i - 1
    local cells = {}
    for j = 1, req.col_limit do
      cells[j] = { display = string.format("r%dc%d", row, req.col_offset + j - 1) }
    end
    rows[i] = { abs_row = row, cells = cells }
  end
  return { row_offset = req.row_offset, col_offset = req.col_offset, rows = rows }
end

h.describe("specio.ui.grid.pages", function()
  h.it("requests each missing (page, window) once and sizes the last window", function()
    local p = pages_mod.new({ page_size = 10, window = 4, max_pages = 8 })
    local rec = recorder()
    p:ensure(5, 25, { 0, 2 }, 10, rec.fetch)
    h.assert.eq(#rec.requests, 6, "pages 0..2 x windows 0 and 2")
    local function req(row, col, limit)
      return { row_offset = row, row_limit = 10, col_offset = col, col_limit = limit }
    end
    h.assert.eq(rec.requests[1].req, req(0, 0, 4))
    h.assert.eq(rec.requests[2].req, req(0, 8, 2), "the last window asks only for what exists")
    h.assert.falsy(p:is_idle())

    p:ensure(5, 25, { 0, 2 }, 10, rec.fetch)
    h.assert.eq(#rec.requests, 6, "in-flight pairs are not requested again")

    for _, r in ipairs(rec.requests) do
      h.assert.truthy(r.done(payload_for(r.req)))
    end
    h.assert.truthy(p:is_idle())
    p:ensure(5, 25, { 0, 2 }, 10, rec.fetch)
    h.assert.eq(#rec.requests, 6, "cached pairs are not requested again")
  end)

  h.it("merges windows into the same rows at their own column index", function()
    local p = pages_mod.new({ page_size = 10, window = 4, max_pages = 8 })
    local rec = recorder()
    p:ensure(0, 9, { 1, 0 }, 8, rec.fetch)
    rec.requests[1].done(payload_for(rec.requests[1].req)) -- window 1 first
    h.assert.truthy(p:is_loaded(3, 5))
    h.assert.falsy(p:is_loaded(3, 2))
    h.assert.eq(p:cell(3, 2), nil)
    rec.requests[2].done(payload_for(rec.requests[2].req))

    h.assert.eq(p:cell(3, 3).display, "r3c3", "last column of window 0")
    h.assert.eq(p:cell(3, 4).display, "r3c4", "first column of window 1")
    h.assert.eq(p:row(3).abs_row, 3, "per-row fields are kept")
    h.assert.eq(p:row(3).cells[8].display, "r3c7")
    h.assert.truthy(p:has_page(0))
    h.assert.eq(p:row(12), nil)
  end)

  h.it("drops windows that are no longer requested from every page", function()
    local p = pages_mod.new({ page_size = 10, window = 4, max_pages = 8 })
    local rec = recorder()
    p:ensure(0, 19, { 0, 1 }, 8, rec.fetch)
    for _, r in ipairs(rec.requests) do
      r.done(payload_for(r.req))
    end
    p:ensure(0, 19, { 1 }, 8, rec.fetch)
    h.assert.eq(#rec.requests, 4, "window 1 is still cached")
    for _, row in ipairs({ 0, 15 }) do
      h.assert.falsy(p:is_loaded(row, 0))
      h.assert.eq(p:cell(row, 0), nil)
      h.assert.eq(p:cell(row, 3), nil)
      h.assert.eq(p:cell(row, 4).display, string.format("r%dc4", row))
    end
  end)

  h.it("evicts the least recently filled page beyond max_pages", function()
    local p = pages_mod.new({ page_size = 10, window = 4, max_pages = 2 })
    local rec = recorder()
    for page = 0, 2 do
      p:ensure(page * 10, page * 10, { 0 }, 4, rec.fetch)
      local r = rec.requests[#rec.requests]
      r.done(payload_for(r.req))
    end
    h.assert.falsy(p:has_page(0))
    h.assert.truthy(p:has_page(1))
    h.assert.truthy(p:has_page(2))
  end)

  h.it("ignores responses to requests made before clear()", function()
    local p = pages_mod.new({ page_size = 10, window = 4, max_pages = 8 })
    local rec = recorder()
    p:ensure(0, 9, { 0 }, 4, rec.fetch)
    local old = rec.requests[1]
    p:clear()
    h.assert.truthy(p:is_idle())

    p:ensure(0, 9, { 0 }, 4, rec.fetch)
    h.assert.eq(#rec.requests, 2, "the page is requested again after clear()")
    h.assert.falsy(old.done(payload_for(old.req)), "the stale response is refused")
    h.assert.falsy(p:has_page(0), "and not cached")
    h.assert.falsy(p:is_idle(), "nor does it clear the newer request's in-flight mark")

    h.assert.truthy(rec.requests[2].done(nil), "a failed request is still current")
    h.assert.truthy(p:is_idle())
    p:ensure(0, 9, { 0 }, 4, rec.fetch)
    h.assert.eq(#rec.requests, 3, "a failed request is retried on the next ensure")
  end)

  h.it("never evicts pinned pages", function()
    local p = pages_mod.new({ page_size = 10, window = 4, max_pages = 2 })
    p:pin(0, 5)
    for first = 0, 40, 10 do
      local rec = recorder()
      p:ensure(first, first + 9, { 0 }, 4, rec.fetch)
      for _, r in ipairs(rec.requests) do
        r.done(payload_for(r.req))
      end
    end
    h.assert.truthy(p:row(0) ~= nil, "the pinned page survived")
    h.assert.truthy(p:row(40) ~= nil)
    h.assert.eq(p:row(20), nil, "unpinned pages were evicted")
    p:pin(nil, nil)
    local rec = recorder()
    p:ensure(50, 59, { 0 }, 4, rec.fetch)
    rec.requests[1].done(payload_for(rec.requests[1].req))
    h.assert.eq(p:row(0), nil, "unpinned, it ages out like any page")
  end)
end)
