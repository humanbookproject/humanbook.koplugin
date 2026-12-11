-- Human Book API calls made while reading (position sync, book structure) run in
-- a subprocess so a slow network never freezes a page turn.
local JSON = require("json")
local Worker = require("humanbook/worker")

local ApiAsync = {}
local worker = debug.getinfo(1, "S").source:sub(2):gsub("api_async%.lua$", "api_worker.lua")
local chat_worker = debug.getinfo(1, "S").source:sub(2):gsub("api_async%.lua$", "chat_worker.lua")
local download_worker = debug.getinfo(1, "S").source:sub(2):gsub("api_async%.lua$", "download_worker.lua")
-- Answers that search the book can take a minute.
local CHAT_TIMEOUT = 120
-- A book over a Kobo's Wi-Fi: the worker gives up on a 30-second stall sooner.
local DOWNLOAD_TIMEOUT = 600

--- `callback(status, data, err)`: status is nil when the request never got
-- an HTTP response (offline, timeout), with err saying why.
-- @treturn function cancel
function ApiAsync.request(method, url, token, body, callback)
    local input = JSON.encode({ method = method, url = url, token = token, body = body })
    return Worker.run(worker, input, 30, function(raw, err)
        if not raw then
            callback(nil, nil, err)
            return
        end
        local ok, response = pcall(JSON.decode, raw)
        if not ok or type(response) ~= "table" then
            callback(nil, nil, "invalid_worker_response")
            return
        end
        callback(response.status, response.data, response.error)
    end)
end

--- Chat: `callback(status, text, err, choices)`, with the whole
-- answer and the choices it offers once the stream ends. @treturn function cancel
function ApiAsync.chat(url, token, body, callback)
    local input = JSON.encode({ url = url, token = token, body = body })
    return Worker.run(chat_worker, input, CHAT_TIMEOUT, function(raw, err)
        if not raw then
            callback(nil, nil, err)
            return
        end
        local ok, response = pcall(JSON.decode, raw)
        if not ok or type(response) ~= "table" then
            callback(nil, nil, "invalid_worker_response")
            return
        end
        callback(response.status, response.text, response.error, response.choices)
    end)
end

--- Fetch a book's EPUB to `path` in the background: `callback(ok, err)`.
-- @treturn function cancel
function ApiAsync.download(url, token, path, callback)
    local input = JSON.encode({ url = url, token = token, path = path })
    return Worker.run(download_worker, input, DOWNLOAD_TIMEOUT, function(raw, err)
        if not raw then
            callback(false, err)
            return
        end
        local ok, response = pcall(JSON.decode, raw)
        if not ok or type(response) ~= "table" then
            callback(false, "invalid_worker_response")
            return
        end
        callback(response.ok == true, response.error)
    end)
end

return ApiAsync
