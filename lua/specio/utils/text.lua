local M = {}

---@param enabled boolean
---@return table
function M.glyphs(enabled)
  if enabled then
    return {
      rule = "─",
      sep = " · ",
      sort_asc = "▲",
      sort_desc = "▼",
      ellipsis = "…",
      missing = "∅",
      empty = '""',
      filter = "⏷",
      stale = "⚠ STALE",
      more_left = "◀",
      more_right = "▶",
      expanded = "▼",
      collapsed = "▶",
      dup_warn = "⚠ dup",
      prec_warn = "⚠ >53b",
      merge_h = "←",
      merge_v = "↑",
      merge_in = "↖",
    }
  end
  return {
    rule = "-",
    sep = " | ",
    sort_asc = "^",
    sort_desc = "v",
    ellipsis = "..",
    missing = "<missing>",
    empty = '""',
    filter = "*",
    stale = "! STALE",
    more_left = "<",
    more_right = ">",
    expanded = "v",
    collapsed = ">",
    dup_warn = "! dup",
    prec_warn = "! >53b",
    merge_h = "<",
    merge_v = "^",
    merge_in = "+",
  }
end

---@param n integer|nil
---@return string
function M.format_int(n)
  local s = tostring(math.floor(n or 0))
  local neg = ""
  if vim.startswith(s, "-") then
    neg = "-"
    s = s:sub(2)
  end
  local formatted = s:reverse():gsub("(%d%d%d)", "%1,"):reverse():gsub("^,", "")
  return neg .. formatted
end

---@param bytes integer|nil
---@return string
function M.format_bytes(bytes)
  local b = tonumber(bytes) or 0
  if b < 1024 then
    return string.format("%d B", b)
  elseif b < 1024 * 1024 then
    return string.format("%.1f KiB", b / 1024)
  elseif b < 1024 * 1024 * 1024 then
    return string.format("%.1f MiB", b / (1024 * 1024))
  end
  return string.format("%.2f GiB", b / (1024 * 1024 * 1024))
end

---Truncate a UTF-8 string cleanly to fit within `max_width` terminal display cells.
---@param str string
---@param max_width integer
---@param ellipsis string
---@return string text, boolean was_truncated
function M.truncate_display(str, max_width, ellipsis)
  if max_width <= 0 then
    return "", #str > 0
  end
  local width = vim.fn.strdisplaywidth(str)
  if width <= max_width then
    return str, false
  end

  local ell_w = vim.fn.strdisplaywidth(ellipsis)
  if max_width <= ell_w then
    return vim.fn.strcharpart(ellipsis, 0, max_width), true
  end

  local target = max_width - ell_w
  local char_count = vim.fn.strchars(str)
  -- Binary search character count to fit `target` display columns in O(log n).
  local lo, hi = 0, char_count
  while lo < hi do
    local mid = math.floor((lo + hi + 1) / 2)
    local sub = vim.fn.strcharpart(str, 0, mid)
    if vim.fn.strdisplaywidth(sub) <= target then
      lo = mid
    else
      hi = mid - 1
    end
  end
  return vim.fn.strcharpart(str, 0, lo) .. ellipsis, true
end

---Pad or truncate a string to exact terminal cell width `width`.
---@param str string
---@param width integer
---@param align "left"|"right"
---@param ellipsis string
---@param already_truncated boolean|nil
---@return string padded, boolean was_truncated
function M.fit_cell(str, width, align, ellipsis, already_truncated)
  local text = str
  local truncated = already_truncated == true
  local w = vim.fn.strdisplaywidth(text)

  if w > width then
    text, truncated = M.truncate_display(text, width, ellipsis)
    w = vim.fn.strdisplaywidth(text)
  elseif truncated and w + vim.fn.strdisplaywidth(ellipsis) <= width then
    text = text .. ellipsis
    w = vim.fn.strdisplaywidth(text)
  elseif truncated and width >= vim.fn.strdisplaywidth(ellipsis) then
    text = M.truncate_display(text .. " ", width, ellipsis)
    w = vim.fn.strdisplaywidth(text)
  end

  local pad = math.max(0, width - w)
  if align == "right" then
    return string.rep(" ", pad) .. text, truncated
  elseif align == "center" then
    local left = math.floor(pad / 2)
    local right = pad - left
    return string.rep(" ", left) .. text .. string.rep(" ", right), truncated
  end
  return text .. string.rep(" ", pad), truncated
end

---@param char string
---@param count integer
---@return string
function M.rule(char, count)
  return string.rep(char, math.max(1, count))
end

return M
