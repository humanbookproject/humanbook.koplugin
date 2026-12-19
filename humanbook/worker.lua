-- Requests that must not freeze the page run in a short-lived LuaJIT process.
-- Input travels over stdin, so tokens never appear in a command line or log;
-- the worker's stdout is a private response pipe.
local UIManager = require("ui/uimanager")
local ffi = require("ffi")
local ffiutil = require("ffi/util")
local socket = require("socket")

local Worker = {}

--- Run the Lua `script` with `input` on stdin.
-- `callback(output)` receives everything the worker wrote, or nil and an
-- error code ("worker_start_failed", "request_timeout").
-- @treturn function cancel
function Worker.run(script, input, timeout, callback)
    -- The request goes in over a pipe of our own, not runInSubProcess's "bidi"
    -- one: other plugins wrap runInSubProcess, and Storefront's Memory
    -- Conductor returns only its first two values, losing the write end.
    local C = ffi.C
    local stdin = ffi.new("int[2]", { -1, -1 })
    if C.pipe(stdin) ~= 0 then
        callback(nil, "worker_start_failed")
        return function() end
    end
    local stdin_read, stdin_write = stdin[0], stdin[1]
    -- Exec immediately: macOS DNS APIs cannot safely run in a fork of the
    -- multi-threaded SDL process.
    local pid, fd = ffiutil.runInSubProcess(function(_, write_fd)
        C.close(stdin_write)
        if C.dup2(stdin_read, 0) < 0 or C.dup2(write_fd, 1) < 0 then C._exit(1) end
        C.close(stdin_read)
        C.close(write_fd)
        C.execl("./luajit", "./luajit", script, ffi.cast("char *", nil))
        C._exit(1)
    end, true)
    C.close(stdin_read)
    if not pid then
        C.close(stdin_write)
        callback(nil, "worker_start_failed")
        return function() end
    end
    ffiutil.writeToFD(stdin_write, input, true)
    local stopped = false
    local deadline = socket.gettime() + timeout
    local collect
    collect = function()
        if ffiutil.isSubProcessDone(pid) then
            if fd then ffiutil.readAllFromFD(fd); fd = nil end
        else
            UIManager:scheduleIn(0.25, collect)
        end
    end
    local check
    local function cancel()
        if stopped then return end
        stopped = true
        UIManager:unschedule(check)
        ffiutil.terminateSubProcess(pid)
        UIManager:scheduleIn(0.25, collect)
    end
    check = function()
        if stopped then return end
        local done = ffiutil.isSubProcessDone(pid)
        if done or ffiutil.getNonBlockingReadSize(fd) ~= 0 then
            stopped = true
            local raw = ffiutil.readAllFromFD(fd)
            fd = nil
            if not done then UIManager:scheduleIn(0.25, collect) end
            callback(raw)
        elseif socket.gettime() >= deadline then
            cancel()
            callback(nil, "request_timeout")
        else
            UIManager:scheduleIn(0.1, check)
        end
    end
    UIManager:scheduleIn(0.1, check)
    return cancel
end

return Worker
