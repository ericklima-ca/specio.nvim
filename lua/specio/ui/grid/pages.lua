---Two-dimensional page cache for virtualized grids (ADR-009, design §6).
---
---Rows are cached in pages of `page_size` rows. specio-core returns at most `window` columns
---per request, so each page is filled one column window at a time and its rows hold cells at
---their own 0-based column index (`row.cells[col + 1]`), whichever window brought them.
---
---Pages are evicted least recently filled first beyond `max_pages`. Column windows a caller no
---longer needs are dropped from every page, so memory stays bounded by the screen however far
---one scrolls across a wide sheet. `clear()` starts a new generation: responses to requests made
---before it are ignored and cannot clear the in-flight mark of a newer request.
---
---This module performs no I/O. Callers pass a `fetch` function that issues the actual request.
local M = {}

---@class specio.grid.PageRequest
---@field row_offset integer first row of the page
---@field row_limit integer rows per page
---@field col_offset integer first column of the window
---@field col_limit integer columns in the window (at least 1)

---@class specio.grid.PagePayload
---@field row_offset integer
---@field col_offset? integer defaults to 0
---@field rows table[] rows with a `cells` array for this window, plus any per-row fields

---@alias specio.grid.PageDone fun(payload: specio.grid.PagePayload|nil): boolean

---@class specio.grid.Pages
---@field page_size integer
---@field window integer
---@field max_pages integer
local Pages = {}
Pages.__index = Pages

---@param opts { page_size: integer, window: integer, max_pages: integer }
---@return specio.grid.Pages
function M.new(opts)
  local self = setmetatable({
    page_size = opts.page_size,
    window = opts.window,
    max_pages = opts.max_pages,
    generation = 0,
    pinned = {}, -- [page_idx] = true, never evicted
  }, Pages)
  self:clear()
  return self
end

---Forget every cached page and every pending request.
function Pages:clear()
  self.pages = {} -- [page_idx] = { row_offset, rows, windows = { [window] = true } }
  self.order = {} -- page indices, least recently filled first
  self.in_flight = {} -- ["page:window"] = true
  self.generation = self.generation + 1
end

---@param row integer
---@return integer
function Pages:page_of(row)
  return math.floor(row / self.page_size)
end

---@param col integer
---@return integer
function Pages:window_of(col)
  return math.floor(col / self.window)
end

---@return boolean true when some row page has arrived for `page_idx`
function Pages:has_page(page_idx)
  return self.pages[page_idx] ~= nil
end

---@return boolean true when no request is pending
function Pages:is_idle()
  return next(self.in_flight) == nil
end

---@param row integer
---@return table|nil the cached row, or nil if its page has not arrived
function Pages:row(row)
  local page = self.pages[self:page_of(row)]
  if not page then
    return nil
  end
  return page.rows[row - page.row_offset + 1]
end

---@return any|nil the cached cell at (`row`, `col`), or nil if not loaded
function Pages:cell(row, col)
  local r = self:row(row)
  return r and r.cells[col + 1] or nil
end

---@return boolean true when the column window holding `col` is cached for `row`'s page
function Pages:is_loaded(row, col)
  local page = self.pages[self:page_of(row)]
  return page ~= nil and page.windows[self:window_of(col)] == true
end

---Merge one column window of a response into page `page_idx`.
---@param page_idx integer
---@param payload specio.grid.PagePayload
function Pages:put(page_idx, payload)
  local col_off = payload.col_offset or 0
  local page = self.pages[page_idx]
  if not page then
    page = { row_offset = payload.row_offset, rows = {}, windows = {} }
    self.pages[page_idx] = page
  end
  for i, row in ipairs(payload.rows or {}) do
    local target = page.rows[i]
    if not target then
      target = { cells = {} }
      for k, v in pairs(row) do
        if k ~= "cells" then
          target[k] = v
        end
      end
      page.rows[i] = target
    end
    for j, cell in ipairs(row.cells or {}) do
      target.cells[col_off + j] = cell
    end
  end
  page.windows[self:window_of(col_off)] = true

  for i = #self.order, 1, -1 do
    if self.order[i] == page_idx then
      table.remove(self.order, i)
      break
    end
  end
  table.insert(self.order, page_idx)
  while #self.order > self.max_pages do
    -- Pinned pages (frozen rows) stay; the oldest other page goes.
    local victim
    for i, p in ipairs(self.order) do
      if not self.pinned[p] then
        victim = i
        break
      end
    end
    if not victim then
      break
    end
    self.pages[table.remove(self.order, victim)] = nil
  end
end

---Keep the pages holding rows `first_row`..`last_row` cached whatever else is loaded, for
---frozen rows that stay on screen while the body scrolls. Replaces earlier pins; nil unpins.
---@param first_row integer|nil
---@param last_row integer|nil
function Pages:pin(first_row, last_row)
  self.pinned = {}
  if first_row and last_row and last_row >= first_row then
    for p = self:page_of(first_row), self:page_of(last_row) do
      self.pinned[p] = true
    end
  end
end

---Drop every cached column window that is not in `keep`.
---@param keep table<integer, boolean>
function Pages:prune(keep)
  for _, page in pairs(self.pages) do
    for w in pairs(page.windows) do
      if not keep[w] then
        page.windows[w] = nil
        for _, row in ipairs(page.rows) do
          for c = w * self.window + 1, (w + 1) * self.window do
            row.cells[c] = nil
          end
        end
      end
    end
  end
end

---Keep only `windows` cached, and request every (page, window) pair covering rows
---`first_row`..`last_row` that is neither cached nor already requested.
---
---`fetch(req, done)` must call `done(payload)` exactly once, with nil on failure or for a
---response it rejects. `done` returns false when the request was made before a `clear()`; the
---caller must then ignore the response entirely.
---@param first_row integer
---@param last_row integer
---@param windows integer[] column windows to hold, e.g. those on screen
---@param col_count integer total columns, so the last window asks for no more than exist
---@param fetch fun(req: specio.grid.PageRequest, done: specio.grid.PageDone)
function Pages:ensure(first_row, last_row, windows, col_count, fetch)
  local keep = {}
  for _, w in ipairs(windows) do
    keep[w] = true
  end
  self:prune(keep)

  for page_idx = self:page_of(first_row), self:page_of(last_row) do
    for _, w in ipairs(windows) do
      local page = self.pages[page_idx]
      local key = string.format("%d:%d", page_idx, w)
      if not (page and page.windows[w]) and not self.in_flight[key] then
        self.in_flight[key] = true
        local generation = self.generation
        local col_offset = w * self.window
        fetch({
          row_offset = page_idx * self.page_size,
          row_limit = self.page_size,
          col_offset = col_offset,
          col_limit = math.min(self.window, math.max(1, col_count - col_offset)),
        }, function(payload)
          if generation ~= self.generation then
            return false
          end
          self.in_flight[key] = nil
          if payload then
            self:put(page_idx, payload)
          end
          return true
        end)
      end
    end
  end
end

return M
