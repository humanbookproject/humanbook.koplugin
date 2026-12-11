-- Executed by KOReader's bundled LuaJIT, with the request (and token) on stdin.
-- stdout is a private response pipe: no diagnostics or request bodies there.
require("ffi").log = function() end
require("setupkoenv")
package.path = assert(arg[0]:match("^(.*)/humanbook/[^/]+$")) .. "/?.lua;" .. package.path

local JSON = require("json")
local http = require("socket.http")
local https = require("ssl.https")
local ltn12 = require("ltn12")
local TLS = require("humanbook/tls")

-- A book's structure runs to a few hundred KB; anything far larger is not ours.
local MAX_RESPONSE = 8 * 1024 * 1024

-- Bearer tokens only go over TLS, except to the local development API.
local function allowed(url)
    return url:match("^https://") or url:match("^http://localhost[:/]") or url:match("^http://127%.0%.0%.1[:/]")
end

local function send(request)
    assert(type(request.url) == "string" and allowed(request.url))
    local headers = { ["Accept"] = "application/json", ["Accept-Encoding"] = "identity" }
    if type(request.token) == "string" and request.token ~= "" then
        headers["Authorization"] = "Bearer " .. request.token
    end
    local source
    if request.body ~= nil then
        local encoded = JSON.encode(request.body)
        headers["Content-Type"] = "application/json"
        headers["Content-Length"] = tostring(#encoded)
        source = ltn12.source.string(encoded)
    end
    local chunks, length = {}, 0
    http.TIMEOUT, https.TIMEOUT = 15, 15
    local _, status = http.request{
        url = request.url, method = request.method or "GET", redirect = false,
        create = request.url:match("^https://") and TLS.create() or nil,
        headers = headers,
        source = source,
        sink = function(chunk)
            if chunk then
                length = length + #chunk
                if length > MAX_RESPONSE then return nil, "response too large" end
                chunks[#chunks + 1] = chunk
            end
            return 1
        end,
    }
    if type(status) ~= "number" then
        return { error = tostring(status):sub(1, 200) }
    end
    local raw = table.concat(chunks)
    if raw == "" then return { status = status } end
    local ok, data = pcall(JSON.decode, raw)
    return { status = status, data = ok and data or nil }
end

local ok, response = pcall(function() return send(JSON.decode(io.read("*a"))) end)
if not ok then response = { error = "transport_error" } end
io.write(JSON.encode(response))
io.flush()
