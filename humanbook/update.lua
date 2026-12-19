--[[--
Update the plugin over Wi-Fi from the builds the Human Book API publishes.

GET /kobo/updates lists the builds the account may install: the production
build for everyone, and for developer accounts the dev build too, which the
operator publishes between releases. Each names its zip, its SHA-256 and the
oldest KOReader it runs on.

Readers are offered production only when its build number is higher, the
Human Book app's commit count, as the iOS app's builds are. Developers choose
between the builds and are offered any one other than the installed build,
told apart by checksum, so they can go back to the release from a dev build.
]]

local Update = {}

Update.CHANNELS = { production = true, dev = true }

-- The plugin zip is about 100 KB; anything far larger is not ours.
local MAX_DOWNLOAD = 5 * 1024 * 1024
local PLUGIN_FOLDER = "humanbook.koplugin"

--- "0.2.0 (9)", or the bare version for a copy run from the repository.
function Update.label(version)
    if type(version) ~= "table" then return "?" end
    if version.build then return string.format("%s (%s)", version.version, version.build) end
    return tostring(version.version)
end

--- A build's fields, checked, or nil and why not.
function Update.parseManifest(manifest)
    if type(manifest) ~= "table" then return nil, "not a manifest" end
    local build = tonumber(manifest.build)
    if not build or build < 1 or build % 1 ~= 0 then return nil, "no build number" end
    if type(manifest.version) ~= "string" or manifest.version == "" then return nil, "no version" end
    if type(manifest.sha256) ~= "string" or not manifest.sha256:lower():match("^" .. ("%x"):rep(64) .. "$") then
        return nil, "no checksum"
    end
    -- The zip is fetched by name from the build's channel: a bare file name,
    -- never a path or URL.
    if type(manifest.file) ~= "string" or not manifest.file:match("^[%w%._%-]+%.zip$") then
        return nil, "no zip"
    end
    local channel = manifest.channel or "production"
    if not Update.CHANNELS[channel] then return nil, "unknown channel" end
    return {
        channel = channel,
        version = manifest.version,
        build = build,
        commit = type(manifest.commit) == "string" and manifest.commit or nil,
        built = type(manifest.built) == "string" and manifest.built or nil,
        sha256 = manifest.sha256:lower(),
        file = manifest.file,
        min_koreader = type(manifest.min_koreader) == "string" and manifest.min_koreader or nil,
    }
end

