local M = {}

---Waits in the coroutine of the caller for an async start, and gives its
---values. The start can call back at once, then there is nothing to wait for.
---@generic T
---@param start fun(on_done: fun(first: T?, second: string?))
---@return T? first, string? err
function M.wait_for(start)
  local co = coroutine.running()
  local finished, first, second = false, nil, nil
  local waiting = false
  start(function(got_first, got_second)
    finished, first, second = true, got_first, got_second
    if waiting then
      vim.schedule(function()
        coroutine.resume(co)
      end)
    end
  end)
  if not finished then
    waiting = true
    coroutine.yield()
  end
  return first, second
end

return M
