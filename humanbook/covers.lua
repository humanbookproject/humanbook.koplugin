--[[--
Which library books need their cover from the server, so the Kobo shows the
cover the web does. KOReader takes a book's cover from its EPUB, which is
right when the server's cover was taken from that same file. Otherwise the
server's cover is fetched: a book made from a PDF or Markdown, whose EPUB the
processor builds without a cover; a cover chosen for a catalogue book in place
of its EPUB's; and a cover the reader set on the web.
]]

local Covers = {}

--- The OPF's path inside an EPUB, from META-INF/container.xml.
function Covers.opfPath(container_xml)
    if type(container_xml) ~= "string" then return nil end
    return container_xml:match("<rootfile[^>]-full%-path%s*=%s*[\"']([^\"']+)[\"']")
end

--- Whether an OPF names a cover image: EPUB 3's cover-image property, or
-- EPUB 2's <meta name="cover">.
function Covers.opfHasCover(opf)
    if type(opf) ~= "string" then return false end
    for props in opf:gmatch("<item%s[^>]-properties%s*=%s*[\"']([^\"']+)[\"']") do
        for word in props:gmatch("%S+") do
            if word == "cover-image" then return true end
        end
    end
    for meta in opf:gmatch("<meta%s[^>]->") do
        if meta:match("name%s*=%s*[\"']cover[\"']") and meta:match("content%s*=") then return true end
    end
    return false
end

--- Whether the server's cover was made from the book's own file: the processor
-- keeps it as books/<id>/cover.<ext>. A reader's own is books/<id>/covers/...,
-- a chosen one covers/chosen/...
function Covers.fromBookFile(book)
    if type(book) ~= "table" or type(book.coverS3Key) ~= "string" then return false end
    local id = book.coverS3Key:match("^books/([^/]+)/cover%.%w+$")
    return id ~= nil and id == tostring(book.id)
end

--- What a fetched cover was, so a new one replaces it. A reader who uploads
-- again keeps the same key, but the book's updatedAt moves.
function Covers.version(book)
    if type(book) ~= "table" or type(book.coverS3Key) ~= "string" then return nil end
    return book.coverS3Key .. "|" .. (type(book.updatedAt) == "string" and book.updatedAt or "")
end

--- The image type KOReader is told, from the key's extension.
function Covers.extension(key)
    local ext = type(key) == "string" and key:match("%.(%w+)$")
    ext = ext and ext:lower()
    if ext == "jpeg" then return "jpg" end
    if ext == "jpg" or ext == "png" or ext == "webp" or ext == "gif" then return ext end
    return "png"
end

--- Downloaded books whose cover comes from the server, and those whose EPUB
-- cover will do, for this version of each. Settled books are recorded so a
-- large library's EPUBs are opened once, not at every Sync.
-- `opts.exists(book)`: the EPUB is on this Kobo; `opts.epub_has_cover(book)`:
-- it carries a cover; `opts.fetched(book)`: the version settled last, if any.
-- @treturn table books to fetch
-- @treturn table books settled without a fetch
function Covers.toFetch(entries, opts)
    local fetch, settled = {}, {}
    for _, entry in ipairs(type(entries) == "table" and entries or {}) do
        local book = type(entry) == "table" and entry.book
        local version = Covers.version(book)
        if version and opts.exists(book) and opts.fetched(book) ~= version then
            if not Covers.fromBookFile(book) or not opts.epub_has_cover(book) then
                fetch[#fetch + 1] = book
            else
                settled[#settled + 1] = book
            end
        end
    end
    return fetch, settled
end

return Covers
