-- Executed by KOReader's bundled LuaJIT, with credentials supplied on stdin.
-- stdout is a private response pipe: no diagnostics or request bodies there.
require("ffi").log = function() end
require("setupkoenv")
package.path = assert(arg[0]:match("^(.*)/humanbook/[^/]+$")) .. "/?.lua;" .. package.path

local JSON = require("json")
local http = require("socket.http")
local https = require("ssl.https")
local ltn12 = require("ltn12")
local url = require("socket.url")
local TLS = require("humanbook/tls")

local function post(request)
    assert(type(request.endpoint) == "string" and request.endpoint:match("^https://"))
    local form = {}
    for key, value in pairs(request.fields) do
        form[#form + 1] = url.escape(key) .. "=" .. url.escape(tostring(value))
    end
    local body = table.concat(form, "&")
    local chunks, length = {}, 0
    http.TIMEOUT, https.TIMEOUT = 10, 10
    local _, status = http.request{
        url = request.endpoint, method = "POST", redirect = false, create = TLS.create(),
        headers = {
            ["Content-Type"] = "application/x-www-form-urlencoded",
            ["Content-Length"] = tostring(#body),
            ["Accept"] = "application/json", ["Accept-Encoding"] = "identity",
        },
        source = ltn12.source.string(body),
        sink = function(chunk)
            if chunk then
                length = length + #chunk
                if length > 65536 then return nil, "response too large" end
                chunks[#chunks + 1] = chunk
            end
            return 1
        end,
    }
    if type(status) ~= "number" then
        return { data = { error = "network_error", error_description = tostring(status):sub(1, 200) } }
    end
    local ok, data = pcall(JSON.decode, table.concat(chunks))
    return { status = status, data = ok and type(data) == "table" and data or {} }
end

local ok, response = pcall(function() return post(JSON.decode(io.read("*a"))) end)
if not ok then response = { data = { error = "transport_error" } } end
io.write(JSON.encode(response))
io.flush()
