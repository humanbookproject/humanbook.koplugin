-- Selected diagnostics go to crash.log at INFO, in every build, so a reader
-- whose network misbehaves can send us the log without turning on KOReader's
-- debug dumps. Never pass credentials, request/response bodies, or whole
-- settings/network tables to this module.
local logger = require("logger")

local Diagnostics = {}
local request_id = 0

function Diagnostics.log(event, fields)
    logger.info("Human Book diagnostics:", event, fields)
end

-- Errors may come from authentication or a server. Record a known transport
-- category rather than copying arbitrary error text into the log.
local ERRORS = {
    request_timeout = true, worker_start_failed = true, invalid_worker_response = true,
    transport_error = true, timeout = true, closed = true,
    ["connection refused"] = true, ["host not found"] = true,
    ["network is unreachable"] = true, ["certificate verify failed"] = true,
    -- A resolver that can't be reached: Kobo's wording, then macOS's.
    ["host or service not provided, or not known"] = true,
    ["nodename nor servname provided, or not known"] = true,
}

function Diagnostics.errorKind(err)
    if err == nil then return nil end
    return ERRORS[err] and err or "request_failed"
end

function Diagnostics.beginRequest(method, path)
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
