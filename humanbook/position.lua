--[[--
Maps KOReader locations to Human Book chunks and back.

Human Book splits a book into chunks: one per non-empty block element (p, h1-h6,
blockquote, pre, li) in each spine item's XHTML, numbered through the book. The
book structure gives every chunk its `element_xpath`, the XPath of its element
inside the spine item's XHTML from <body>, e.g. "body[1]/div[1]/p[2]".

KOReader loads each spine item into a DocFragment and names a location with an
XPointer that carries the same steps after it (KOReader v2026.07.1 leaves out
"[1]" where an element has no sibling of its name; newer releases write it):

    /body/DocFragment[15]/body/div/p[2]/text().12
          └ spine item ┘└ element_xpath ┘

DocFragment[n] is usually spine item n - 1, but not always: a spine entry
KOReader cannot resolve gets no fragment and the rest shift. Each fragment
names its file in a Source attribute, so fragmentMap pairs fragments with
spine items by file.

A chunk's own XPointer is its spine item's DocFragment followed by its
element_xpath, and a location belongs to the last chunk of its spine item whose
XPointer is not after it, which KOReader's own XPointer comparison settles. No
text is matched.

This module has no KOReader dependencies so it can be tested with plain LuaJIT;
callers pass KOReader's comparison in.
]]

local Position = {}

function Position.parseDocFragment(xpointer)
    if type(xpointer) ~= "string" then return nil end
    -- crengine writes /body/DocFragment[n] or /body[1]/DocFragment[n], and
    -- leaves out [n] when a book has a single fragment.
    local rest = xpointer:match("^/body/DocFragment(.*)") or xpointer:match("^/body%[%d+%]/DocFragment(.*)")
    if not rest then return nil end
    local n = rest:match("^%[(%d+)%]")
    if n then return tonumber(n) end
    return (rest == "" or rest:sub(1, 1) == "/") and 1 or nil
end

--- A spine href as KOReader names a fragment's Source: percent-decoded, with
-- "." and ".." steps resolved.
function Position.normalizeHref(href)
    local decoded = tostring(href or ""):gsub("%%(%x%x)", function(hex) return string.char(tonumber(hex, 16)) end)
    local parts = {}
    for part in decoded:gmatch("[^/]+") do
        if part == ".." then
            parts[#parts] = nil
        elseif part ~= "." then
            parts[#parts + 1] = part
        end
    end
    return table.concat(parts, "/")
end

--- Pair DocFragments with spine items. `sources[n]` is DocFragment[n]'s
-- Source attribute. A file listed twice in the spine is two fragments, taken
-- in order.
-- @treturn table { spine = {[fragment] = spine_index}, fragment = {[spine_index] = fragment} }
function Position.fragmentMap(structure, sources)
    local by_href = {}
    for _, item in ipairs(structure and structure.spine or {}) do
        local key = Position.normalizeHref(item.href)
        by_href[key] = by_href[key] or {}
        table.insert(by_href[key], item.index)
    end
    local map, used = { spine = {}, fragment = {} }, {}
    for n, source in ipairs(sources) do
        local key = Position.normalizeHref(source)
        local items = by_href[key]
        used[key] = (used[key] or 0) + 1
        local spine_index = items and items[used[key]]
        if spine_index then
            map.spine[n] = spine_index
            map.fragment[spine_index] = n
        end
    end
    return map
end

--- Whether a structure carries element_xpath, which the processor added in
-- version 3; earlier structures cannot be mapped and are fetched again.
function Position.hasXPaths(structure)
    return type(structure) == "table" and (tonumber(structure.version) or 0) >= 3
end

--- The XPointer of the start of a chunk's element, or nil when its spine
-- item has no fragment.
function Position.chunkXPointer(chunk, fragments)
    local n = fragments.fragment[chunk.spine_index]
    return n and string.format("/body/DocFragment[%d]/%s", n, chunk.element_xpath)
end

-- Chunks by spine index, per structure: a location is looked up on every page
-- turn. Weak keys, so a structure that is replaced is not kept alive.
local chunks_by_spine = setmetatable({}, { __mode = "k" })

local function chunksBySpine(structure)
    local by_spine = chunks_by_spine[structure]
    if not by_spine then
        by_spine = {}
        for _, item in ipairs(structure.spine or {}) do
            by_spine[item.index] = item.chunks or {}
        end
        chunks_by_spine[structure] = by_spine
    end
    return by_spine
end

--- The chunk a KOReader location is in: the last chunk of its spine item that
-- starts at or before it. A location before the spine item's first chunk (a
-- chapter's opening image, say) is in that first chunk.
-- `compare(a, b)` is KOReader's compareXPointers: 1 when b is after a, 0 when
-- they are the same, -1 when b is before a, nil when either is not found.
-- `fragments` comes from fragmentMap.
-- @treturn table|nil chunk, or nil and why
function Position.chunkAt(structure, fragments, xpointer, compare)
    if not Position.hasXPaths(structure) then return nil, "structure has no element_xpath" end
    local fragment = Position.parseDocFragment(xpointer)
    if not fragment then return nil, "no DocFragment in xpointer" end
    local spine_index = fragments.spine[fragment]
    if not spine_index then return nil, "no spine item for DocFragment " .. fragment end
    local chunks = chunksBySpine(structure)[spine_index]
    if not chunks or #chunks == 0 then return nil, "no chunks in spine item " .. spine_index end
    -- Chunks are in document order, so the last one not after the location
    -- is found by bisection.
    local lo, hi, found = 1, #chunks, nil
    while lo <= hi do
        local mid = math.floor((lo + hi) / 2)
        local chunk_xpointer = Position.chunkXPointer(chunks[mid], fragments)
        local order = compare(chunk_xpointer, xpointer)
        if order == nil then return nil, "not in the document: " .. chunk_xpointer end
        if order >= 0 then
            found = mid
            lo = mid + 1
        else
            hi = mid - 1
        end
    end
    return chunks[found or 1]
end

--- The chunk with this index, for going to a stored position.
function Position.chunkByIndex(structure, chunk_index)
    if not Position.hasXPaths(structure) then return nil end
    for _, item in ipairs(structure.spine or {}) do
        local chunks = item.chunks or {}
        local first, last = chunks[1], chunks[#chunks]
        if first and chunk_index >= first.index and chunk_index <= last.index then
            -- Indices run on without gaps inside a spine item.
            local chunk = chunks[chunk_index - first.index + 1]
            return chunk and chunk.index == chunk_index and chunk or nil
        end
    end
    return nil
end

return Position
