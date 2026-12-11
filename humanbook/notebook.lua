--[[--
Two-way sync between KOReader's own annotations (page bookmarks and
highlights, with their notes) and the reader's notebook on Human Book.

Each KOReader annotation that has been synced carries `hb_id`, the id the
API stores it under, in KOReader's own per-book annotations. A per-book
shadow remembers what both sides last agreed on:

    shadow[id] = {
        kind,        -- "bookmark" or "highlight"
        note,        -- the server's note, as last seen
        local_note,  -- KOReader's note, as last sent
        updated,     -- the server's updatedAt, as last seen
        confirmed,   -- the server has it
        unplaced,    -- the server has it, but it could not be placed here
        alias,       -- shown here by another annotation (the same page or passage)
        rejected,    -- the server refused it: kept here, never sent again
    }

Local changes become queued operations (create, note, delete) that go out
whenever there is Wi-Fi, book open or not. Remote changes are merged only
once a book's queue is empty, so the shadow then matches the server, and
only while the book is open, since placing a mark needs its pages.

Conflicts keep the reader's marks: a highlight whose note changed here
while it was deleted elsewhere is created again, and two different edits
of one note keep both texts. A deliberate delete wins over an edit.

No KOReader dependencies, so it is tested with plain LuaJIT.
]]

local Notebook = {}

-- The API's limits (api/src/schemas AnnotationInput).
Notebook.TEXT_MAX = 5000
Notebook.NOTE_MAX = 10000
-- The web shows the start of a bookmarked page this long.
Notebook.EXCERPT_CHARS = 150

--- A JSON string, or nil: LuaJSON decodes null to a sentinel function.
function Notebook.str(value)
    return type(value) == "string" and value or nil
end

--- Cut to `max` characters without splitting a UTF-8 sequence.
function Notebook.clip(text, max)
    if type(text) ~= "string" then return nil end
    local count, cut = 0, #text
    for pos in text:gmatch("()[%z\1-\127\194-\244][\128-\191]*") do
        count = count + 1
        if count > max then
            cut = pos - 1
            break
        end
    end
    return text:sub(1, cut)
end

--- What a KOReader annotation is on Human Book: a highlight (any drawer,
-- with or without a note) or a page bookmark. Highlight styles and colours
-- stay on the Kobo.
function Notebook.kindOf(item)
    if type(item) ~= "table" or type(item.page) ~= "string" then return nil end
    if item.drawer then
        if type(item.pos0) == "string" and type(item.pos1) == "string" then return "highlight" end
        return nil
    end
    return "bookmark"
end

--- A highlight's note as the API stores it: none when blank, as the web
-- treats an emptied note. Notes on page bookmarks stay on the Kobo: the
-- API keeps notes on highlights only.
function Notebook.noteOf(item)
    if Notebook.kindOf(item) ~= "highlight" then return nil end
    local note = Notebook.str(item.note)
    if not note or not note:find("%S") then return nil end
    return Notebook.clip(note, Notebook.NOTE_MAX)
end

--- The start of a page as the web shows a bookmark: flattened, cut at a word.
function Notebook.excerpt(text)
    if type(text) ~= "string" then return nil end
    local flat = text:gsub("%s+", " "):match("^%s*(.-)%s*$")
    if flat == "" then return nil end
    local clipped = Notebook.clip(flat, Notebook.EXCERPT_CHARS)
    if clipped == flat then return flat end
    local space = clipped:match("^.*() ")
    if space and space > #clipped / 2 then clipped = clipped:sub(1, space - 1) end
    return (clipped:gsub("[%s,;:.]+$", "")) .. "…"
end

--- Whether two passages read the same, ignoring layout.
function Notebook.sameText(a, b)
    local function flat(text)
        return (text:gsub("\194\173", ""):gsub("%s+", " "):match("^%s*(.-)%s*$"))
    end
    return type(a) == "string" and type(b) == "string" and flat(a) == flat(b)
end

