--[[--
Adding the open book to the reader's Human Book library: which files the API
takes, how large, and finding a copy the library already has.

This module has no KOReader dependencies so it can be tested with plain LuaJIT.
]]

local Upload = {}

-- The API's cap on a book file (`MAX_UPLOAD_BYTES`).
Upload.MAX_BYTES = 200 * 1024 * 1024

-- What `POST /books/upload/url` takes, by extension. KOReader's
-- .kepub.epub files end in .epub.
local TYPES = {
    epub = "application/epub+zip",
    pdf = "application/pdf",
    docx = "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
    html = "text/html",
    htm = "text/html",
    md = "text/markdown",
}

function Upload.filename(path)
    return (tostring(path):match("([^/]+)$"))
end

--- The content type the API takes for `path`, or nil and the extension.
function Upload.typeFor(path)
    local ext = (Upload.filename(path) or ""):match("%.([^.]+)$")
    ext = ext and ext:lower()
    return TYPES[ext], ext
end

local function titleKey(title)
    local s = tostring(title or ""):lower()
    -- Curly quotes and dashes differ between editions' metadata.
    s = s:gsub("\226\128[\152\153]", "'"):gsub("\226\128[\147\148]", "-")
    s = s:gsub("%s*%b()%s*$", "")
    return (s:gsub("%s+", " "):gsub("^ ", ""):gsub(" $", ""))
end

-- Whether two titles name the same book: equal, or one is the other with a
-- subtitle, as "Frankenstein" and "Frankenstein; Or, The Modern Prometheus".
-- Two subtitles that differ ("The Book of Dust: La Belle Sauvage" and "The
-- Book of Dust: The Secret Commonwealth") are different volumes.
local function sameTitle(a, b)
    if a == b then return true end
    local short, long = a, b
    if #short > #long then short, long = long, short end
    return short ~= "" and long:sub(1, #short) == short and long:sub(#short + 1):match("^%s*[;:,(%-]") ~= nil
end

--- The library entry whose book has the title `title`, ignoring case, a
-- trailing bracket and a subtitle only one of them has. The reader confirms
-- the match, so a near miss costs a question, not a wrong book.
function Upload.findByTitle(entries, title)
    local key = titleKey(title)
    if key == "" then return nil end
    for _, entry in ipairs(entries or {}) do
        local book = entry.book
        if book and book.status ~= "error" and sameTitle(titleKey(book.title), key) then return entry end
    end
    return nil
end

return Upload
