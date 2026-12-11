--[[--
Fetching a book's EPUB, shared by the blocking path (opening a book) and the
background worker (Sync). Only the transport differs, so callers pass it in.
]]

local Download = {}

Download.MAX_REDIRECTS = 3

--- Fetch `opts.url` to `opts.path`.
-- Large EPUBs redirect to a presigned S3 URL. Redirects are followed by hand
-- so the bearer token is never sent to S3, which rejects requests that carry
-- both a signature and an Authorization header. The file is written beside
-- the book and renamed once complete, so a failed download never replaces a
-- copy that is already on the device.
--
-- `opts.request(req)` sends one socket.http-style request table and returns
-- `code, headers`; `opts.sink(file)` returns an LTN12 sink that writes to
-- `file` and closes it at the end; `opts.create()` makes the TLS socket.
function Download.fetch(opts)
    local url = opts.url
    local headers = { ["Accept-Encoding"] = "identity" }
    if type(opts.token) == "string" and opts.token ~= "" then
        headers["Authorization"] = "Bearer " .. opts.token
    end
    local part = opts.path .. ".part"
    for _ = 1, Download.MAX_REDIRECTS do
        local file, err = io.open(part, "wb")
        if not file then return nil, err end
        local code, resp_headers = opts.request{
            url = url,
            method = "GET",
            create = url:match("^https://") and opts.create() or nil,
            headers = headers,
            redirect = false,
            sink = opts.sink(file),
        }
        if code == 200 then
            local renamed, rename_err = os.rename(part, opts.path)
            if not renamed then
                os.remove(part)
                return nil, rename_err
            end
            return true
        end
        os.remove(part)
        if (code == 301 or code == 302 or code == 307) and resp_headers and resp_headers.location then
            if not resp_headers.location:match("^https://") then
                return nil, "refusing an insecure download redirect"
            end
            url = resp_headers.location
            headers = { ["Accept-Encoding"] = "identity" }
        else
            return nil, "download failed: " .. tostring(code)
        end
    end
    return nil, "too many redirects"
end

return Download
