local session_mod = require("specio.session")
local registry = require("specio.actions.registry")
local context = require("specio.actions.context")

local M = {}

local SUBCOMMANDS = {
  "open",
  "actions",
  "switch",
  "workspaces",
  "goto",
  "table",
  "tree",
  "workbook",
  "events",
  "analytics",
  "raw",
  "profile",
  "chart",
  "refresh",
  "close",
  "install",
  "update",
  -- Workbook viewer overrides (source and compact views; the file never changes)
  "freeze",
  "unfreeze",
  "autofit",
  "wrap",
  "gridlines",
  "hidden",
  "presentation",
  "reset-view",
}

local ARGS = {
  chart = { "overview", "volume", "severity", "metric", "histogram", "fields", "heatmap", "errors" },
  close = { "all" },
  install = { "latest" },
  update = { "latest" },
  autofit = { "all" },
  wrap = { "toggle", "on", "off" },
  gridlines = { "toggle", "on", "off" },
  hidden = { "toggle", "on", "off" },
  presentation = { "source", "compact", "semantic" },
}

function M.complete(arg_lead, cmd_line)
  local parts = vim.split(cmd_line, "%s+", { trimempty = true })
  if #parts <= 1 or (#parts == 2 and not cmd_line:match("%s$")) then
    return vim.tbl_filter(function(cmd)
      return vim.startswith(cmd, arg_lead)
    end, SUBCOMMANDS)
  end
  if parts[2] == "open" then
    return vim.fn.getcompletion(arg_lead, "file")
  end
  if parts[2] == "switch" or parts[2] == "workspaces" or parts[2] == "list" then
    local names = {}
    local seen = {}
    for _, s in ipairs(session_mod.list()) do
      local n = s.name or ""
      if n ~= "" and not seen[n] and vim.startswith(n:lower(), arg_lead:lower()) then
        seen[n] = true
        table.insert(names, n)
      end
    end
    return names
  end
  local choices = ARGS[parts[2]]
  if choices then
    return vim.tbl_filter(function(c)
      return vim.startswith(c, arg_lead)
    end, choices)
  end
  return {}
end

---The active Workbook action context, or nil with a warning.
local function active_workbook()
  local ctx = context.current()
  if ctx.view ~= "workbook" or not ctx.controller then
    vim.notify("Specio: this command works in the Workbook view", vim.log.levels.WARN)
    return nil
  end
  return ctx
end

---"on" / "off" / "toggle" (or nothing) as true / false / nil.
local function switch_arg(arg)
  if arg == "on" then
    return true, true
  elseif arg == "off" then
    return false, true
  elseif arg == nil or arg == "" or arg == "toggle" then
    return nil, true
  end
  vim.notify("Specio: expected on, off or toggle", vim.log.levels.WARN)
  return nil, false
end

local WORKBOOK_COMMANDS = {
  freeze = function(ctx, arg)
    registry.get("freeze").execute(ctx, arg)
  end,
  unfreeze = function(ctx)
    registry.get("unfreeze").execute(ctx)
  end,
  autofit = function(ctx, arg)
    if arg ~= nil and arg ~= "" and arg ~= "all" then
      vim.notify("Specio: :Specio autofit [all]", vim.log.levels.WARN)
      return
    end
    registry.get(arg == "all" and "autofit_all" or "autofit").execute(ctx)
  end,
  wrap = function(ctx, arg)
    local on, ok = switch_arg(arg)
    if ok then
      registry.get("toggle_wrap").execute(ctx, on)
    end
  end,
  gridlines = function(ctx, arg)
    local on, ok = switch_arg(arg)
    if ok then
      registry.get("gridlines").execute(ctx, on)
    end
  end,
  hidden = function(ctx, arg)
    local on, ok = switch_arg(arg)
    if not ok then
      return
    end
    if not ctx.controller:_absolute() then
      vim.notify("Specio: hidden cells need the source or compact view", vim.log.levels.WARN)
      return
    end
    registry.get("toggle_hidden").execute(ctx, on)
  end,
  presentation = function(ctx, arg)
    if not arg or arg == "" then
      vim.notify("Specio: presentation is " .. ctx.controller:presentation(), vim.log.levels.INFO)
      return
    end
    local action = registry.get("presentation." .. arg)
    if action then
      action.execute(ctx)
    else
      ctx.controller:set_presentation(arg)
    end
  end,
  ["reset-view"] = function(ctx)
    registry.get("reset_view").execute(ctx)
  end,
}

