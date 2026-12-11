--[[--
Keeps KOReader's own bookmarks, highlights and notes in step with the
reader's notebook on Human Book (humanbook/notebook.lua has the rules).

There is no notebook screen on the Kobo: readers use KOReader's highlight,
note and bookmark controls and its Bookmarks list. Marks made here go up
with a CFI the web and iPhone readers draw (humanbook/cfi.lua), and marks
made there are added to KOReader's annotations at the same words.

Saved chats stay on the server: KOReader has nowhere to show them.
]]

local DataStorage = require("datastorage")
local Event = require("ui/event")
local JSON = require("json")
local LuaSettings = require("luasettings")
local NetworkMgr = require("ui/network/manager")
local UIManager = require("ui/uimanager")
local logger = require("logger")
local _ = require("gettext")
local T = require("ffi/util").template

local Cfi = require("humanbook/cfi")
local Notebook = require("humanbook/notebook")
local Position = require("humanbook/position")
local Sync = require("humanbook/sync")

local NotebookSync = {}
NotebookSync.__index = NotebookSync

-- Annotation edits settle (a highlight, then its note) before they go up.
local CHANGE_DELAY = 2
local RETRY_DELAY = 60
-- Marks the book's sidecar as synced, so a sidecar KOReader reset (Reset
-- this document) is told from one whose marks were all deleted, which
-- would otherwise delete the whole notebook on the server.
local SYNCED_KEY = "humanbook_notebook_synced"

function NotebookSync:new(plugin, read_random)
    local o = setmetatable({ plugin = plugin }, self)
    o.newId = function() return Notebook.uuid(function(n) return Sync.randomHex(n, read_random) end) end
    o.store = LuaSettings:open(DataStorage:getSettingsDir() .. "/humanbook_notebook.lua")
    o.queue = o.store:readSetting("queue", {})
    o.books = o.store:readSetting("books", {})
    o.clock = os.time
    o.change_task = function() o:changed(true) end
    o.retry_task = function() o:flush() end
    return o
end

function NotebookSync:save()
    self.store:saveSetting("queue", self.queue)
    self.store:saveSetting("books", self.books)
    self.store:flush()
    os.remove(self.store.file .. ".old")
end

function NotebookSync:ui() return self.plugin.ui end

--- The open book, when its marks can sync: a Human Book EPUB, signed in,
-- with its structure loaded (marks are placed through its chunks).
function NotebookSync:context()
    local tracking = self.plugin.tracking
    local ui = self:ui()
    if not (tracking and tracking.structure and ui.rolling and ui.document and ui.annotation) then return nil end
    if self.document ~= ui.document then
        self.document, self.files, self.texts = ui.document, {}, {}
    end
    return {
        slug = tracking.book.slug,
        structure = tracking.structure,
        fragments = self.plugin:fragmentsFor(tracking.structure),
        doc = ui.document,
    }
end

function NotebookSync:shadow(slug)
    self.books[slug] = self.books[slug] or {}
    return self.books[slug]
end

-- Mapping -------------------------------------------------------------------

