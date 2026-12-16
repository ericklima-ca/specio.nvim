local h = require("tests.lua.harness")
local highlights = require("specio.ui.highlights")

h.describe("specio.ui.highlights standardization", function()
  h.it("maps every data value type consistently across Table, Tree, and Inspectors", function()
    highlights.apply()

    h.assert.eq(highlights.for_value("string", "Alice"), "SpecioTypeString")
    h.assert.eq(highlights.for_value("string", '"Alice"'), "SpecioTypeString")
    h.assert.eq(highlights.for_value("string", ""), "SpecioTypeEmpty")
    h.assert.eq(highlights.for_value("string", '""'), "SpecioTypeEmpty")
    h.assert.eq(highlights.for_value("empty", ""), "SpecioTypeEmpty")

    h.assert.eq(highlights.for_value("integer", "1024"), "SpecioTypeNumber")
    h.assert.eq(highlights.for_value("float", "99.50"), "SpecioTypeFloat")
    h.assert.eq(highlights.for_value("boolean", "true"), "SpecioTypeTrue")
    h.assert.eq(highlights.for_value("boolean", "false"), "SpecioTypeFalse")
    h.assert.eq(highlights.for_value("date", "2026-12-05"), "SpecioTypeDate")
    h.assert.eq(highlights.for_value("datetime", "2026-12-05T14:00:00Z"), "SpecioTypeDate")
    h.assert.eq(highlights.for_value("null", "null"), "SpecioTypeNull")
    h.assert.eq(highlights.for_value("missing", ""), "SpecioTypeMissing")
    h.assert.eq(highlights.for_value("invalid", "err"), "SpecioTypeInvalid")

    -- Containers unify across JSON objects, arrays, and nested Table JSON cells
    h.assert.eq(highlights.for_value("object", "Object (3)"), "SpecioTypeContainer")
    h.assert.eq(highlights.for_value("array", "Array (3)"), "SpecioTypeContainer")
    h.assert.eq(highlights.for_value("json", '{"a":1}'), "SpecioTypeContainer")

    -- Verify native links remain standardized and free of hardcoded hex colors
    local str_hl = vim.api.nvim_get_hl(0, { name = "SpecioTypeString", link = true })
    h.assert.eq(str_hl.link, "Normal")
    local idx_hl = vim.api.nvim_get_hl(0, { name = "SpecioTreeIndex", link = true })
    h.assert.eq(idx_hl.link, "SpecioIndex")
    local hdr_hl = vim.api.nvim_get_hl(0, { name = "SpecioHeader", link = true })
    h.assert.eq(hdr_hl.link, "SpecioKey")
  end)

  h.it("keeps meaningful groups visible when a colorscheme clears their targets", function()
    local function link_of(name)
      return vim.api.nvim_get_hl(0, { name = name, link = true }).link
    end
    local saved = {}
    for _, g in ipairs({ "Title", "CursorLineNr", "Identifier", "Statement", "Function", "Special" }) do
      saved[g] = vim.api.nvim_get_hl(0, { name = g, link = true })
    end
    local specio_groups = { "SpecioTitle", "SpecioHeaderActive", "SpecioKey", "SpecioFormula" }
    local function reapply()
      for _, g in ipairs(specio_groups) do
        vim.cmd("highlight clear " .. g) -- as `:colorscheme` leaves them
      end
      highlights.apply()
    end
    local ok, err = pcall(function()
      reapply()
      local active = vim.api.nvim_get_hl(0, { name = "SpecioHeaderActive", link = false })
      local title = vim.api.nvim_get_hl(0, { name = "Title", link = false })
      h.assert.eq(active.fg, title.fg, "Title foreground when the colorscheme defines it")
      h.assert.eq(active.bold, true)

      -- `quiet` and `sorbet` clear Title; `lunaperche` clears Identifier and Function.
      vim.api.nvim_set_hl(0, "Title", {})
      vim.api.nvim_set_hl(0, "Identifier", {})
      vim.api.nvim_set_hl(0, "Function", {})
      vim.api.nvim_set_hl(0, "CursorLineNr", { bold = true })
      vim.api.nvim_set_hl(0, "Statement", { bold = true })
      vim.api.nvim_set_hl(0, "Special", { fg = "#00AAAA" })
      reapply()
      local fallback = vim.api.nvim_get_hl(0, { name = "SpecioHeaderActive", link = false })
      h.assert.eq(fallback.bold, true)
      h.assert.eq(link_of("SpecioKey"), "Statement")
      h.assert.eq(link_of("SpecioFormula"), "Special")
      h.assert.eq(vim.api.nvim_get_hl(0, { name = "SpecioTitle" }).bold, true, "plain bold as last resort")

      -- A user's own definition wins.
      vim.api.nvim_set_hl(0, "SpecioKey", { fg = "#123456" })
      highlights.apply()
      h.assert.eq(vim.api.nvim_get_hl(0, { name = "SpecioKey" }).fg, 0x123456)
    end)
    for g, hl in pairs(saved) do
      vim.api.nvim_set_hl(0, g, hl)
    end
    reapply()
    if not ok then
      error(err, 0)
    end
  end)

  h.it("inherits colors from both light and dark Neovim themes", function()
    local background, scheme = vim.o.background, vim.g.colors_name or "default"
    highlights.setup()
    local ok, err = xpcall(function()
      for _, value in ipairs({ "light", "dark" }) do
        vim.o.background = value
        vim.cmd.colorscheme("default")
        local function get(name)
          return vim.api.nvim_get_hl(0, { name = name, link = false })
        end
        h.assert.eq(get("SpecioTypeString"), get("Normal"))
        h.assert.eq(get("SpecioSurface"), get("NormalFloat"))
        h.assert.eq(get("SpecioActionSelected"), get("PmenuSel"))
      end
    end, debug.traceback)
    vim.o.background = background
    vim.cmd.colorscheme(scheme)
    if not ok then error(err, 0) end
  end)

  h.it("keeps analytics cards readable against transparent light and dark themes", function()
    local colors = require("specio.ui.grid.style")
    local background, scheme = vim.o.background, vim.g.colors_name or "default"
    local function get(name, attr)
      return vim.api.nvim_get_hl(0, { name = name, link = false })[attr]
    end
    local function hex(value)
      return string.format("#%06x", value)
    end
    local ok, err = xpcall(function()
      for _, theme in ipairs({
        { "dark", "#C8D3F5", "#1E2030", "#636DA0" },
        { "light", "#202330", "#F2F3F7", "#9296A5" },
      }) do
        vim.o.background = theme[1]
        vim.cmd.colorscheme("default")
        vim.api.nvim_set_hl(0, "Normal", { fg = theme[2] })
        vim.api.nvim_set_hl(0, "NormalFloat", { fg = theme[2] })
        vim.api.nvim_set_hl(0, "Pmenu", { fg = theme[2], bg = theme[3] })
        vim.api.nvim_set_hl(0, "Comment", { fg = theme[4], italic = true })
        local groups = { "SpecioAnalyticsCard", "SpecioAnalyticsHeading", "SpecioAnalyticsMuted",
          "SpecioAnalyticsEvents", "SpecioAnalyticsError", "SpecioAnalyticsWarning",
          "SpecioAnalyticsBorder", "SpecioChartGrid" }
        for _, group in ipairs(groups) do vim.cmd.highlight("clear " .. group) end
        highlights.apply()

        local card = hex(get("SpecioAnalyticsCard", "bg"))
        h.assert.truthy(colors.contrast(card, theme[3]) < 1.5, "card stays close to its surface")
        for i = 2, 6 do
          local fg = hex(get(groups[i], "fg"))
          h.assert.truthy(colors.contrast(card, fg) >= 4.5, groups[i] .. " legible on the card")
        end
        h.assert.falsy(get("SpecioAnalyticsMuted", "italic"))
        local border = colors.contrast(hex(get("SpecioAnalyticsBorder", "fg")), theme[3])
        local grid = colors.contrast(hex(get("SpecioChartGrid", "fg")), theme[3])
        h.assert.truthy(border > grid and grid > 1, "grid and borders stay quieter than text")
      end
    end, debug.traceback)
    vim.o.background = background
    vim.cmd.colorscheme(scheme)
    if not ok then error(err, 0) end
  end)
end)
