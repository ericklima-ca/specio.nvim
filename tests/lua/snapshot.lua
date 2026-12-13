-- Render snapshot ("golden") helpers for Specio views in headless Neovim.
--
-- A snapshot is the exact buffer text plus a normalized list of every extmark highlight in the
-- view's namespace, the cursor position and the window view. Goldens pin today's rendering so
-- refactors (ADR-008, Delivery A) can prove that output is unchanged byte for byte.
--
-- Goldens live in `tests/goldens/<name>.golden`. To create or update them deliberately:
--   SPECIO_UPDATE_GOLDENS=1 ./scripts/test_nvim.sh tests/integration/test_render_goldens.lua
-- Without that variable a missing or different golden fails the test.

local M = {}

M.GOLDEN_DIR = "tests/goldens"
local MAX_REPORTED_DIFFS = 25

---Set a deterministic editor geometry and the options that affect rendering.
---@param cols integer
---@param lines integer
function M.set_editor_size(cols, lines)
  vim.o.showtabline = 1
  vim.o.laststatus = 2
  vim.o.cmdheight = 1
  vim.o.ambiwidth = "single"
  vim.o.columns = cols
  vim.o.lines = lines
end

---@param ns_name string
---@return integer
local function namespace_id(ns_name)
  local ns = vim.api.nvim_get_namespaces()[ns_name]
  assert(ns, "unknown extmark namespace: " .. ns_name)
  return ns
end

---Serialize the current render of a Specio view.
---@param workspace table { buf, win }
---@param ns_name string extmark namespace of the view (e.g. "specio_workbook_view")
---@return string
function M.capture(workspace, ns_name)
  local buf, win = workspace.buf, workspace.win
  assert(buf and vim.api.nvim_buf_is_valid(buf), "snapshot: invalid workspace buffer")
  assert(win and vim.api.nvim_win_is_valid(win), "snapshot: invalid workspace window")

  local out = {}
  local function add(s)
    out[#out + 1] = s
  end

  add(string.format(
    "editor %dx%d  window %dx%d",
    vim.o.columns,
    vim.o.lines,
    vim.api.nvim_win_get_width(win),
    vim.api.nvim_win_get_height(win)
  ))

  add("-- lines --")
  for i, line in ipairs(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) do
    -- Bracket each line so trailing whitespace differences are visible in diffs.
    add(string.format("%3d|%s|", i, line))
  end

  add("-- marks (line start-end group priority) --")
  local marks = {}
  local ns = namespace_id(ns_name)
  local extmarks = vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, { details = true })
  for _, m in ipairs(extmarks) do
    local row, col, d = m[2], m[3], m[4]
    local hl = d.hl_group
    if type(hl) == "number" then
      hl = vim.fn.synIDattr(hl, "name")
    end
    local end_row = d.end_row or row
    local span
    if end_row == row then
      span = string.format("%3d %3d-%-3d", row + 1, col, d.end_col or col)
    else
      span = string.format("%3d %3d-%d:%d", row + 1, col, end_row + 1, d.end_col or col)
    end
    marks[#marks + 1] = {
      key = { row, col, end_row, d.end_col or col, d.priority or 0, tostring(hl) },
      text = string.format("%s %s p%d", span, tostring(hl), d.priority or 0),
    }
  end
  table.sort(marks, function(a, b)
    for i = 1, #a.key do
      if a.key[i] ~= b.key[i] then
        return a.key[i] < b.key[i]
      end
    end
    return false
  end)
  for _, m in ipairs(marks) do
    add(m.text)
  end

  local cursor = vim.api.nvim_win_get_cursor(win)
  local view = vim.api.nvim_win_call(win, vim.fn.winsaveview)
  add("-- cursor --")
  add(string.format(
    "line %d col %d  topline %d leftcol %d",
    cursor[1],
    cursor[2],
    view.topline,
    view.leftcol
  ))
  return table.concat(out, "\n") .. "\n"
end

---@param path string
---@return string|nil
local function read_file(path)
  local f = io.open(path, "rb")
  if not f then
    return nil
  end
  local s = f:read("*a")
  f:close()
  return s
end

---@param path string
---@param content string
local function write_file(path, content)
  vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p")
  local f = assert(io.open(path, "wb"))
  f:write(content)
  f:close()
end

---@param expected string
---@param actual string
---@return string
local function describe_diff(expected, actual)
  local e = vim.split(expected, "\n", { plain = true })
  local a = vim.split(actual, "\n", { plain = true })
  local report = {}
  local shown = 0
  for i = 1, math.max(#e, #a) do
    if e[i] ~= a[i] then
      shown = shown + 1
      if shown <= MAX_REPORTED_DIFFS then
        report[#report + 1] =
          string.format("  @%d\n    - %s\n    + %s", i, e[i] or "<eof>", a[i] or "<eof>")
      end
    end
  end
  if shown > MAX_REPORTED_DIFFS then
    report[#report + 1] = string.format("  ... %d more differing lines", shown - MAX_REPORTED_DIFFS)
  end
  return table.concat(report, "\n")
end

---Compare `actual` with the stored golden `name`, or write it when SPECIO_UPDATE_GOLDENS=1.
---@param name string relative golden name without extension (e.g. "workbook/sales_80x24")
---@param actual string
function M.assert_golden(name, actual)
  local path = string.format("%s/%s.golden", M.GOLDEN_DIR, name)
  if os.getenv("SPECIO_UPDATE_GOLDENS") == "1" then
    write_file(path, actual)
    return
  end
  local expected = read_file(path)
  if expected == nil then
    error(
      string.format(
        "golden '%s' does not exist; create it deliberately with "
          .. "SPECIO_UPDATE_GOLDENS=1 and review it",
        path
      ),
      2
    )
  end
  if expected ~= actual then
    local diff = describe_diff(expected, actual)
    error(string.format("render differs from golden '%s':\n%s", path, diff), 2)
  end
end

return M
