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
    -- Exec immediately: macOS DNS APIs cannot safely run in a fork of the
    -- multi-threaded SDL process.
    local pid, fd, input_fd = ffiutil.runInSubProcess(function(_, write_fd, read_fd)
        local C = ffi.C
        if C.dup2(read_fd, 0) < 0 or C.dup2(write_fd, 1) < 0 then C._exit(1) end
        C.close(read_fd)
        C.close(write_fd)
        C.execl("./luajit", "./luajit", script, ffi.cast("char *", nil))
        C._exit(1)
    end, "bidi")
    if not pid then
        callback(nil, "worker_start_failed")
        return function() end
    end
    ffiutil.writeToFD(input_fd, input, true)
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
