--- Where Human Book keeps its books. It is chosen once and saved, as
-- KOReader's own download plugins (Wallabag, News downloader) do, so a later
-- change to the home folder doesn't move it, or nest it inside itself when
-- the home folder becomes the Human Book folder (SimpleUI's setup asks for one).
local BooksDir = {}

--- The folder for a reader with none saved yet: the folder their books are
-- already in, else Human Book in the home folder, or the home folder itself
-- when it already is the Human Book folder.
function BooksDir.initial(home, books)
    for path in pairs(books or {}) do
        local dir = type(path) == "string" and path:match("^(.+)/[^/]+$")
        if dir then return dir end
    end
    home = (home or ""):gsub("/+$", "")
    if home:match("/Human Book$") then return home end
    return home .. "/Human Book"
end

return BooksDir
