--[[--
Minimal HTTP client for the Human Book API.

Calls block the UI, so callers keep them short and run them after
HumanBook:whenConnected. Streaming chat will move into a subprocess later.
]]

local JSON = require("json")
local http = require("socket.http")
local logger = require("logger")
local ltn12 = require("ltn12")
local socket = require("socket")
local socketutil = require("socketutil")
local Download = require("humanbook/download")
local Refusal = require("humanbook/refusal")
local TLS = require("humanbook/tls")
local Upload = require("humanbook/upload")

local Api = {}
Api.__index = Api

Api.SERVERS = {
    production = "https://api.humanbookproject.com",
    -- The hosted dev environment: production's sign-in, developer accounts only.
    dev = "https://dev-api.humanbookproject.com",
    local_dev = "http://localhost:2421",
}

-- The API refuses a larger feedback screenshot, in bytes before base64.
Api.MAX_SCREENSHOT = 4 * 1024 * 1024

function Api:new(o)
    o = o or {}
    setmetatable(o, self)
    o.base_url = o.base_url or Api.SERVERS.production
    return o
end

function Api:_request(method, path, body)
    local sink = {}
    local headers = {
        ["Accept"] = "application/json",
        ["Accept-Encoding"] = "identity",
    }
    if self.token and self.token ~= "" then
        headers["Authorization"] = "Bearer " .. self.token
    end
    local source
    if body then
        local encoded = JSON.encode(body)
        headers["Content-Type"] = "application/json"
        headers["Content-Length"] = tostring(#encoded)
        source = ltn12.source.string(encoded)
    end
    socketutil:set_timeout(socketutil.LARGE_BLOCK_TIMEOUT, socketutil.LARGE_TOTAL_TIMEOUT)
    local code, resp_headers = socket.skip(1, http.request{
        url = self.base_url .. path,
        method = method,
        redirect = false,
        create = self.base_url:match("^https://") and TLS.create() or nil,
        headers = headers,
        source = source,
        sink = socketutil.table_sink(sink),
    })
    socketutil:reset_timeout()
    local content = table.concat(sink)
    if type(code) ~= "number" then
        logger.warn("Human Book:", method, path, "failed:", code)
        return nil, tostring(code)
    end
    if code < 200 or code >= 300 then
        logger.warn("Human Book:", method, path, "HTTP", code, content:sub(1, 200))
        -- A refusal carries the words to show the reader in place of the status.
        return nil, Refusal.message(code, content) or ("HTTP " .. code), code
    end
    if content == "" then return {}, nil, code, resp_headers end
    local ok, decoded = pcall(JSON.decode, content)
    if not ok then return nil, "invalid JSON from " .. path end
    return decoded, nil, code, resp_headers
end

function Api:getLibrary()
    return self:_request("GET", "/library")
end

function Api:getCurrent()
    return self:_request("GET", "/library/current")
end

function Api:getBook(book_id)
    return self:_request("GET", "/books/" .. book_id)
end

--- Send feedback, as the web's feedback form does. `feedback` holds the
-- message and, signed out, an optional email and whether to send updates; the
-- rest says where it came from.
function Api:sendFeedback(feedback)
    return self:_request("POST", "/feedback", Api.feedbackBody(feedback))
end

--- The body of POST /feedback, for the blocking call above and the background one.
function Api.feedbackBody(feedback)
    local email = feedback.email and feedback.email:match("^%s*(.-)%s*$") or ""
    return {
        message = feedback.message,
        email = email ~= "" and email or nil,
        -- Updates go to an address, so there is nothing to subscribe without one.
        subscribe = email ~= "" and feedback.subscribe == true or nil,
        screenshot = feedback.screenshot,
        page = feedback.page,
        bookId = feedback.book_id,
        appVersion = feedback.app_version,
        userAgent = feedback.user_agent,
        viewport = feedback.viewport,
        chunkIndex = feedback.chunk_index,
        percentage = feedback.percentage and math.max(0, math.min(1, feedback.percentage)) or nil,
    }
end

--- Add the file at `path` to the reader's library: ask the API for a signed
-- storage URL, PUT the file there, then tell the API it has arrived. The API
-- answers 202 with the new book, which it then processes for a few minutes.
-- @treturn table|nil book, string|nil error, number|nil HTTP status
function Api:uploadBook(path, content_type)
    local file, open_err = io.open(path, "rb")
    if not file then return nil, open_err end
    local size = file:seek("end")
    file:seek("set")

    local grant, grant_err, grant_code = self:_request("POST", "/books/upload/url", {
        filename = Upload.filename(path),
        contentType = content_type,
        size = size,
    })
    if not grant then
        file:close()
        return nil, grant_err, grant_code
    end
    if type(grant.bookId) ~= "string" or type(grant.uploadUrl) ~= "string" then
        file:close()
        return nil, "invalid response", grant_code
    end
    -- The book goes wherever the API points, so only over HTTPS from an HTTPS
    -- API; the local API's storage is plain HTTP.
    if self.base_url:match("^https://") and not grant.uploadUrl:match("^https://") then
        file:close()
        return nil, "refusing an insecure upload URL"
    end

    -- No bearer token: S3 rejects a request that carries both a signature and
    -- an Authorization header.
    local headers = { ["Content-Length"] = tostring(size) }
    for name, value in pairs(type(grant.headers) == "table" and grant.headers or {}) do
        headers[name] = value
    end
    local sink = {}
    socketutil:set_timeout(socketutil.FILE_BLOCK_TIMEOUT, socketutil.FILE_TOTAL_TIMEOUT)
    -- Streamed from the file: the Kobo has too little memory to hold a large book.
    local code = socket.skip(1, http.request{
        url = grant.uploadUrl,
        method = "PUT",
        redirect = false,
        create = grant.uploadUrl:match("^https://") and TLS.create() or nil,
        headers = headers,
        source = ltn12.source.file(file),
        sink = socketutil.table_sink(sink),
    })
    socketutil:reset_timeout()
    -- ltn12 closes the file once it has read it all, but not if the request
    -- stopped first.
    if io.type(file) == "file" then file:close() end
    if type(code) ~= "number" then
        logger.warn("Human Book: upload to storage failed:", code)
        return nil, tostring(code)
    end
    if code < 200 or code >= 300 then
        logger.warn("Human Book: upload to storage HTTP", code, table.concat(sink):sub(1, 200))
        return nil, "storage HTTP " .. code, code
    end

    local book, err, status = self:_request("POST", "/books/" .. grant.bookId .. "/upload/complete")
    if not book then return nil, err, status end
    if not book.id then return nil, "invalid response", status end
    return book, nil, status
end

--- Download a book's EPUB to `local_path`, blocking until it is there.
-- Used when a book is about to open; Sync fetches in the background instead
-- (humanbook/download_worker.lua). See humanbook/download.lua for the shape.
function Api:downloadEpub(book, local_path)
    socketutil:set_timeout(socketutil.FILE_BLOCK_TIMEOUT, socketutil.FILE_TOTAL_TIMEOUT)
    local ok, err = Download.fetch{
        url = string.format("%s/books/%s/epub", self.base_url, book.id),
        token = self.token,
        path = local_path,
        request = function(req) return socket.skip(1, http.request(req)) end,
        sink = socketutil.file_sink,
        create = TLS.create,
    }
    socketutil:reset_timeout()
    return ok, err
end

return Api