function M.execute(cmd_opts)
  local args = cmd_opts.fargs or {}
  local sub = args[1]

  if not sub or sub == "" then
    -- If already inside a Specio session, stay; otherwise inspect current buffer/file.
    if session_mod.current() then
      vim.notify("Specio: workspace is already active in this buffer", vim.log.levels.INFO)
      return
    end
    session_mod.open({})
    return
  end

  if sub == "open" then
    local target = args[2]
    if target and target ~= "" then
      session_mod.open({ path = target })
    else
      registry.get("open").execute(context.current())
    end
    return
  end

  if sub == "switch" or sub == "workspaces" or sub == "list" then
    local query = #args >= 2 and table.concat(args, " ", 2) or nil
    registry.get("switch").execute(context.current(), query)
    return
  end

  if sub == "actions" then
    require("specio.ui.palette").open()
    return
  end

  if sub == "goto" then
    local sess = session_mod.current()
    if not sess then
      vim.notify("Specio: no active workspace in current buffer", vim.log.levels.WARN)
      return
    end
    local view = sess.views[sess.active_view]
    local target = args[2]
    if not target or target == "" then
      registry.run(registry.get("goto_row"), context.current())
      return
    end
    if view and view.jump_to_ref then
      view:jump_to_ref(target)
      return
    end
    local num = tonumber((target:gsub(",", "")))
    if not num or num ~= math.floor(num) or num < 1 then
      vim.notify("Specio: :Specio goto expects a positive line/row number", vim.log.levels.WARN)
      return
    end
    if view and view.jump_to_row then
      view:jump_to_row(num - 1)
    elseif view and view.jump_to_line then
      view:jump_to_line(num - 1)
    end
    return
  end

  if WORKBOOK_COMMANDS[sub] then
    local ctx = active_workbook()
    if ctx then
      WORKBOOK_COMMANDS[sub](ctx, args[2])
    end
    return
  end

  if sub == "table" or sub == "tree" or sub == "workbook" or sub == "events" or sub == "analytics" or sub == "raw" then
    local ctx = context.current()
    if ctx.session then
      registry.switch_view(ctx, sub)
    else
      vim.notify("Specio: no active workspace. Open a file with :Specio first.", vim.log.levels.WARN)
    end
    return
  end

  if sub == "refresh" then
    if not registry.run(registry.get("refresh"), context.current()) then
      vim.notify("Specio: no active workspace to refresh", vim.log.levels.WARN)
    end
    return
  end

  if sub == "close" then
    if args[2] == "all" then
      local all = session_mod.list()
      if #all == 0 then
        vim.notify("Specio: no active workspaces to close", vim.log.levels.INFO)
      else
        session_mod.close_all()
      end
      return
    end
    if args[2] then
      vim.notify("Specio: use :Specio close or :Specio close all", vim.log.levels.WARN)
    else
      local ctx = context.current()
      if ctx.session then
        registry.get("close").execute(ctx)
      else
        vim.notify("Specio: no active workspace to close. Use :Specio close all to close every workspace.", vim.log.levels.INFO)
      end
    end
    return
  end

  if sub == "profile" then
    vim.notify(
      "Specio: column statistical profiling is planned for Phase 5 (after core visualization providers).",
      vim.log.levels.INFO
    )
    return
  end

  if sub == "chart" then
    local ctx = context.current()
    local mode = args[2] or "overview"
    if not vim.tbl_contains(ARGS.chart, mode) then
      vim.notify("Specio: unknown chart " .. mode, vim.log.levels.WARN)
    elseif not ctx.session or not vim.tbl_contains(ctx.session.available_views, "analytics") then
      vim.notify("Specio: log charts are available in log and JSONL workspaces with an analytics-capable core",
        vim.log.levels.INFO)
    else
      registry.open_chart(ctx, mode)
    end
    return
  end

  if sub == "install" or sub == "update" then
    local installer = require("specio.core.installer")
    local is_headless = #vim.api.nvim_list_uis() == 0
    local version = args[2]
    local opts = {
      version = (version and version ~= "") and version or nil,
      sync = is_headless,
    }
    if sub == "update" then
      installer.update(opts)
    else
      installer.install(opts)
    end
    return
  end

  -- Convenience fallback: treat `:Specio <existing-path>` cleanly or explain invalid subcommand
  if vim.fn.filereadable(vim.fn.expand(sub)) == 1 then
    session_mod.open({ path = sub })
    return
  end

  vim.notify(
    string.format(
      "Specio: unknown subcommand '%s'. Try :Specio actions, :Specio open <path>, :Specio switch, :Specio table, :Specio raw, :Specio refresh, :Specio close.",
      sub
    ),
    vim.log.levels.WARN
  )
end

return M
