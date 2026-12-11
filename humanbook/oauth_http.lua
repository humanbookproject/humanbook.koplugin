-- Short OAuth POSTs run in a subprocess. Only the parent writes settings;
-- tokens travel over an anonymous pipe and never enter a command or log.
local JSON = require("json")
local Worker = require("humanbook/worker")

local OAuthHTTP = {}
local worker = debug.getinfo(1, "S").source:sub(2):gsub("oauth_http%.lua$", "oauth_worker.lua")

function OAuthHTTP.request(endpoint, fields, callback)
    if not endpoint:match("^https://") then
        callback(nil, {})
        return function() end
    end
    local input = JSON.encode({ endpoint = endpoint, fields = fields })
    return Worker.run(worker, input, 20, function(raw, err)
        if not raw then
            callback(nil, { error = err })
            return
        end
        local ok, response = pcall(JSON.decode, raw)
        response = ok and type(response) == "table" and response or {
            data = { error = "invalid_worker_response", error_description = tostring(#raw) .. " bytes" },
        }
        callback(response.status, response.data or {})
    end)
end

return OAuthHTTP