--- crengine's texts of an element's text nodes, for lining them up with the file's.
function NotebookSync:crengineTexts(doc, element_xp)
    local cached = self.texts[element_xp]
    if cached then return cached end
    local list = {}
    while true do
        local xp = string.format("%s/text()[%d].0", element_xp, #list + 1)
        if not doc:isXPointerInDocument(xp) then break end
        list[#list + 1] = doc:getTextFromXPointer(xp) or ""
    end
    self.texts[element_xp] = list
    return list
end

--- The spine item's file, parsed, with what Cfi needs to read crengine.
function NotebookSync:fileContext(ctx, spine_index)
    local fragment = ctx.fragments.fragment[spine_index]
    local source = fragment and ctx.fragments.sources and ctx.fragments.sources[fragment]
    if not source then return nil end
    local file = self.files[spine_index]
    if file == nil then
        local ok, content = pcall(ctx.doc.getDocumentFileContent, ctx.doc, source)
        file = ok and Cfi.parseXhtml(content) or false
        self.files[spine_index] = file
    end
    if not file then return nil end
    return {
        document = file,
        fragment = fragment,
        texts = function(element_xp) return self:crengineTexts(ctx.doc, element_xp) end,
    }
end

--- An XPointer as a place in its spine item's file.
function NotebookSync:placeOf(ctx, xpointer)
    local fragment = Position.parseDocFragment(xpointer)
    local spine_index = fragment and ctx.fragments.spine[fragment]
    local file = spine_index and self:fileContext(ctx, spine_index)
    if not file then return nil end
    local place = Cfi.placeOfXPointer(xpointer, file)
    return place, spine_index
end

--- One end of a parsed CFI as an XPointer KOReader writes at this DOM version.
function NotebookSync:xpointerOf(ctx, spine_index, point)
    local file = self:fileContext(ctx, spine_index)
    if not file then return nil end
    local place = Cfi.placeOfSteps(file.document, point)
    local xp = place and Cfi.xpointerOfPlace(place, file)
    if not xp then return nil end
    xp = ctx.doc:getNormalizedXPointer(xp) or xp
    return ctx.doc:isXPointerInDocument(xp) and xp or nil
end

function NotebookSync:chunkAt(ctx, xpointer)
    local chunk = Position.chunkAt(ctx.structure, ctx.fragments, xpointer, self.plugin:compareXPointers())
    return chunk and chunk.index
end

function NotebookSync:percentAt(ctx, xpointer)
    local pages = ctx.doc:getPageCount()
    local page = ctx.doc:getPageFromXPointer(xpointer)
    if not (pages and page and pages > 1) then return nil end
    return math.max(0, math.min(1, (page - 1) / (pages - 1)))
end

--- The text at the top of a bookmarked page, as the web shows a bookmark.
function NotebookSync:pageText(ctx, xpointer)
    local doc = ctx.doc
    local page = doc:getPageFromXPointer(xpointer)
    local next_xp = page and page < doc:getPageCount() and doc:getPageXPointer(page + 1)
    local text = next_xp and doc:getTextFromXPointers(xpointer, next_xp) or doc:getTextFromXPointer(xpointer)
    return Notebook.excerpt(text)
end

--- What the API stores for a KOReader annotation. A highlight across two
-- chapters has no CFI the web can draw; it goes without one, so it is
-- still listed in the notebook there.
function NotebookSync:body(ctx, l)
    local item = l.item
    local locator, at
    if l.kind == "highlight" then
        at = item.pos0
        local from, spine = self:placeOf(ctx, item.pos0)
        local to, end_spine = self:placeOf(ctx, item.pos1)
        if from and to and spine == end_spine then locator = Cfi.range(spine, from, to) end
    else
        at = item.page
        local place, spine = self:placeOf(ctx, item.page)
        if place then locator = Cfi.point(spine, place) end
    end
    if not locator then logger.warn("Human Book: no CFI for annotation", l.id, at) end
    local chapter = Notebook.str(item.chapter)
    return {
        id = l.id,
        kind = l.kind,
        chunkIndex = self:chunkAt(ctx, at) or (self.plugin.tracking and self.plugin.tracking.chunk) or 0,
        percentage = self:percentAt(ctx, at),
        locator = locator,
        sectionLabel = chapter and chapter ~= "" and Notebook.clip(chapter, 500) or nil,
        text = Notebook.clip(l.kind == "highlight" and Notebook.str(item.text) or self:pageText(ctx, at), Notebook.TEXT_MAX),
        note = l.note,
    }
end

-- KOReader's annotations ------------------------------------------------------

--- Every annotation as {id, kind, note, item}, giving new ones an id.
function NotebookSync:locals()
    local list, by_id, assigned = {}, {}, false
    for _, item in ipairs(self:ui().annotation.annotations) do
        local kind = Notebook.kindOf(item)
        if kind then
            if type(item.hb_id) ~= "string" then
                item.hb_id = self.newId()
                assigned = true
            end
            local l = { id = item.hb_id, kind = kind, note = Notebook.noteOf(item), item = item }
            -- A copied annotation (an import, say) keeps the id it came with;
            -- the second is given its own.
            if by_id[l.id] then
                item.hb_id = self.newId()
                l.id, assigned = item.hb_id, true
            end
            list[#list + 1] = l
            by_id[l.id] = l
        end
    end
    -- The ids are what keep a mark from being sent twice, so they go to the
    -- book's sidecar at once rather than when KOReader next saves it.
    if assigned then self:saveSidecar() end
    return list, by_id
end

function NotebookSync:saveSidecar()
    local ui = self:ui()
    ui.doc_settings:saveSetting("annotations", ui.annotation.annotations)
    ui.doc_settings:flush()
end

function NotebookSync:indexOf(id)
    for i, item in ipairs(self:ui().annotation.annotations) do
        if item.hb_id == id then return i, item end
    end
end

function NotebookSync:broadcast(payload)
    self.applying = true
    self:ui():handleEvent(Event:new("AnnotationsModified", payload))
    self.applying = false
end

function NotebookSync:localTime(iso)
    local t = Sync.parseIso(Notebook.str(iso))
    return t and os.date("%Y-%m-%d %H:%M:%S", t) or nil
end

function NotebookSync:chapterAt(xpointer)
    local chapter = self:ui().toc:getTocTitleByPage(xpointer)
    return chapter ~= "" and chapter or nil
end

--- Add a highlight made elsewhere at its words, in KOReader's own style.
-- @treturn string|nil "placed", the id of a local highlight already there, or nil
function NotebookSync:placeHighlight(ctx, annotation)
    local parsed = Cfi.parse(Notebook.str(annotation.locator))
    if not (parsed and parsed.finish) then return nil end
    local pos0 = self:xpointerOf(ctx, parsed.spine_index, parsed.start)
    local pos1 = self:xpointerOf(ctx, parsed.spine_index, parsed.finish)
    if not (pos0 and pos1) or (ctx.doc:compareXPointers(pos0, pos1) or 0) <= 0 then return nil end
    local text = ctx.doc:getTextFromXPointers(pos0, pos1)
    local wanted = Notebook.str(annotation.text)
    -- A passage that reads differently here is a different copy of the
    -- book: better not shown than shown on the wrong words.
    if wanted and not Notebook.sameText(text, wanted) then
        logger.warn("Human Book: highlight", annotation.id, "reads differently here; not shown")
        return nil
    end
    for _, item in ipairs(self:ui().annotation.annotations) do
        if item.drawer and item.pos0 == pos0 and item.pos1 == pos1 then return item.hb_id end
    end
    local ui = self:ui()
    local note = Notebook.str(annotation.note)
    local item = {
        page = pos0, pos0 = pos0, pos1 = pos1,
        text = wanted or text,
        note = note,
        drawer = ui.view.highlight.saved_drawer,
        color = ui.view.highlight.saved_color,
        chapter = self:chapterAt(pos0),
        datetime = self:localTime(annotation.createdAt),
        hb_id = annotation.id,
    }
    local index = ui.annotation:addItem(item)
    self:broadcast({ item, nb_highlights_added = note and 0 or 1, nb_notes_added = note and 1 or 0, index_modified = index })
    return "placed"
end

--- Add a page bookmark made elsewhere on the page it marks.
function NotebookSync:placeBookmark(ctx, annotation)
    local parsed = Cfi.parse(Notebook.str(annotation.locator))
    local xp = parsed and self:xpointerOf(ctx, parsed.spine_index, parsed.start)
    if not xp then
        -- No CFI here (a mark made by an assistant, say): the chunk's start.
        local chunk = type(annotation.chunkIndex) == "number" and Position.chunkByIndex(ctx.structure, annotation.chunkIndex)
        xp = chunk and Position.chunkXPointer(chunk, ctx.fragments)
        if not (xp and ctx.doc:isXPointerInDocument(xp)) then return nil end
    end
    local ui = self:ui()
    local existing = ui.bookmark:getDogearBookmarkIndex(xp)
    if existing then return ui.annotation.annotations[existing].hb_id end
    local chapter = self:chapterAt(xp)
    local item = {
        page = xp,
        text = chapter and T(_("in %1"), chapter) or nil,
        chapter = chapter,
        datetime = self:localTime(annotation.createdAt),
        hb_id = annotation.id,
    }
    local index = ui.annotation:addItem(item)
    self:broadcast({ item, index_modified = index })
    return "placed"
end

function NotebookSync:remove(id)
    local index, item = self:indexOf(id)
    if not index then return end
    local ui = self:ui()
    self.applying = true
    if item.drawer then
        ui.highlight:deleteHighlight(index)
    else
        ui.bookmark:removeItemByIndex(index)
    end
    self.applying = false
end

function NotebookSync:setNote(id, note)
    local _, item = self:indexOf(id)
    if not item then return end
    local had = Notebook.noteOf(item) ~= nil
    item.note = note
    local has = note ~= nil
    local payload = { item }
    if had ~= has then
        payload.nb_highlights_added = has and -1 or 1
        payload.nb_notes_added = has and 1 or -1
    end
    self:broadcast(payload)
end

-- Syncing -------------------------------------------------------------------

--- Queue what changed in the open book's annotations since the last pass.
-- `later` waits for a burst of edits to settle.
function NotebookSync:changed(now)
    if self.applying then return end
    if not now then
        UIManager:unschedule(self.change_task)
        UIManager:scheduleIn(CHANGE_DELAY, self.change_task)
        return
    end
    UIManager:unschedule(self.change_task)
    if self:collect() then self:flush() end
end

--- Diff the open book against its shadow and queue the operations.
-- @treturn boolean whether anything was queued
function NotebookSync:collect()
    local ctx = self:context()
    if not ctx then return false end
    local ui = self:ui()
    local shadow = self:shadow(ctx.slug)
    if next(shadow) and not ui.doc_settings:isTrue(SYNCED_KEY) then
        -- The sidecar was reset: its marks were not deleted by the reader.
        logger.info("Human Book: annotations sidecar reset for", ctx.slug, "; syncing afresh")
        self.books[ctx.slug] = {}
        shadow = self.books[ctx.slug]
    end
    local locals = self:locals()
    local ops = Notebook.diff(locals, shadow, function(l) return self:body(ctx, l) end)
    for _, op in ipairs(ops) do Notebook.enqueue(self.queue, ctx.slug, op, self.sending) end
    if next(shadow) and not ui.doc_settings:isTrue(SYNCED_KEY) then
        ui.doc_settings:makeTrue(SYNCED_KEY)
        self:saveSidecar()
    end
    if #ops > 0 then
        logger.dbg("Human Book: queued", #ops, "annotation changes for", ctx.slug)
        self:save()
    end
    return #ops > 0
end

function NotebookSync:path(slug, id)
    local path = "/library/" .. Sync.escapePath(slug) .. "/annotations"
    return id and path .. "/" .. Sync.escapePath(id) or path
end

function NotebookSync:finish(err)
    self.flushing, self.sending = false, nil
    local waiters = self.waiters or {}
    self.waiters = nil
    for _, done in ipairs(waiters) do done(err) end
end

--- Send queued changes, book open or not, one at a time. Never turns
-- Wi-Fi on: they go when it next connects. `done(err)` after all or on failure.
function NotebookSync:flush(done)
    if done then
        self.waiters = self.waiters or {}
        self.waiters[#self.waiters + 1] = done
    end
    if self.flushing then return end
    if #self.queue == 0 then self:finish(); return end
    local plugin = self.plugin
    if plugin.suspended or not plugin:signedIn() or not NetworkMgr:isConnected() then
        self:finish(_("Highlights saved on this Kobo. Connect to Wi-Fi and sync again."))
        return
    end
    self.flushing = true
    self.rebased = {}
    self:sendNext()
end

function NotebookSync:sendNext()
    local op = self.queue[1]
    if not op then
        self:finish()
        return
    end
    local plugin = self.plugin
    local shadow = self:shadow(op.slug)
    if Notebook.needsRebase(self.queue, op.slug) and not self.rebased[op.slug] then
        plugin:apiRequest("GET", self:path(op.slug), nil, function(status, data)
            if status == 200 and type(data) == "table" and type(data.annotations) == "table" then
                local by_id = {}
                for _, a in ipairs(data.annotations) do
                    if Notebook.str(a.id) then by_id[a.id] = a end
                end
                for _, queued in ipairs(self.queue) do
                    if queued.slug == op.slug then Notebook.rebase(queued, by_id, shadow[queued.id]) end
                end
                self.rebased[op.slug] = true
                self:sendNext()
            elseif Notebook.shouldRetry(status) then
                self:retryLater()
                self:finish(plugin:syncError(status))
            else
                -- The book is gone from the library: nothing of it can be sent.
                self:dropBook(op.slug)
                self:sendNext()
            end
        end)
        return
    end
    self.sending = op
    local method, path, body
    if op.op == "create" then
        method, path, body = "POST", self:path(op.slug), op.body
    elseif op.op == "note" then
        method, path, body = "PATCH", self:path(op.slug, op.id), { note = op.note or JSON.util.null }
    else
        method, path = "DELETE", self:path(op.slug, op.id)
    end
    plugin:apiRequest(method, path, body, function(status, data, err)
        self.sending = nil
        local outcome = Notebook.applyResult(shadow, op, status, data)
        logger.dbg("Human Book: annotation", op.op, op.id, status or err, outcome)
        if outcome == "retry" then
            self:retryLater()
            self:save()
            self:finish(plugin:syncError(status))
            return
        end
        if outcome ~= "recreate" then
            if outcome == "drop" then
                logger.warn("Human Book: the server refused annotation", op.op, op.id, "HTTP", status)
            end
            table.remove(self.queue, 1)
        end
        self:save()
        UIManager:nextTick(function() self:sendNext() end)
    end)
end

function NotebookSync:retryLater()
    UIManager:unschedule(self.retry_task)
    UIManager:scheduleIn(RETRY_DELAY, self.retry_task)
end

function NotebookSync:dropBook(slug)
    local kept = {}
    for _, op in ipairs(self.queue) do
        if op.slug ~= slug then kept[#kept + 1] = op end
    end
    self.queue = kept
    self:save()
end

--- Bring the open book's marks from elsewhere into KOReader, once all of
-- its own have gone up. `done(err)`.
function NotebookSync:pull(done)
    done = done or function() end
    local ctx = self:context()
    if not ctx then done(); return end
    if Notebook.pending(self.queue, ctx.slug) then
        done(_("Highlights saved on this Kobo. Connect to Wi-Fi and sync again."))
        return
    end
    local document = ctx.doc
    self.plugin:apiRequest("GET", self:path(ctx.slug), nil, function(status, data)
        local now = self:context()
        if not now or now.doc ~= document or now.slug ~= ctx.slug then done(); return end
        if not (status == 200 and type(data) == "table" and type(data.annotations) == "table") then
            done(self.plugin:syncError(status))
            return
        end
        -- Anything changed here while the list was on its way goes first.
        if self:collect() or Notebook.pending(self.queue, ctx.slug) then
            self:flush()
            done()
            return
        end
        local _, by_id = self:locals()
        local changed = false
        Notebook.merge(data.annotations, self:shadow(ctx.slug), by_id, {
            place = function(annotation)
                local ok, placed = pcall(function()
                    if annotation.kind == "highlight" then return self:placeHighlight(now, annotation) end
                    return self:placeBookmark(now, annotation)
                end)
                if not ok then
                    logger.warn("Human Book: could not place annotation", annotation.id, placed)
                    return nil
                end
                if placed == "placed" then changed = true end
                return placed
            end,
            remove = function(id) changed = true; self:remove(id) end,
            note = function(id, note) changed = true; self:setNote(id, note) end,
        })
        local ui = self:ui()
        self:save()
        if changed or not ui.doc_settings:isTrue(SYNCED_KEY) then
            ui.doc_settings:makeTrue(SYNCED_KEY)
            self:saveSidecar()
            ui.bookmark:setDogearVisibility(ui.bookmark:getCurrentPageNumber())
            UIManager:setDirty(ui.dialog, "ui")
        end
        done()
    end)
end

--- Everything: queue local changes, send them, then bring in the server's.
-- A sync already running is joined rather than started again.
function NotebookSync:sync(done)
    if done then
        self.sync_waiters = self.sync_waiters or {}
        self.sync_waiters[#self.sync_waiters + 1] = done
    end
    if self.syncing then return end
    self.syncing = true
    self.last_sync = self.clock()
    local function finish(err)
        self.syncing = false
        local waiters = self.sync_waiters or {}
        self.sync_waiters = nil
        for _, waiter in ipairs(waiters) do waiter(err) end
    end
    self:collect()
    self:flush(function(err)
        if err then finish(err); return end
        self:pull(finish)
    end)
end

--- Positions for the open book just reached the server: Wi-Fi is up, so
-- marks made elsewhere come in on the same connection, without a timer of
-- their own waking the radio.
function NotebookSync:afterPositions()
    if Notebook.dueAfterPositions(self.syncing, self.last_sync, self.clock()) then self:sync() end
end

--- The book is closing: queue its last changes while its pages are still
-- there to map them, and send them if Wi-Fi is up.
function NotebookSync:closing()
    UIManager:unschedule(self.change_task)
    self:collect()
    self:flush()
end

--- Signing out: what is queued and known belongs to that account.
function NotebookSync:forget()
    self:stop()
    self.queue, self.books = {}, {}
    self:save()
end

function NotebookSync:stop()
    UIManager:unschedule(self.change_task)
    UIManager:unschedule(self.retry_task)
end

return NotebookSync
