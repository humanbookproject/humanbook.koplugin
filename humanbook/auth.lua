-- OAuth device authorization (RFC 8628). Network, clock and timers are injected
-- so polling, cancellation and rotating refresh tokens can be tested offline.
local Auth = {}
Auth.__index = Auth

local function present(s)
    return type(s) == "string" and #s > 0
end

local function escape(s)
    return (s:gsub("[^%w%-%._~]", function(c) return string.format("%%%02X", c:byte()) end))
end

function Auth:new(o)
    o = o or {}
    setmetatable(o, self)
    o.now = o.now or os.time
    o.generation = 0
    return o
end

function Auth:configured()
    return self.config and present(self.config.client_id)
        and present(self.config.domain) and self.config.domain:match("^[%w][%w%.%-]+$") ~= nil
end

function Auth:_request(path, fields, callback)
    fields.client_id = self.config.client_id
    return self.request("https://" .. self.config.domain .. path, fields, callback)
end

function Auth:_store(tokens)
    self.tokens = tokens
    self.save(tokens)
end

function Auth:_accept(data, previous_refresh)
    if not present(data.access_token) or type(data.expires_in) ~= "number" or data.expires_in <= 0
        or type(data.token_type) ~= "string" or data.token_type:lower() ~= "bearer" then
        return nil, "The sign-in server returned an invalid token response."
    end
    self:_store({
        access_token = data.access_token,
        refresh_token = present(data.refresh_token) and data.refresh_token or previous_refresh,
        expires_at = self.now() + data.expires_in,
    })
    return self.tokens.access_token
end

function Auth:cancel()
    self.generation = self.generation + 1
    if self.timer then self.unschedule(self.timer); self.timer = nil end
    if self.expiry_timer then self.unschedule(self.expiry_timer); self.expiry_timer = nil end
    if self.cancel_request then self.cancel_request(); self.cancel_request = nil end
    self.device = nil
    self.update = nil
end

--- Sleep or exit: tell waiters, but leave a refresh in flight alone. With
-- rotating refresh tokens, Auth0 has often already rotated by the time the
-- reply is cut off, so a reply that still lands must be kept, and a later
-- call must join that request rather than send the old token again.
function Auth:stop()
    self:cancel()
    if self.refreshing then
        local waiters = self.refreshing.waiters
        self.refreshing.waiters = {}
        for _, waiter in ipairs(waiters) do waiter(nil, "Sign-in interrupted.") end
    end
end

function Auth:_finish(state, detail)
    local update = self.update
    self:cancel()
    self.update = nil
    if update then update(state, detail) end
end

function Auth:start(update)
    self:cancel()
    self.update = update
    if not self:configured() then
        self:_finish("error", "Device sign-in has not been configured. Set the Auth0 client ID first.")
        return
    end
    local generation = self.generation
    update("starting")
    self.cancel_request = self:_request("/oauth/device/code", {
        audience = self.config.audience,
        scope = self.config.scope or "openid profile email offline_access",
    }, function(status, data)
        if generation ~= self.generation then return end
        self.cancel_request = nil
        if status ~= 200 or not data then
            self:_finish("error", "Could not start sign-in. Check Wi-Fi and the Auth0 device-code configuration.")
            return
        end
        local verification_uri = data.verification_uri
        local verification_complete = data.verification_uri_complete
        -- Only display HTTPS verification links returned by the trusted issuer.
        if not present(data.device_code) or not present(data.user_code)
            or type(data.expires_in) ~= "number" or data.expires_in <= 0
            or not present(verification_uri) or not verification_uri:match("^https://")
            or (verification_complete ~= nil and (not present(verification_complete)
                or not verification_complete:match("^https://"))) then
            self:_finish("error", "The sign-in server returned an invalid device code.")
            return
        end
        self.device = {
            device_code = data.device_code,
            user_code = data.user_code,
            verification_uri = verification_uri,
            verification_uri_complete = verification_complete or verification_uri,
            expires_at = self.now() + data.expires_in,
            interval = math.max(5, tonumber(data.interval) or 5),
        }
        self.device.qr_uri = self:_signedOutUri(self.device.verification_uri_complete)
        self.expiry_timer = function()
            if generation == self.generation then self:_finish("expired", "The sign-in code expired. Please try again.") end
        end
        self.schedule(data.expires_in, self.expiry_timer)
        update("waiting", self.device)
        self:_schedulePoll(generation)
    end)
end

