-- Executed by KOReader's bundled LuaJIT, with the download (and token) on stdin,
-- so Sync can fetch a book while the reader turns pages. stdout is a private
-- response pipe: no diagnostics there.
require("ffi").log = function() end
require("setupkoenv")
package.path = assert(arg[0]:match("^(.*)/humanbook/[^/]+$")) .. "/?.lua;" .. package.path

local JSON = require("json")
local http = require("socket.http")
local https = require("ssl.https")
local ltn12 = require("ltn12")
local Download = require("humanbook/download")
local TLS = require("humanbook/tls")

-- Bearer tokens only go over TLS, except to the local development API.
local function allowed(url)
    return url:match("^https://") or url:match("^http://localhost[:/]") or url:match("^http://127%.0%.0%.1[:/]")
end

local function fetch(job)
    assert(type(job.url) == "string" and allowed(job.url))
    assert(type(job.path) == "string" and job.path ~= "")
    -- A stall, not the whole file: a book can take minutes on a Kobo's Wi-Fi.
    http.TIMEOUT, https.TIMEOUT = 30, 30
    local ok, err = Download.fetch{
        url = job.url,
        token = job.token,
        path = job.path,
        request = function(req)
            local _, code, headers = http.request(req)
            return code, headers
        end,
        sink = ltn12.sink.file,
        create = TLS.create,
    }
    if ok then return { ok = true } end
    return { error = tostring(err):sub(1, 200) }
end

local ok, response = pcall(function() return fetch(JSON.decode(io.read("*a"))) end)
if not ok then response = { error = "transport_error" } end
io.write(JSON.encode(response))
io.flush()
