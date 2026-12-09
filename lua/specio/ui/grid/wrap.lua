-- Word wrapping by display width for wrap-enabled cells (ADR-009, design §7.4).
--
-- Explicit newlines start new lines. Words are kept whole when they fit; a word wider than
-- the line is split by characters, which is also how text without spaces (CJK) wraps.
-- Widths are display cells, so wide and combining characters are measured correctly.

local M = {}

local function dwidth(s)
  if not s:find("[\128-\255]") then
    return #s
  end
  return vim.fn.strdisplaywidth(s)
end

---Characters of `s` with their display widths.
---@return string[] chars, integer[] widths
local function chars_of(s)
  local chars, widths = {}, {}
  if not s:find("[\128-\255]") then
    for i = 1, #s do
      chars[i], widths[i] = s:sub(i, i), 1
    end
    return chars, widths
  end
  -- `\zs` splits by screen character, keeping combining marks with their base.
  for k, ch in ipairs(vim.fn.split(s, "\\zs")) do
    chars[k] = ch
    widths[k] = vim.fn.strdisplaywidth(ch)
  end
  return chars, widths
end

---Wrap `text` into lines of at most `width` display cells.
---@param text string may contain "\n"
---@param width integer
---@param max_lines integer|nil stop after this many lines
---@return string[] lines (at least one)
function M.lines(text, width, max_lines)
  width = math.max(1, width)
  max_lines = max_lines or math.huge
  local out = {}
  local function emit(line)
    if #out < max_lines then
      out[#out + 1] = (line:gsub("%s+$", ""))
    end
  end
  for paragraph in (text .. "\n"):gmatch("(.-)\n") do
    if #out >= max_lines then
      break
    end
    local line, lw = "", 0
    for word in paragraph:gmatch("%S+") do
      local ww = dwidth(word)
      if lw > 0 and lw + 1 + ww <= width then
        line, lw = line .. " " .. word, lw + 1 + ww
      elseif lw == 0 and ww <= width then
        line, lw = word, ww
      else
        if lw > 0 then
          emit(line)
          line, lw = "", 0
        end
        if ww <= width then
          line, lw = word, ww
        else
          -- Split a word wider than the line by characters.
          local chars, widths = chars_of(word)
          for k, ch in ipairs(chars) do
            local cw = widths[k]
            if lw > 0 and lw + cw > width then
              emit(line)
              line, lw = "", 0
            end
            line, lw = line .. ch, lw + cw
          end
        end
      end
      if #out >= max_lines then
        break
      end
    end
    emit(line)
  end
  if #out == 0 then
    out[1] = ""
  end
  return out
end

return M
