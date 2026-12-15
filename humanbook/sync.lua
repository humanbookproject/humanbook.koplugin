--[[--
Cross-device reading positions: the events this device reports to Human Book, the
offline queue that holds them, and when to offer another device's position.

Every position is reported with the time it was read on this device, so a
queue sent days later lands as history instead of overwriting newer progress
from the reader's phone or browser.

This module has no KOReader dependencies so it can be tested with plain LuaJIT.
]]

local Sync = {}

Sync.CLIENT = "kobo"
-- KOSync keeps up to 200 queued pushes; the API accepts up to 200 per request.
Sync.QUEUE_CAP = 200
Sync.BATCH_SIZE = 100
-- Closer than this is the same page or the next one: not worth interrupting for.
Sync.MIN_OFFER_DISTANCE = 3
-- More pages than this between two samples, with nothing on the location
-- stack, is a jump KOReader did not record (a percentage tap, say).
Sync.MAX_PAGE_STEP = 10
Sync.MAX_LOCATOR = 2000

local MODELS = {
    Kobo_spaBW = "Kobo Clara BW",
    Kobo_spaColour = "Kobo Clara Colour",
    Kobo_monza = "Kobo Libra Colour",
    Kobo_condor = "Kobo Elipsa 2E",
    Kobo_goldfinch = "Kobo Clara 2E",
    Kobo_io = "Kobo Libra 2",
    Kobo_cadmus = "Kobo Sage",
    Kobo_europa = "Kobo Elipsa",
    Kobo_luna = "Kobo Nia",
    Kobo_storm = "Kobo Libra H2O",
    Kobo_frost = "Kobo Forma",
    Kobo_nova = "Kobo Clara HD",
}

--- A name the reader recognises in "Reading on …" on their other devices.
function Sync.deviceName(model, is_emulator)
    if is_emulator then return "KOReader emulator" end
    if MODELS[model] then return MODELS[model] end
    if type(model) == "string" and model ~= "" then
        local codename = model:match("^Kobo_(.+)$")
        return codename and ("Kobo (" .. codename .. ")") or ("KOReader on " .. model)
    end
    return "KOReader"
end

function Sync.randomHex(bytes, read_random)
    local raw = read_random and read_random(bytes)
    if type(raw) ~= "string" or #raw < bytes then
        local chars = {}
        for i = 1, bytes do chars[i] = string.char(math.random(0, 255)) end
        raw = table.concat(chars)
    end
    return (raw:sub(1, bytes):gsub(".", function(c) return string.format("%02x", c:byte()) end))
end

function Sync.isoTime(epoch)
    return os.date("!%Y-%m-%dT%H:%M:%SZ", epoch)
end

-- Days since 1970-01-01 for a proleptic Gregorian date (Howard Hinnant's
-- algorithm), so ISO times parse as UTC whatever the device's time zone.
local function daysFromCivil(y, m, d)
    if m <= 2 then y = y - 1 end
    local era = math.floor(y / 400)
    local yoe = y - era * 400
    local mp = (m + 9) % 12
    local doy = math.floor((153 * mp + 2) / 5) + d - 1
    local doe = yoe * 365 + math.floor(yoe / 4) - math.floor(yoe / 100) + doy
    return era * 146097 + doe - 719468
end

function Sync.parseIso(iso)
    if type(iso) ~= "string" then return nil end
    local y, mo, d, h, mi, s = iso:match("^(%d%d%d%d)-(%d%d)-(%d%d)T(%d%d):(%d%d):(%d%d)")
    if not y then return nil end
    local t = daysFromCivil(tonumber(y), tonumber(mo), tonumber(d)) * 86400
        + tonumber(h) * 3600 + tonumber(mi) * 60 + tonumber(s)
    local fraction = iso:match("T%d%d:%d%d:%d%d%.(%d+)")
    if fraction then t = t + tonumber("0." .. fraction) end
    local sign, oh, om = iso:match("([+-])(%d%d):?(%d%d)$")
    if sign then
        local offset = tonumber(oh) * 3600 + tonumber(om) * 60
        t = sign == "+" and t - offset or t + offset
    end
    return t