--- A random UUID (version 4) from 16 bytes.
function Notebook.uuid(random_hex)
    local hex = random_hex(16)
    local variant = string.format("%x", 8 + tonumber(hex:sub(17, 17), 16) % 4)
    return string.format("%s-%s-4%s-%s%s-%s", hex:sub(1, 8), hex:sub(9, 12), hex:sub(14, 16),
        variant, hex:sub(18, 20), hex:sub(21, 32))
end

--- Both notes when two devices changed one differently, the reader's here first.
function Notebook.mergeNotes(mine, theirs)
    if not mine or mine == theirs then return theirs end
    if not theirs then return mine end
    if mine:find(theirs, 1, true) then return mine end
    if theirs:find(mine, 1, true) then return theirs end
    return Notebook.clip(mine .. "\n\n" .. theirs, Notebook.NOTE_MAX)
end

local function sortedIds(map)
    local ids = {}
    for id in pairs(map) do ids[#ids + 1] = id end
    table.sort(ids)
    return ids
end

--- Compare KOReader's annotations with the shadow and turn what changed
-- here into operations. `locals` are {id, kind, note} for every annotation,
-- each already given an id; `build(local)` makes the body the API stores,
-- or nil when it cannot yet (the book's structure not loaded), in which
-- case the annotation waits for the next pass.
-- @treturn table operations, oldest first
function Notebook.diff(locals, shadow, build)
    local ops, seen = {}, {}
    for _, l in ipairs(locals) do
        seen[l.id] = true
        local entry = shadow[l.id]
        if not entry then
            local body = build(l)
            if body then
                ops[#ops + 1] = { op = "create", id = l.id, body = body }
                shadow[l.id] = { kind = l.kind, local_note = l.note }
            end
        elseif entry.kind == "highlight" and l.note ~= entry.local_note and not entry.rejected then
            ops[#ops + 1] = { op = "note", id = l.id, note = l.note, body = build(l) }
            entry.local_note = l.note
        end
    end
    for _, id in ipairs(sortedIds(shadow)) do
        local entry = shadow[id]
        local present = seen[id] or entry.alias and seen[entry.alias]
        if not present and not entry.unplaced then
            ops[#ops + 1] = { op = "delete", id = id }
            shadow[id] = nil
        end
    end
    return ops
end

--- Queue an operation, folding it into one for the same mark that has not
-- gone yet. A delete replaces whatever was queued, since a create that
-- timed out may still have reached the server. `sending` is the operation
-- in flight, which is left alone.
function Notebook.enqueue(queue, slug, op, sending)
    op.slug = slug
    for i = #queue, 1, -1 do
        local queued = queue[i]
        if queued ~= sending and queued.slug == slug and queued.id == op.id then
            if op.op == "delete" then
                queue[i] = op
                return queue
            elseif op.op == "note" and (queued.op == "create" or queued.op == "note") then
                if queued.body then queued.body.note = op.note end
                queued.note = op.note
                if op.body and queued.op == "note" then queued.body = op.body end
                return queue
            end
            break
        end
    end
    queue[#queue + 1] = op
    return queue
end

function Notebook.pending(queue, slug)
    for _, op in ipairs(queue) do
        if op.slug == slug then return true end
    end
    return false
end

--- Whether a book's queued note changes need the server's copy first.
function Notebook.needsRebase(queue, slug)
    for _, op in ipairs(queue) do
        if op.slug == slug and op.op == "note" then return true end
    end
    return false
end

--- Adjust a queued note change against the server's copy just fetched: a
-- highlight deleted elsewhere is created again with its note, and a note
-- changed elsewhere too keeps both texts.
function Notebook.rebase(op, remote_by_id, entry)
    if op.op ~= "note" then return op end
    local remote = remote_by_id[op.id]
    if not remote then
        if op.body then
            op.op = "create"
            op.body.note = op.note
        end
        return op
    end
    local theirs = Notebook.str(remote.note)
    if entry and entry.updated and remote.updatedAt ~= entry.updated and theirs ~= entry.note and theirs ~= op.note then
        op.note = Notebook.mergeNotes(op.note, theirs)
        if op.body then op.body.note = op.note end
    end
    return op
end

-- Positions go up about once a page while reading, and every few seconds
-- while skimming. Fetching the notebook at most this often keeps a page
-- turn from costing a full download of a heavily marked book, while a mark
-- made elsewhere still shows within a page or two.
Notebook.FETCH_GAP = 15

--- Whether a position upload for the open book should also sync its
-- notebook: not while one is running, nor within FETCH_GAP of the last.
function Notebook.dueAfterPositions(syncing, last_sync, now)
    if syncing then return false end
    return last_sync == nil or now - last_sync >= Notebook.FETCH_GAP
end

--- Whether a failed request is worth sending again later.
function Notebook.shouldRetry(status)
    return status == nil or status == 401 or status == 408 or status == 429 or status >= 500
end

--- Record a reply in the shadow.
-- @treturn string "done", "retry", "recreate" (a note change for a mark the
-- server no longer has: send it as a create) or "drop"
function Notebook.applyResult(shadow, op, status, data)
    local entry = shadow[op.id]
    if op.op == "delete" then
        if status == 204 or status == 200 or status == 404 then return "done" end
        return Notebook.shouldRetry(status) and "retry" or "drop"
    end
    if status == 200 or status == 201 then
        if entry and type(data) == "table" then
            entry.confirmed = true
            entry.note = Notebook.str(data.note)
            entry.updated = Notebook.str(data.updatedAt)
        end
        return "done"
    end
    if Notebook.shouldRetry(status) then return "retry" end
    if op.op == "note" and status == 404 and op.body then
        op.op = "create"
        op.body.note = op.note
        return "recreate"
    end
    -- Refused for good (a malformed mark, an id another book holds, a book
    -- gone from the library): kept here, not sent again, never deleted here
    -- for being missing there.
    if entry then
        entry.rejected = true
        entry.confirmed = nil
    end
    return "drop"
end

--- Merge the server's notebook into KOReader's, once the book's queue is
-- empty. `remote` is the API's list; `locals` maps ids to KOReader's
-- {id, kind, note}. `handlers`:
--   place(annotation) -> "placed", "alias", id or nil: add a mark made elsewhere,
--     returning "placed", or the id of a local mark already showing it, or nil
--   remove(id): delete a mark deleted elsewhere
--   note(id, note): change a note changed elsewhere
-- Saved chats are left alone: KOReader has nowhere to show them.
function Notebook.merge(remote, shadow, locals, handlers)
    local by_id = {}
    for _, annotation in ipairs(remote or {}) do
        local kind = Notebook.str(annotation.kind)
        local id = Notebook.str(annotation.id)
        if id and (kind == "bookmark" or kind == "highlight") then
            by_id[id] = annotation
            local entry = shadow[id]
            local note = kind == "highlight" and Notebook.str(annotation.note) or nil
            local l = locals[id]
            if l then
                entry = entry or { kind = l.kind, local_note = l.note }
                shadow[id] = entry
                if entry.kind == "highlight" and note ~= l.note and l.note == entry.local_note then
                    handlers.note(id, note)
                    entry.local_note = note
                end
                entry.confirmed, entry.unplaced, entry.rejected = true, nil, nil
                entry.note, entry.updated = note, Notebook.str(annotation.updatedAt)
            elseif not (entry and entry.alias) then
                local placed = handlers.place(annotation)
                shadow[id] = {
                    kind = kind, note = note, local_note = note, updated = Notebook.str(annotation.updatedAt),
                    confirmed = true,
                    unplaced = not placed or nil,
                    alias = placed and placed ~= "placed" and placed or nil,
                }
            end
        end
    end
    for _, id in ipairs(sortedIds(shadow)) do
        local entry = shadow[id]
        if not by_id[id] and (entry.confirmed or entry.unplaced) then
            if locals[id] then handlers.remove(id) end
            shadow[id] = nil
        end
    end
    return by_id
end

return Notebook
