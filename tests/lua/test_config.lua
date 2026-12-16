local h = require("tests.lua.harness")
local config = require("specio.config")

h.describe("specio.config", function()
  h.it("provides sensible defaults without setup", function()
    config.reset()
    local cfg = config.get()
    h.assert.eq(cfg.ui.layout, "current")
    h.assert.eq(cfg.ui.picker, "native")
    h.assert.eq(cfg.keymaps.workspaces, "gw")
    h.assert.eq(cfg.core.auto_install, false)
    h.assert.eq(cfg.core.log_level, "warn")
    h.assert.eq(cfg.table.freeze_header, true)
    h.assert.eq(cfg.table.row_numbers, true)
    h.assert.eq(cfg.table.overscan, 20)
  end)

  h.it("merges partial user overrides cleanly", function()
    config.reset()
    local cfg = config.setup({
      ui = { layout = "tab", picker = "native", icons = false },
      table = { max_column_width = 50 },
      keymaps = { workspaces = "gb" },
    })
    h.assert.eq(cfg.ui.layout, "tab")
    h.assert.eq(cfg.ui.picker, "native")
    h.assert.eq(cfg.ui.icons, false)
    h.assert.eq(cfg.ui.show_status, true)
    h.assert.eq(cfg.table.max_column_width, 50)
    h.assert.eq(cfg.table.min_column_width, 6)
    h.assert.eq(cfg.keymaps.workspaces, "gb")
    config.reset()
  end)

  h.it("rejects invalid configuration values with actionable errors", function()
    h.assert.errors(function()
      config.setup({ ui = { layout = "invalid_layout" } })
    end, "ui%.layout")

    h.assert.errors(function()
      config.setup({ ui = { picker = "fzf_unknown" } })
    end, "ui%.picker")

    h.assert.errors(function()
      config.setup({ core = { log_level = "verbose" } })
    end, "core%.log_level")

    h.assert.errors(function()
      config.setup({ core = { repo = "not a valid repo" } })
    end, "core%.repo")

    h.assert.errors(function()
      config.setup({ core = { version = "../evil" } })
    end, "core%.version")

    h.assert.errors(function()
      config.setup({ table = { min_column_width = 20, max_column_width = 10 } })
    end, "max_column_width")

    h.assert.errors(function()
      config.setup("not a table")
    end, "options must be a table")
    config.reset()
  end)
end)
