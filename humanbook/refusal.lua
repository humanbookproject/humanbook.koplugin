--[[--
Refusals: the API answers 429 when the reader has used this month's AI
allowance or has too many calls running, with the words to show them in
`error`. Pure, so both the plugin and the chat worker subprocess load it.
]]

local JSON = require("json")

local Refusal = {}

--- The reader-facing text of a 429 response body, or nil.
-- @int status HTTP status
-- @string content response body
-- @treturn string|nil
function Refusal.message(status, content)
    if status ~= 429 or type(content) ~= "string" or content == "" then return nil end
    local ok, body = pcall(JSON.decode, content)
    if ok and type(body) == "table" and type(body.error) == "string" and body.error ~= "" then
        return body.error
    end
    return nil
end

return Refusal
