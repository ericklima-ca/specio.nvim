local session_mod = require("specio.session")

local M = {}

local SUBCOMMANDS = {
  "open",
  "goto",
  "table",
  "tree",
  "workbook",
  "events",
  "raw",
  "profile",
  "chart",
  "refresh",
  "close",
  "install",
  "update",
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
  return {}
end

local function switch_active_view(view_name)
  local sess = session_mod.current()
  if not sess then
    vim.notify(
      string.format("Specio: no active Specio workspace in current buffer. Open a file with :Specio first."),
      vim.log.levels.WARN
    )
    return
  end
  local ok, reason = sess:switch_view(view_name)
  if not ok then
    vim.notify("Specio: " .. reason, vim.log.levels.WARN)
  end
end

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
      vim.ui.input({ prompt = "Specio open file: ", completion = "file" }, function(path)
        if path and vim.trim(path) ~= "" then
          session_mod.open({ path = vim.trim(path) })
        end
      end)
    end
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
      if view and view.prompt_goto_row then
        view:prompt_goto_row()
      elseif view and view.prompt_goto_line then
        view:prompt_goto_line()
      end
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

  if sub == "table" or sub == "tree" or sub == "workbook" or sub == "events" or sub == "raw" then
    switch_active_view(sub)
    return
  end

  if sub == "refresh" then
    local sess = session_mod.current()
    if not sess then
      vim.notify("Specio: no active workspace to refresh", vim.log.levels.WARN)
      return
    end
    sess:refresh()
    return
  end

  if sub == "close" then
    local sess = session_mod.current()
    if sess then
      sess:close()
    else
      local all = session_mod.list()
      if #all == 0 then
        vim.notify("Specio: no active workspaces to close", vim.log.levels.INFO)
      else
        session_mod.close_all()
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
    vim.notify(
      "Specio: terminal-native charts are planned for Phase 5 (after core visualization providers).",
      vim.log.levels.INFO
    )
    return
  end

  if sub == "install" or sub == "update" then
    vim.notify(
      "Specio: prebuilt GitHub Release binary installation is planned for Phase 6. "
        .. "For now, build from source with `cd core && cargo build --release` and verify with `:checkhealth specio`.",
      vim.log.levels.INFO
    )
    return
  end

  -- Convenience fallback: treat `:Specio <existing-path>` cleanly or explain invalid subcommand
  if vim.fn.filereadable(vim.fn.expand(sub)) == 1 then
    session_mod.open({ path = sub })
    return
  end

  vim.notify(
    string.format(
      "Specio: unknown subcommand '%s'. Try :Specio, :Specio open <path>, :Specio table, :Specio raw, :Specio refresh, :Specio close.",
      sub
    ),
    vim.log.levels.WARN
  )
end

return M