end

--- How another device is named in prompts. By kind rather than model, the
-- same on every device: "Chrome on Mac" or "Kobo Clara BW" mean less at a glance.
function Sync.deviceLabel(client, device_name)
    local name = type(device_name) == "string" and device_name ~= "" and device_name or nil
    if client == "web" then return "Web" end
    if client == "ios" then return name and name:sub(1, 4) == "iPad" and "iPad" or "iPhone" end
    if client == "kobo" then return "Kobo" end
    if client == "mcp" then return "AI assistant" end
    if client == "legacy" then return "Earlier version" end
    return name or (type(client) == "string" and client ~= "" and client) or "another device"
end

-- Reading is the default and goes unsaid.
local MODES = { listen = "listening", talk = "talking" }

--- The mode worth naming: none for the AI assistant, which records its moves
-- as talk, or for positions saved before devices were told apart.
function Sync.modeText(modality, client)
    if client == "mcp" or client == "legacy" then return nil end
    return MODES[modality]
end

--- A share of the book as a whole percent, rounded as the web and phone round it.
function Sync.percent(fraction)
    local value = tonumber(fraction) or 0
    return math.floor(math.max(0, math.min(1, value)) * 100 + 0.5)
end

--- "just now", "5 min ago", "2 h ago", "3 days ago", as the web and phone say it.
function Sync.age(iso, now)
    local t = Sync.parseIso(iso)
    if not t then return nil end
    local minutes = math.max(0, math.floor((now - t) / 60 + 0.5))
    if minutes < 1 then return "just now" end
    if minutes < 60 then return minutes .. " min ago" end
    local hours = math.floor(minutes / 60 + 0.5)
    if hours < 48 then return hours .. " h ago" end
    return math.floor(hours / 24 + 0.5) .. " days ago"
end

--- Build a position event as the API expects it.
-- `fields`: id, chunk_index, percentage, locator, cause, session_id,
-- device_id, device_name, at (epoch seconds when it was read).
function Sync.event(fields)
    local percentage = tonumber(fields.percentage)
    if percentage then percentage = math.max(0, math.min(1, percentage)) end
    local locator = type(fields.locator) == "string" and fields.locator ~= "" and fields.locator or nil
    if locator and #locator > Sync.MAX_LOCATOR then locator = nil end
    return {
        id = fields.id,
        chunkIndex = fields.chunk_index,
        percentage = percentage,
        locator = locator,
        occurredAt = Sync.isoTime(fields.at),
        deviceId = fields.device_id,
        deviceName = fields.device_name,
        client = Sync.CLIENT,
        sessionId = fields.session_id,
        modality = "read",
        cause = fields.cause,
    }
end

--- How the reader reached this page. KOReader pushes its location stack
-- before every jump (contents, links, search, go to, skim) and pops it on
-- "go back", so the stack depth tells a jump from a page turn.
-- `prev` and `now` are {stack_depth, page}.
function Sync.classifyMove(prev, now)
    if not prev then return "page" end
    if now.stack_depth > prev.stack_depth then return "jump" end
    if now.stack_depth < prev.stack_depth then return "back" end
    if prev.page and now.page and math.abs(now.page - prev.page) > Sync.MAX_PAGE_STEP then
        return "jump"
    end
    return "page"
end

