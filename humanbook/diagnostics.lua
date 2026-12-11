-- Dev builds write selected diagnostics at INFO so KOReader captures them in
-- crash.log without enabling global debug dumps. Never pass credentials,
-- request/response bodies, or whole settings/network tables to this module.
local logger = require("logger")
local Version = require("humanbook/version")

local Diagnostics = {}
local request_id = 0

function Diagnostics.enabled()
    return Version.channel == "dev"
end

function Diagnostics.log(event, fields)
    if Diagnostics.enabled() then
        logger.info("Human Book diagnostics:", event, fields)
    end
end

-- Errors may come from authentication or a server. Record a known transport
-- category rather than copying arbitrary error text into the log.
local ERRORS = {
    request_timeout = true, worker_start_failed = true, invalid_worker_response = true,
    transport_error = true, timeout = true, closed = true,
    ["connection refused"] = true, ["host not found"] = true,
    ["network is unreachable"] = true, ["certificate verify failed"] = true,
}

function Diagnostics.errorKind(err)
    if err == nil then return nil end
    return ERRORS[err] and err or "request_failed"
end

function Diagnostics.beginRequest(method, path)
    if not Diagnostics.enabled() then return nil end
    request_id = request_id + 1
    local request = { id = request_id, started = os.time() }
    Diagnostics.log("request_started", { request_id = request.id, method = method, path = path })
    return request
end

function Diagnostics.endRequest(request, status, err)
    if not request then return end
    Diagnostics.log("request_finished", {
        request_id = request.id, status = status or "no_response",
        elapsed_seconds = os.time() - request.started, error = Diagnostics.errorKind(err),
    })
end

return Diagnostics
