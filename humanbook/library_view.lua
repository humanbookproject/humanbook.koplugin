--[[--
The library's List and Grid views, drawn by KOReader's cover browser: the same
list with covers and grid of covers as its file browser, History and
Collections, with covers taken from each EPUB in the background.

CoverBrowser ships with KOReader, so its files are always there. When it is
on, the library shares the running copy. When a reader turned it off, often
for its replacement Project: Title, KOReader's copy is loaded for the library
alone. Project: Title's modules carry the same names but depend on its own
fonts, settings and version checks, so they are never used here.
]]

local _ = require("gettext")

local LibraryView = {}

LibraryView.LIST = "list"
LibraryView.GRID = "grid"

local COVERBROWSER_DIR = "plugins/coverbrowser.koplugin"
local NAMES = { "bookinfomanager", "covermenu", "listmenu", "mosaicmenu" }

local modules

local function load()
    if modules then return modules end
    modules = {}
    local found = package.searchpath("covermenu", package.path)
    if found and found:match("coverbrowser%.koplugin/covermenu%.lua$") then
        for _, name in ipairs(NAMES) do modules[name] = require(name) end
        return modules
    end
    -- Their requires of each other resolve while CoverBrowser's folder comes
    -- first and nothing of the same name is loaded; whatever was (Project:
    -- Title's) is put back after.
    local saved_path, saved = package.path, {}
    for _, name in ipairs(NAMES) do
        saved[name] = package.loaded[name]
        package.loaded[name] = nil
    end
    package.path = COVERBROWSER_DIR .. "/?.lua;" .. saved_path
    local ok, err = pcall(function()
        for _, name in ipairs(NAMES) do modules[name] = require(name) end
    end)
    package.path = saved_path
    for _, name in ipairs(NAMES) do package.loaded[name] = saved[name] end
    if not ok then
        modules = nil
        error(err)
    end
    return modules
end

function LibraryView.bookInfoManager()
    return load().bookinfomanager
end

--- Run `fn`, which draws library books, with two of the cover browser's
-- answers changed. Both are only changed while the library draws, since the
-- cover browser is shared with every other file list.
--
-- "Show file properties" is off: every library book is an EPUB, so the list's
-- "epub" says nothing.
--
-- A book not on this Kobo has no EPUB to read, so `placeholder(file)` describes
-- it. Saying that its cover was looked for and not found makes the cover
-- browser draw its own placeholder, the same size as a cover.
local function drawing(BookInfoManager, placeholder, fn, ...)
    local get, getBookInfo = BookInfoManager.getSetting, BookInfoManager.getBookInfo
    BookInfoManager.getSetting = function(this, key, ...)
        if key == "hide_file_info" then return true end
        return get(this, key, ...)
    end
    BookInfoManager.getBookInfo = function(this, file, ...)
        return placeholder(file) or getBookInfo(this, file, ...)
    end
    local ok, err = pcall(fn, ...)
    BookInfoManager.getSetting, BookInfoManager.getBookInfo = get, getBookInfo
    if not ok then error(err, 0) end
end

--- Fields for Menu:new that draw it as `view`. They go in before init, which
-- lays out the first page. `progress(file)` is the synced progress of the book
-- at `file`, 0 to 100, or nil before it is started. `missing(file)` is the
-- title of a book not on this Kobo, or nil for one that is.
function LibraryView.menuFields(view, progress, missing)
    local loaded = load()
    local CoverMenu, BookInfoManager = loaded.covermenu, loaded.bookinfomanager
    local BookList = require("ui/widget/booklist")
    local function placeholder(file)
        local title = missing(file)
        if not title then return nil end
        return {
            -- A placeholder in the grid prints the menu item's own text, which
            -- is the title; given a title as well, it prints both.
            title = view ~= LibraryView.GRID and title or nil,
            authors = _("Not downloaded"),
            cover_fetched = true,
        }
    end
    local fields = {
        updateItems = function(menu, ...)
            drawing(BookInfoManager, placeholder, CoverMenu.updateItems, menu, ...)
            -- Rows whose cover was not ready draw again once it is.
            for _, item in ipairs(menu.items_to_update or {}) do
                local update = item.update
                item.update = function(this, ...) drawing(BookInfoManager, placeholder, update, this, ...) end
            end
        end,
        -- The cover browser shows progress from KOReader's own record of this
        -- Kobo's reading; the library shows the synced progress, as the web,
        -- the H tab and the reader do. Without a page count it reads "64 %".
        getBookInfo = function(file)
            local info = {}
            for key, value in pairs(BookList.getBookInfo(file)) do info[key] = value end
            local percent = progress(file)
            -- Shown as math.floor(100 * percent_finished): the half keeps
            -- 0.57 * 100 = 56.999... from showing as 56.
            info.percent_finished = percent and (percent + 0.5) / 100 or nil
            info.pages = nil
            return info
        end,
        -- The grid's size and the list's rows per page are the reader's
        -- cover browser settings, so the library matches their file browser.
        nb_cols_portrait = BookInfoManager:getSetting("nb_cols_portrait") or 3,
        nb_rows_portrait = BookInfoManager:getSetting("nb_rows_portrait") or 3,
        nb_cols_landscape = BookInfoManager:getSetting("nb_cols_landscape") or 4,
        nb_rows_landscape = BookInfoManager:getSetting("nb_rows_landscape") or 2,
        files_per_page = BookInfoManager:getSetting("files_per_page"),
        _do_cover_images = true,
        _do_hint_opened = true,
    }
    if view == LibraryView.GRID then
        local MosaicMenu = loaded.mosaicmenu
        fields.display_mode_type = "mosaic"
        fields._recalculateDimen = MosaicMenu._recalculateDimen
        fields._updateItemsBuildUI = MosaicMenu._updateItemsBuildUI
        fields._do_center_partial_rows = true
    else
        local ListMenu = loaded.listmenu
        fields.display_mode_type = "list"
        fields._recalculateDimen = ListMenu._recalculateDimen
        fields._updateItemsBuildUI = ListMenu._updateItemsBuildUI
        fields._do_filename_only = false
    end
    return fields
end

--- Stops background cover extraction and frees covers, then Menu's own close.
function LibraryView.onCloseWidget(menu)
    load().covermenu.onCloseWidget(menu)
end

return LibraryView