--- Add an event to the queue, keeping it small enough for weeks offline.
-- A run of page turns in one session collapses to the newest position plus,
-- when the reader paged back, the furthest one, so the server still learns
-- both where they are and how far they got. Events being sent (`locked` ids)
-- are never touched.
function Sync.enqueue(queue, slug, event, locked)
    locked = locked or {}
    if event.cause == "page" then
        local first = #queue + 1
        while first > 1 do
            local prev = queue[first - 1]
            if prev.slug ~= slug or prev.event.cause ~= "page" or prev.event.sessionId ~= event.sessionId
                or locked[prev.event.id] then
                break
            end
            first = first - 1
        end
        local furthest
        for i = first, #queue do
            local queued = queue[i]
            if queued.event.chunkIndex > event.chunkIndex
                and (not furthest or queued.event.chunkIndex > furthest.event.chunkIndex) then
                furthest = queued
            end
        end
        for i = #queue, first, -1 do table.remove(queue, i) end
        if furthest then queue[#queue + 1] = furthest end
    end
    queue[#queue + 1] = { slug = slug, event = event }
    -- Over the cap the oldest go first: they are the least likely to matter,
    -- since newer positions from any device outrank them anyway.
    local i = 1
    while #queue > Sync.QUEUE_CAP and i <= #queue do
        if locked[queue[i].event.id] then
            i = i + 1
        else
            table.remove(queue, i)
        end
    end
    return queue
end

--- The next request to send: queued events for the oldest queued book.
-- @treturn string|nil slug
-- @treturn table events
function Sync.nextBatch(queue, limit)
    if #queue == 0 then return nil, {} end
    local slug = queue[1].slug
    local events = {}
    for _, item in ipairs(queue) do
        if item.slug == slug then
            events[#events + 1] = item.event
            if #events >= limit then break end
        end
    end
    return slug, events
end

function Sync.remove(queue, ids)
    local kept = {}
    for _, item in ipairs(queue) do
        if not ids[item.event.id] then kept[#kept + 1] = item end
    end
    return kept
end

--- Whether a failed send should be retried. A rejected batch (a book that
-- was deleted, an event the server cannot read) would fail forever.
function Sync.shouldRetry(status)
    return status == nil or status == 401 or status == 408 or status == 429 or status >= 500
end

function Sync.positionKey(latest)
    if type(latest.eventId) == "string" then return latest.eventId end
    return tostring(latest.deviceId) .. "@" .. tostring(latest.at)
end

--- Whether to offer the reader the newest position from another device.
-- `opts`: device_id, current_chunk (nil if unknown), dismissed (a key the
-- reader already declined), local_at (last local reading time), now (epoch seconds).
-- Chapter names are left out: many books have none, or only numbers.
-- @treturn table|nil offer {chunk_index, percent, device, mode, age, detail, key};
-- detail reads "iPhone · listening · 2 h ago"
-- @treturn string reason when there is nothing to offer
function Sync.offer(position, opts)
    local latest = type(position) == "table" and position.latest
    if type(latest) ~= "table" or type(latest.chunkIndex) ~= "number" then return nil, "no position" end
    if latest.deviceId == opts.device_id then return nil, "this device" end
    local local_at = Sync.parseIso(opts.local_at)
    local remote_at = Sync.parseIso(latest.at)
    if local_at and (not remote_at or remote_at <= local_at) then return nil, "local is newer" end
    if opts.current_chunk and (opts.precise and opts.visible(latest.locator)
        or not opts.precise and math.abs(latest.chunkIndex - opts.current_chunk) < Sync.MIN_OFFER_DISTANCE) then
        return nil, "already here"
    end
    local key = Sync.positionKey(latest)
    if opts.dismissed == key then return nil, "dismissed" end
    local device = Sync.deviceLabel(latest.client, latest.deviceName)
    local mode = Sync.modeText(latest.modality, latest.client)
    local age = Sync.age(latest.at, opts.now)
    local parts = { device }
    if mode then parts[#parts + 1] = mode end
    if age then parts[#parts + 1] = age end
    return {
        chunk_index = latest.chunkIndex,
        locator = latest.locator,
        percent = Sync.percent(latest.percentage),
        device = device,
        mode = mode,
        age = age,
        detail = table.concat(parts, " · "),
        key = key,
    }
end

--- The library's progress label: nothing until the book is started, so an
-- unopened book does not read "0%"; then where the reader is now, as on the
-- web, so the label matches the page the book opens at.
function Sync.progressLabel(entry)
    if type(entry) ~= "table" or type(entry.positionAt) ~= "string" then return nil end
    local percentage = tonumber(entry.currentPercentage)
    if not percentage then return nil end
    return string.format("%d%%", Sync.percent(percentage))
end

--- The library as this Kobo keeps it between connections: ready books only,
-- with the fields the list, downloads and positions use. JSON nulls (functions
-- in LuaJSON) and other values settings files cannot hold are left out.
-- @tparam table entries GET /library
-- @treturn table entries, in library order
function Sync.savedLibrary(entries)
    local saved = {}
    for _, entry in ipairs(type(entries) == "table" and entries or {}) do
        local book = type(entry) == "table" and entry.book
        if type(book) == "table" and book.status == "ready" and type(book.slug) == "string"
                and (type(book.id) == "string" or type(book.id) == "number") then
            saved[#saved + 1] = {
                positionAt = type(entry.positionAt) == "string" and entry.positionAt or nil,
                currentPercentage = tonumber(entry.currentPercentage),
                book = {
                    id = book.id,
                    slug = book.slug,
                    title = type(book.title) == "string" and book.title or book.slug,
                    status = book.status,
                    updatedAt = type(book.updatedAt) == "string" and book.updatedAt or nil,
                },
            }
        end
    end
    return saved
end

--- Record a position read on this Kobo in the saved library, as the server
-- will once it is uploaded: the book's progress becomes the event's and the
-- book moves to the top, where the server puts the book read last. Wi-Fi is
-- mostly off, so without this the library shows the last Sync's order and
-- progress until the next one.
-- @tparam table saved Sync.savedLibrary's list, changed in place
-- @tparam string slug
-- @tparam table event Sync.event
-- @treturn boolean whether the library changed
function Sync.readInLibrary(saved, slug, event)
    if type(saved) ~= "table" or type(event) ~= "table" then return false end
    local at = Sync.parseIso(event.occurredAt)
    if not at then return false end
    for i, entry in ipairs(saved) do
        if type(entry) == "table" and type(entry.book) == "table" and entry.book.slug == slug then
            local known = Sync.parseIso(entry.positionAt)
            if known and known > at then return false end
            entry.positionAt = event.occurredAt
            if event.percentage then entry.currentPercentage = event.percentage end
            table.remove(saved, i)
            table.insert(saved, 1, entry)
            return true
        end
    end
    return false
end

--- How long ago, in its largest whole unit: "now" under a minute (or when the
-- clock was set back), else "minute", "hour" or "day" and how many.
function Sync.elapsed(seconds)
    seconds = tonumber(seconds) or 0
    if seconds < 60 then return "now" end
    if seconds < 3600 then return "minute", math.floor(seconds / 60) end
    if seconds < 86400 then return "hour", math.floor(seconds / 3600) end
    return "day", math.floor(seconds / 86400)
end

function Sync.escapePath(segment)
    return (tostring(segment):gsub("[^%w%-%._~]", function(c) return string.format("%%%02X", c:byte()) end))
end

--- The books Sync fetches: ready library books whose file is missing here,
-- or edited on the server since the copy here was made (`version(book_id)`
-- is the `updatedAt` the copy was made from, nil for none). The open book is
-- left alone: KOReader is reading its file.
-- @tparam table entries the library, each with `.book`
-- @tparam table opts `exists(book)`, `version(book_id)`, `is_open(book)`
-- @treturn table books, in library order
function Sync.toDownload(entries, opts)
    local books = {}
    for _, entry in ipairs(entries or {}) do
        local book = entry.book
        if type(book) == "table" and book.status == "ready" and not opts.is_open(book) then
            local version = opts.version(book.id)
            local edited = version ~= nil and version ~= book.updatedAt
            if edited or not opts.exists(book) then books[#books + 1] = book end
        end
    end
    return books
end

return Sync
