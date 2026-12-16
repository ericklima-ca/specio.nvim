-- Table view grid options (ADR-008 Delivery D): frozen columns, vertical gridlines, wrapping
-- and bounded autofit. Default rendering is covered by the render goldens.
local h = require("tests.lua.harness")
local config = require("specio.config")
local icons = require("specio.ui.icons")
local specio = require("specio")

local FIXTURE_CSV = vim.fn.fnamemodify("tests/fixtures/inventory.csv", ":p")
local NS = "specio_table_view"

local function wait_cb(fn, timeout_ms)
  local done, out_err, out_res = false, nil, nil
  fn(function(err, res)
    out_err, out_res, done = err, res, true
  end)
  h.assert.truthy(vim.wait(timeout_ms or 5000, function()
    return done
  end, 10), "async callback timed out")
  return out_res, out_err
end

local function with_table(opts, fn)
  config.reset()
  config.setup(opts or {})
  vim.o.columns = opts and opts._columns or 100
  vim.o.lines = 24
  local sess, err = wait_cb(function(done)
    specio.open({ path = FIXTURE_CSV }, done)
  end)
  h.assert.eq(err, nil)
  local tv = sess.views.table
  h.assert.truthy(vim.wait(5000, function()
    return tv.pages:has_page(0)
  end, 10), "first page")
  tv:render()
  local ok, e = xpcall(fn, debug.traceback, sess, tv)
  sess:close()
  config.reset()
  if not ok then
    error(e, 0)
  end
end

local function lines_of(sess)
  return vim.api.nvim_buf_get_lines(sess.workspace.buf, 0, -1, false)
end

local function marks(sess, hl)
  local ns = vim.api.nvim_get_namespaces()[NS]
  local n = 0
  for _, m in ipairs(vim.api.nvim_buf_get_extmarks(sess.workspace.buf, ns or -1, 0, -1, { details = true })) do
    if m[4].hl_group == hl then
      n = n + 1
    end
  end
  return n
end

h.describe("Table view grid options", function()
  h.it("keeps frozen columns on screen while the others scroll", function()
    with_table({ table = { frozen_columns = 1 }, _columns = 70 }, function(sess, tv)
      local header = lines_of(sess)[2]
      h.assert.matches(header, "SKU%s+┃ " .. icons.get("type_string") .. " Product", "SKU frozen, then the separator")
      tv:move_cols(6)
      tv:render()
      header = lines_of(sess)[2]
      h.assert.matches(header, "SKU%s+┃ ", "SKU stays")
      h.assert.falsy(header:find("Product", 1, true), "Product scrolled away")
      h.assert.matches(lines_of(sess)[3], "00101%s+┃ ", "rows keep the frozen cell")
      h.assert.truthy(marks(sess, "SpecioFrozenSeparator") > 0)
      -- Moving back into the frozen column does not scroll the others.
      local off = tv.vis_col_offset
      tv.cursor_vis_col = 0
      tv:clamp_cursor()
      h.assert.eq(tv.vis_col_offset, off)
    end)
    -- When a narrower window drops a frozen column, an unscrolled body pulls back to show it.
    with_table({ table = { frozen_columns = 2 }, _columns = 100 }, function(sess, tv)
      h.assert.matches(lines_of(sess)[2], "SKU%s+" .. icons.get("type_string") .. " Product%s+┃ " .. icons.get("type_string") .. " Category")
      tv.cursor_vis_col = 0
      vim.o.columns = 45
      tv:clamp_cursor()
      tv:render()
      h.assert.matches(lines_of(sess)[2], "SKU%s+┃ " .. icons.get("type_string") .. " Product", "dropped Product shows right after ┃")
    end)
  end)

  h.it("draws light vertical rules when table.gridlines is vertical", function()
    with_table({ table = { gridlines = "vertical" } }, function(sess)
      h.assert.matches(lines_of(sess)[3], "00101%s+│ Laptop Pro 14%s+│ ")
      h.assert.truthy(marks(sess, "SpecioGridLine") > 0)
    end)
    with_table(nil, function(sess)
      h.assert.falsy(table.concat(lines_of(sess), "\n"):find("│ Laptop", 1, true), "off by default")
    end)
  end)

  h.it("wraps long text when table.wrap is on, moving by logical row", function()
    with_table({ table = { wrap = true } }, function(sess, tv)
      tv.col_widths[1] = 6 -- Product
      tv:clamp_cursor()
      tv:render()
      local lines = lines_of(sess)
      h.assert.matches(lines[3], "^%s+1  00101%s+Laptop ")
      h.assert.matches(lines[4], "^%s+Pro 14 ", "the rest of 'Laptop Pro 14' on the next line")
      h.assert.eq(tv:_row_lines(0, (tv:_shown_tracks(tv:visible_columns(), 100))), 2)
      tv:move_rows(1)
      h.assert.eq(tv.cursor_row, 1)
      h.assert.eq(vim.api.nvim_win_get_cursor(sess.workspace.win)[1], 5, "row 2 starts after row 1's two lines")
    end)
  end)

  h.it("fits columns to their header and loaded text, within bounds", function()
    with_table(nil, function(_, tv)
      tv.cursor_vis_col = 1 -- Product
      tv:autofit(false)
      h.assert.eq(tv.col_widths[1], #"Mechanical Keyboard")
      h.assert.eq(tv:autofit(true) > 1, true, "every column on screen")
      h.assert.eq(tv.col_widths[0], math.max(config.get().table.min_column_width, 5), "SKU: header or values")
    end)
  end)

  h.it("labels columns by their inferred type in each icon style", function()
    for _, style in ipairs({ "unicode", "nerd", "ascii" }) do
      with_table({ ui = { icon_style = style }, _columns = 120 }, function(sess)
        local header = lines_of(sess)[2]
        for name, kind in pairs({ SKU = "string", Stock = "integer", Price = "float", Active = "boolean" }) do
          h.assert.truthy(header:find(icons.get("type_" .. kind) .. " " .. name, 1, true),
            style .. " header for " .. name)
        end
        h.assert.truthy(marks(sess, "SpecioColumnType") >= 4)
      end)
    end
    with_table({ ui = { icons = false } }, function(sess)
      h.assert.eq(marks(sess, "SpecioColumnType"), 0)
    end)
  end)

  h.it("keeps sort and filter markers when the inferred type icon would crowd the header", function()
    with_table({ _columns = 120 }, function(sess, tv)
      local _, sort_err = wait_cb(function(done)
        tv:set_sort({ { column = 3, direction = "desc", nulls = "last" } }, done)
      end)
      h.assert.eq(sort_err, nil)
      local _, filter_err = wait_cb(function(done)
        tv:set_filters({ combinator = "and", filters = { { column = 3, op = "gte", value = "10" } } }, done)
      end)
      h.assert.eq(filter_err, nil)
      tv.col_widths[3] = 6
      tv:render()
      local header = lines_of(sess)[3]
      h.assert.truthy(header:find("▼ ⏷", 1, true))
      h.assert.falsy(header:find("# S", 1, true))
    end)
  end)

  h.it("rejects invalid options", function()
    h.assert.falsy(pcall(config.setup, { table = { gridlines = "both" } }))
    h.assert.falsy(pcall(config.setup, { table = { frozen_columns = -1 } }))
    h.assert.falsy(pcall(config.setup, { table = { wrap = "yes" } }))
    config.reset()
  end)
end)
