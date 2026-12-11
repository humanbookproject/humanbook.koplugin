-- Executed by KOReader's bundled LuaJIT, with the chat request (and token) on
-- stdin, so the page stays responsive while Human Book answers. stdout is a
-- private response pipe: no diagnostics or request bodies there.
require("ffi").log = function() end
require("setupkoenv")
package.path = assert(arg[0]:match("^(.*)/humanbook/[^/]+$")) .. "/?.lua;" .. package.path

local JSON = require("json")
local http = require("socket.http")
local https = require("ssl.https")
local ltn12 = require("ltn12")
local Chat = require("humanbook/chat")
local Refusal = require("humanbook/refusal")
local TLS = require("humanbook/tls")

-- A long answer with tool calls is tens of KB of events.
local MAX_RESPONSE = 4 * 1024 * 1024

local function allowed(url)
    return url:match("^https://") or url:match("^http://localhost[:/]") or url:match("^http://127%.0%.0%.1[:/]")
end

local function send(request)
    assert(type(request.url) == "string" and allowed(request.url))
    local encoded = JSON.encode(request.body)
    local headers = {
        ["Accept"] = "text/event-stream",
        ["Accept-Encoding"] = "identity",
        ["Content-Type"] = "application/json",
        ["Content-Length"] = tostring(#encoded),
        ["Authorization"] = "Bearer " .. tostring(request.token),
    }
    local chunks, length = {}, 0
    -- The stream can pause while the model searches the book.
    http.TIMEOUT, https.TIMEOUT = 60, 60
    local _, status = http.request{
        url = request.url, method = "POST", redirect = false,
        create = request.url:match("^https://") and TLS.create() or nil,
        headers = headers,
        source = ltn12.source.string(encoded),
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
    if status ~= 200 then return { status = status, error = Refusal.message(status, table.concat(chunks)) } end
    local text, err, choices = Chat.parseStream(table.concat(chunks))
    return { status = status, text = text, error = err, choices = choices }
end

local ok, response = pcall(function() return send(JSON.decode(io.read("*a"))) end)
if not ok then response = { error = "transport_error" } end
io.write(JSON.encode(response))
io.flush()