--- GET /kobo/updates, checked: whether the account is a developer, and the
-- builds it may install. A build that does not parse is left out.
function Update.parseUpdates(response)
    if type(response) ~= "table" or type(response.builds) ~= "table" then return nil, "invalid response" end
    local builds = {}
    for _, manifest in ipairs(response.builds) do
        builds[#builds + 1] = Update.parseManifest(manifest)
    end
    return { developer = response.developer == true, builds = builds }
end

--- The zip's URL on the API.
function Update.zipUrl(base_url, published)
    return string.format("%s/kobo/updates/%s/%s", base_url, published.channel, published.file)
end

local function compatible(published, koreader, normalize)
    if not (published.min_koreader and koreader and normalize) then return true end
    local needed = normalize(published.min_koreader)
    return not (needed and needed > 0 and koreader < needed)
end

--- What to do about the production build, for a reader.
-- `installed` is humanbook/version; `koreader` and `normalize` come from
-- KOReader's version module (normalize turns "v2026.07.1" into a number).
-- Returns "dev" (a copy run from the repository, which must not overwrite
-- itself), "current", "incompatible" or "update".
function Update.decide(installed, published, koreader, normalize)
    if not installed.build then return "dev" end
    if published.build <= tonumber(installed.build) then return "current" end
    if not compatible(published, koreader, normalize) then return "incompatible" end
    return "update"
end

--- What a developer can do with each build: "installed" (the checksum of
-- the zip last installed, which the plugin records), "incompatible" or
-- "install". The zip cannot carry its own checksum, so a copy installed any
-- other way, over USB say, matches no build.
function Update.choices(builds, installed_sha256, koreader, normalize)
    local choices = {}
    for _, published in ipairs(builds) do
        local state = "install"
        if published.sha256 == installed_sha256 then
            state = "installed"
        elseif not compatible(published, koreader, normalize) then
            state = "incompatible"
        end
        choices[#choices + 1] = { build = published, state = state }
    end
    return choices
end

--- Whether a zip entry belongs in the plugin folder, so a bad zip cannot
-- write anywhere else on the Kobo.
function Update.safeEntry(path)
    if type(path) ~= "string" then return false end
    if path:sub(1, #PLUGIN_FOLDER + 1) ~= PLUGIN_FOLDER .. "/" then return false end
    if path:find("\\", 1, true) or path:find("%z") then return false end
    for part in path:gmatch("[^/]+") do
        if part == ".." then return false end
    end
    return true
end

--- Blocking: fetch `url` into memory, signed in with `token` if given.
-- Callers run it once Wi-Fi is connected.
function Update.fetch(url, token)
    local http = require("socket.http")
    local socket = require("socket")
    local socketutil = require("socketutil")
    local TLS = require("humanbook/tls")
    local chunks, length = {}, 0
    socketutil:set_timeout(socketutil.FILE_BLOCK_TIMEOUT, socketutil.FILE_TOTAL_TIMEOUT)
    local code = socket.skip(1, http.request{
        url = url,
        method = "GET",
        redirect = false,
        create = url:match("^https://") and TLS.create() or nil,
        headers = {
            ["Accept-Encoding"] = "identity",
            ["Cache-Control"] = "no-cache",
            ["Authorization"] = token and token ~= "" and ("Bearer " .. token) or nil,
        },
        sink = function(chunk)
            if chunk then
                length = length + #chunk
                if length > MAX_DOWNLOAD then return nil, "download too large" end
                chunks[#chunks + 1] = chunk
            end
            return 1
        end,
    })
    socketutil:reset_timeout()
    if code ~= 200 then return nil, "HTTP " .. tostring(code) end
    return table.concat(chunks)
end

--- Fetch and check the builds this account may install.
function Update.available(base_url, token)
    local raw, err = Update.fetch(base_url .. "/kobo/updates", token)
    if not raw then return nil, err end
    local ok, decoded = pcall(require("json").decode, raw)
    if not ok then return nil, "invalid response" end
    return Update.parseUpdates(decoded)
end

local function remove(path)
    local lfs = require("libs/libkoreader-lfs")
    local mode = lfs.attributes(path, "mode")
    if mode == "directory" then return require("ffi/util").purgeDir(path) end
    if mode then return os.remove(path) end
    return true
end

--- Download the published build and put it in place of `plugin_dir`.
-- The new folder is unpacked beside the plugin and swapped in only once it is
-- complete, so a failed update leaves the working plugin as it was. The old
-- folder is kept as humanbook.koplugin.bak, which KOReader does not load.
function Update.install(published, base_url, token, plugin_dir)
    local util = require("util")
    local sha2 = require("ffi/sha2")
    local Archiver = require("ffi/archiver")

    local zip, err = Update.fetch(Update.zipUrl(base_url, published), token)
    if not zip then return nil, err end
    if sha2.sha256(zip) ~= published.sha256 then return nil, "the download is damaged (checksum mismatch)" end

    local parent = plugin_dir:gsub("/+$", ""):match("^(.*)/[^/]+$")
    if not parent then return nil, "cannot find the plugin folder" end
    local staging = parent .. "/.humanbook-update"
    remove(staging)
    util.makePath(staging)
    local zip_path = staging .. "/update.zip"
    local file = io.open(zip_path, "wb")
    if not file then return nil, "cannot write to the plugins folder" end
    file:write(zip)
    file:close()

    local reader = Archiver.Reader:new()
    if not reader:open(zip_path) then
        remove(staging)
        return nil, "cannot open the download: " .. tostring(reader.err)
    end
    local entries = {}
    for entry in reader:iterate() do
        if not Update.safeEntry(entry.path) then
            reader:close()
            remove(staging)
            return nil, "unexpected file in the download: " .. tostring(entry.path)
        end
        if entry.mode == "file" or entry.mode == "directory" then entries[#entries + 1] = entry.path end
    end
    for _, path in ipairs(entries) do
        local dest = staging .. "/" .. path
        if path:sub(-1) == "/" then
            util.makePath(dest)
        else
            util.makePath((dest:gsub("/[^/]+$", "")))
            if not reader:extractToPath(path, dest) then
                reader:close()
                remove(staging)
                return nil, "cannot unpack the download: " .. tostring(reader.err)
            end
        end
    end
    reader:close()

    local staged = staging .. "/" .. PLUGIN_FOLDER
    if not util.fileExists(staged .. "/main.lua") then
        remove(staging)
        return nil, "the download has no plugin in it"
    end
    local backup = plugin_dir .. ".bak"
    remove(backup)
    local moved, move_err = os.rename(plugin_dir, backup)
    if not moved then
        remove(staging)
        return nil, "cannot move the old plugin: " .. tostring(move_err)
    end
    local placed, place_err = os.rename(staged, plugin_dir)
    if not placed then
        os.rename(backup, plugin_dir)
        remove(staging)
        return nil, "cannot put the new plugin in place: " .. tostring(place_err)
    end
    remove(staging)
    return true
end

return Update
