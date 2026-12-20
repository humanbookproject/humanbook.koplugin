-- Executed by KOReader's bundled LuaJIT, with the job (and token) on stdin:
-- adds a file from the Kobo to the reader's library, as Api:uploadBook did on
-- the UI thread. stdout is a private response pipe: no diagnostics there.
require("ffi").log = function() end
require("setupkoenv")
package.path = assert(arg[0]:match("^(.*)/humanbook/[^/]+$")) .. "/?.lua;" .. package.path

local JSON = require("json")
local http = require("socket.http")
local https = require("ssl.https")
local ltn12 = require("ltn12")
local TLS = require("humanbook/tls")

local MAX_RESPONSE = 1024 * 1024

local function allowed(url)
    return url:match("^https://") or url:match("^http://localhost[:/]") or url:match("^http://127%.0%.0%.1[:/]")
end

--- One JSON call to the API: status and decoded body, or nil and an error.
local function api(job, method, path, body)
    local headers = { ["Accept"] = "application/json", ["Accept-Encoding"] = "identity" }
    if type(job.token) == "string" and job.token ~= "" then headers["Authorization"] = "Bearer " .. job.token end
    local source
    if body ~= nil then
        local encoded = JSON.encode(body)
        headers["Content-Type"] = "application/json"
        headers["Content-Length"] = tostring(#encoded)
        source = ltn12.source.string(encoded)
    end
    local chunks, length = {}, 0
    http.TIMEOUT, https.TIMEOUT = 30, 30
    local url = job.base_url .. path
    local _, status = http.request{
        url = url, method = method, redirect = false,
        create = url:match("^https://") and TLS.create() or nil,
        headers = headers, source = source,
        sink = function(chunk)
            if chunk then
                length = length + #chunk
                if length > MAX_RESPONSE then return nil, "response too large" end
                chunks[#chunks + 1] = chunk
            end
            return 1
        end,
    }
    if type(status) ~= "number" then return nil, nil, tostring(status):sub(1, 200) end
    local raw = table.concat(chunks)
    local ok, data = pcall(JSON.decode, raw)
    return status, ok and data or nil
end

local function upload(job)
    assert(type(job.base_url) == "string" and allowed(job.base_url))
    assert(type(job.path) == "string" and job.path ~= "")
    local file, open_err = io.open(job.path, "rb")
    if not file then return { error = tostring(open_err) } end
    local size = file:seek("end")
    file:seek("set")

    local status, grant, err = api(job, "POST", "/books/upload/url",
        { filename = job.filename, contentType = job.content_type, size = size })
    if not status then file:close(); return { error = err } end
    if status < 200 or status >= 300 then file:close(); return { status = status, data = grant } end
    if type(grant) ~= "table" or type(grant.bookId) ~= "string" or type(grant.uploadUrl) ~= "string" then
        file:close()
        return { status = status, error = "invalid response" }
    end
    -- The book goes wherever the API points, so only over HTTPS from an HTTPS API.
    if job.base_url:match("^https://") and not grant.uploadUrl:match("^https://") then
        file:close()
        return { error = "refusing an insecure upload URL" }
    end

    -- No bearer token: S3 rejects a request that carries both a signature and
    -- an Authorization header.
    local headers = { ["Content-Length"] = tostring(size) }
    for name, value in pairs(type(grant.headers) == "table" and grant.headers or {}) do headers[name] = value end
    -- A stall, not the whole file: a book can take minutes over a Kobo's Wi-Fi.
    http.TIMEOUT, https.TIMEOUT = 30, 30
    local _, code = http.request{
        url = grant.uploadUrl, method = "PUT", redirect = false,
        create = grant.uploadUrl:match("^https://") and TLS.create() or nil,
        headers = headers,
        -- Streamed from the file: the Kobo has too little memory to hold a large book.
        source = ltn12.source.file(file),
        sink = ltn12.sink.null(),
    }
    if io.type(file) == "file" then file:close() end
    if type(code) ~= "number" then return { error = tostring(code):sub(1, 200) } end
    if code < 200 or code >= 300 then return { status = code, error = "storage HTTP " .. code } end

    local done_status, book, done_err = api(job, "POST", "/books/" .. grant.bookId .. "/upload/complete")
    if not done_status then return { error = done_err } end
    return { status = done_status, data = book }
end

local ok, response = pcall(function() return upload(JSON.decode(io.read("*a"))) end)
if not ok then response = { error = "transport_error" } end
io.write(JSON.encode(response))
io.flush()