--- A phone browser still signed in to Auth0 would approve the code as that
-- account without asking, so the QR code signs the browser out of Auth0 first
-- and lands on the code page. Auth0 only allows that for its own activate page.
function Auth:_signedOutUri(uri)
    local activate = "https://" .. self.config.domain .. "/activate"
    local rest = uri:sub(#activate + 1)
    if uri:sub(1, #activate) ~= activate or (rest ~= "" and rest:sub(1, 1) ~= "?") then return uri end
    return "https://" .. self.config.domain .. "/v2/logout?client_id=" .. escape(self.config.client_id)
        .. "&returnTo=" .. escape(uri)
end

function Auth:_schedulePoll(generation)
    if generation ~= self.generation or not self.device then return end
    self.timer = function()
        self.timer = nil
        self:_poll(generation)
    end
    self.schedule(self.device.interval, self.timer)
end

function Auth:_poll(generation)
    if generation ~= self.generation or not self.device then return end
    if self.now() >= self.device.expires_at then
        self:_finish("expired", "The sign-in code expired. Please try again.")
        return
    end
    self.cancel_request = self:_request("/oauth/token", {
        grant_type = "urn:ietf:params:oauth:grant-type:device_code",
        device_code = self.device.device_code,
    }, function(status, data)
        if generation ~= self.generation then return end
        self.cancel_request = nil
        data = data or {}
        if self.now() >= self.device.expires_at then
            self:_finish("expired", "The sign-in code expired. Please try again.")
        elseif status == 200 then
            local token, err = self:_accept(data)
            self:_finish(token and "signed_in" or "error", err)
        elseif data.error == "authorization_pending" then
            self:_schedulePoll(generation)
        elseif data.error == "slow_down" or status == 429 then
            self.device.interval = self.device.interval + 5
            self:_schedulePoll(generation)
        elseif status == nil or status >= 500 then
            self.device.interval = math.max(self.device.interval, math.min(60, self.device.interval * 2))
            self:_schedulePoll(generation)
        elseif data.error == "access_denied" then
            self:_finish("denied", "Sign-in was declined. You can try again when ready.")
        elseif data.error == "expired_token" then
            self:_finish("expired", "The sign-in code expired. Please try again.")
        else
            self:_finish("error", "Sign-in failed. Check the application's Auth0 grant types and API access.")
        end
    end)
end

-- Refresh once for concurrent callers. Never silently fall back to the public
-- library when a signed-in account needs reauthentication.
function Auth:withToken(callback)
    if not self.tokens then callback(nil); return end
    if self.tokens.expires_at and self.tokens.expires_at > self.now() + 60 then
        callback(self.tokens.access_token)
        return
    end
    if self.refreshing then table.insert(self.refreshing.waiters, callback); return end
    if not present(self.tokens.refresh_token) or not self:configured() then
        callback(nil, "Your sign-in expired. Please sign in again.")
        return
    end
    local refreshing = { waiters = { callback } }
    self.refreshing = refreshing
    local old_refresh = self.tokens.refresh_token
    refreshing.cancel = self:_request("/oauth/token", {
        grant_type = "refresh_token", refresh_token = old_refresh,
    }, function(status, data)
        if self.refreshing == refreshing then self.refreshing = nil end
        local token, err
        if not self.tokens then
            -- Signed out meanwhile: the revoke covers whatever this returned.
            err = "Signed out."
        elseif status == 200 and data then
            token, err = self:_accept(data, old_refresh)
        elseif data and data.error == "invalid_grant" then
            -- The server no longer knows this sign-in. Clear it, so the tab
            -- offers Sign in rather than an account that cannot act.
            self:_store(nil)
            err = "Your sign-in expired. Sign in again from the Human Book tab."
        else
            err = "Could not renew sign-in. Check Wi-Fi and try again."
        end
        local waiters = refreshing.waiters
        refreshing.waiters = {}
        for _, waiter in ipairs(waiters) do waiter(token, err) end
    end)
end

function Auth:signOut(callback)
    self:cancel()
    local refreshing = self.refreshing
    self.refreshing = nil
    if refreshing and refreshing.cancel then refreshing.cancel() end
    local waiters = refreshing and refreshing.waiters or {}
    if refreshing then refreshing.waiters = {} end
    local refresh_token = self.tokens and self.tokens.refresh_token
    self:_store(nil)
    for _, waiter in ipairs(waiters) do waiter(nil, "Signed out.") end
    if present(refresh_token) and self:configured() then
        self:_request("/oauth/revoke", { token = refresh_token, token_type_hint = "refresh_token" }, function(status)
            callback(status == 200)
        end)
    else
        callback(true)
    end
end

return Auth
