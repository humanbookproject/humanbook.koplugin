--[[
What an access token says about its account. Only the developer claim is read:
it shows the developer menu, so a developer can point the plugin at the dev
environment. The token's signature is not checked here; the API checks it on
every request, and the dev API refuses anyone the claim was not issued to.
]]

local Claims = {}

local ALPHABET = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"
local VALUE = {}
for i = 1, #ALPHABET do VALUE[ALPHABET:sub(i, i)] = i - 1 end

--- Decodes base64url without padding, as JWTs use. Nil on a bad character.
function Claims.base64url(text)
    local bytes, bits, count = {}, 0, 0
    for char in text:gsub("=+$", ""):gmatch(".") do
        local v = VALUE[char]
        if not v then return nil end
        bits = bits * 64 + v
        count = count + 6
        if count >= 8 then
            count = count - 8
            local byte = math.floor(bits / 2 ^ count)
            bytes[#bytes + 1] = string.char(byte)
            bits = bits - byte * 2 ^ count
        end
    end
    return table.concat(bytes)
end

--- The token's payload as JSON text, or nil when it is not a JWT.
function Claims.payload(token)
    if type(token) ~= "string" then return nil end
    local part = token:match("^[%w%-_]+%.([%w%-_]+)%.")
    return part and Claims.base64url(part)
end

--- Whether the token carries https://humanbookproject.com/developer: true.
function Claims.developer(token)
    local payload = Claims.payload(token)
    return payload ~= nil
        and payload:find('"https://humanbookproject%.com/developer"%s*:%s*true') ~= nil
end

return Claims
