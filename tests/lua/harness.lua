-- Minimal zero-dependency headless Neovim test harness for Specio.nvim.
local M = {}

local suites = {}

function M.describe(name, fn)
  table.insert(suites, { name = name, fn = fn })
end

local current_tests = nil

function M.it(name, fn)
  table.insert(current_tests, { name = name, fn = fn })
end

M.assert = {}

function M.assert.eq(actual, expected, msg)
  if not vim.deep_equal(actual, expected) then
    error(
      string.format(
        "%s\n  expected: %s\n  actual:   %s",
        msg or "values not equal",
        vim.inspect(expected),
        vim.inspect(actual)
      ),
      2
    )
  end
end

function M.assert.truthy(val, msg)
  if not val then
    error(msg or ("expected truthy value, got: " .. vim.inspect(val)), 2)
  end
end

function M.assert.falsy(val, msg)
  if val then
    error(msg or ("expected falsy value, got: " .. vim.inspect(val)), 2)
  end
end

function M.assert.matches(str, pattern, msg)
  if type(str) ~= "string" or not str:match(pattern) then
    error(
      string.format(
        "%s\n  pattern: %s\n  actual:  %s",
        msg or "string did not match pattern",
        tostring(pattern),
        vim.inspect(str)
      ),
      2
    )
  end
end

function M.assert.errors(fn, pattern, msg)
  local ok, err = pcall(fn)
  if ok then
    error(msg or "expected function to error, but it succeeded", 2)
  end
  if pattern and not tostring(err):match(pattern) then
    error(
      string.format(
        "%s\n  expected error matching: %s\n  actual error: %s",
        msg or "error message mismatch",
        pattern,
        tostring(err)
      ),
      2
    )
  end
end

function M.run_files(files)
  local passed = 0
  local failed = 0
  local failures = {}

  for _, file in ipairs(files) do
    suites = {}
    dofile(file)
    for _, suite in ipairs(suites) do
      current_tests = {}
      suite.fn()
      for _, test in ipairs(current_tests) do
        local ok, err = xpcall(test.fn, debug.traceback)
        if ok then
          passed = passed + 1
          io.write(string.format("  PASS  %s :: %s\n", suite.name, test.name))
        else
          failed = failed + 1
          io.write(string.format("  FAIL  %s :: %s\n", suite.name, test.name))
          table.insert(failures, {
            suite = suite.name,
            name = test.name,
            err = err,
          })
        end
      end
    end
  end

  io.write(string.format("\nSummary: %d passed, %d failed\n", passed, failed))
  if #failures > 0 then
    io.write("\nFailures:\n")
    for _, f in ipairs(failures) do
      io.write(string.format("--- %s :: %s ---\n%s\n", f.suite, f.name, f.err))
    end
    vim.cmd("cquit 1")
  else
    vim.cmd("qall!")
  end
end

return M
