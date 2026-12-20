--[[--
Human Book for KOReader: browse the Human Book library, read its books, and (later)
chat with them.

@module koplugin.HumanBook
]]

local BD = require("ui/bidi")
local ButtonDialog = require("ui/widget/buttondialog")
local CenterContainer = require("ui/widget/container/centercontainer")
local CheckButton = require("ui/widget/checkbutton")
local ConfirmBox = require("ui/widget/confirmbox")
local DataStorage = require("datastorage")
local Device = require("device")
local Dispatcher = require("dispatcher")
local Font = require("ui/font")
local IconButton = require("ui/widget/iconbutton")
local FrameContainer = require("ui/widget/container/framecontainer")
local InfoMessage = require("ui/widget/infomessage")
local InputDialog = require("ui/widget/inputdialog")
local JSON = require("json")
local LuaSettings = require("luasettings")
local Menu = require("ui/widget/menu")
local MultiInputDialog = require("ui/widget/multiinputdialog")
local NetworkMgr = require("ui/network/manager")
local Notification = require("ui/widget/notification")
local TextBoxWidget = require("ui/widget/textboxwidget")
local TextViewer = require("ui/widget/textviewer")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local filemanagerutil = require("apps/filemanager/filemanagerutil")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")
local mime = require("mime")
local util = require("util")
local _ = require("gettext")
local N_ = _.ngettext
local T = require("ffi/util").template

-- Plugin modules must be required at load time: the loader only adds the
-- plugin folder to package.path while main.lua is being executed.
local Api = require("humanbook/api")
local ApiAsync = require("humanbook/api_async")
local Auth = require("humanbook/auth")
local AuthConfig = require("humanbook/auth_config")
local Chat = require("humanbook/chat")
local Claims = require("humanbook/claims")
local Covers = require("humanbook/covers")
local Diagnostics = require("humanbook/diagnostics")
local Feedback = require("humanbook/feedback")
local HumanBookMenu = require("humanbook/menu")
local BooksDir = require("humanbook/books_dir")
local MenuSorter = require("ui/menusorter")
local LibraryView = require("humanbook/library_view")
local LoginDialog = require("humanbook/login_dialog")
local OAuthHTTP = require("humanbook/oauth_http")
local NotebookSync = require("humanbook/notebook_sync")
local Position = require("humanbook/position")
local Anchor = require("humanbook/anchor")
local Sync = require("humanbook/sync")
local Update = require("humanbook/update")
local Upload = require("humanbook/upload")
local Version = require("humanbook/version")
local Wifi = require("humanbook/wifi")

-- Updates replace this folder, wherever the plugin was installed.
local PLUGIN_DIR = debug.getinfo(1, "S").source:sub(2):match("^(.*)/[^/]+$")

-- Human Book gets the first tab in the reader's and the file browser's menus.
local TAB_ITEMS = {
    "humanbook_library", "humanbook_ask", "humanbook_add", "humanbook_sync", "humanbook_account", "humanbook_settings",
    "humanbook_feedback",
}
local TAB_INSTALLED = HumanBookMenu.installTab(require("ui/elements/reader_menu_order"), HumanBookMenu.TAB, TAB_ITEMS)
    and HumanBookMenu.installTab(require("ui/elements/filemanager_menu_order"), HumanBookMenu.TAB, TAB_ITEMS)
local TAB_ICON = HumanBookMenu.iconName(PLUGIN_DIR, lfs.currentdir())
local RATING_ICONS = {}
for rating, name in pairs({ [1] = "thumb-up", [-1] = "thumb-down" }) do
    RATING_ICONS[rating] = {
        off = HumanBookMenu.iconName(PLUGIN_DIR, lfs.currentdir(), name),
        on = HumanBookMenu.iconName(PLUGIN_DIR, lfs.currentdir(), name .. ".filled"),
    }
end

local HumanBook = WidgetContainer:extend{
    name = "humanbook",
    is_doc_only = false,
}

-- Pages settle before the position is located, so flicking through several
-- costs one lookup rather than one per page.
local SAMPLE_DELAY = 1.5
-- Short, because sleep turns Wi-Fi off before plugins hear about it: a page
-- turned just before the power button is only sent if it already went.
local FLUSH_DELAY = 2
local RETRY_DELAY = 60
-- Saved every few positions so a flat battery loses little.
local PERSIST_EVERY = 5

local function readRandom(bytes)
    local file = io.open("/dev/urandom", "rb")
    if not file then return nil end
    local raw = file:read(bytes)
    file:close()
    return raw
end

function HumanBook:init()
    self.settings = LuaSettings:open(DataStorage:getSettingsDir() .. "/humanbook.lua")
    self.auth = Auth:new{
        config = AuthConfig,
        tokens = self.settings:readSetting("oauth_tokens"),
        request = OAuthHTTP.request,
        schedule = function(delay, callback) UIManager:scheduleIn(delay, callback) end,
        unschedule = function(callback) UIManager:unschedule(callback) end,
        save = function(tokens)
            if tokens then
                self.settings:saveSetting("oauth_tokens", tokens)
            else
                self.settings:delSetting("oauth_tokens")
                self:forgetLibrary()
            end
            self.settings:delSetting("token")
            self:flushSettings()
            -- A sign-in the server revoked ends here: the tab offers Sign in.
            self:refreshMenu()
        end,
    }
    self.structures = {}
    self.structure_versions = {}
    self.queue = self.settings:readSetting("position_queue", {})
    self.position_times = self.settings:readSetting("position_times", {})
    self.inflight = {}
    self.unsaved = 0
    self.sample_task = function() self:samplePosition() end
    self.flush_task = function() self:flushQueue() end
    self.notebook = NotebookSync:new(self, readRandom)
    Diagnostics.log("plugin_started", {
        version = Version.version, build = Version.build, commit = Version.commit,
    })
    self:traceNetwork("startup")
    self:onDispatcherRegisterActions()
    self.ui.menu:registerToMainMenu(self)
    if self.ui.highlight then
        -- First in the selection popup. A book not in the library is offered
        -- to it first: the API answers about books it holds.
        local function selectionButton(text, explain)
            return function(highlight)
                return {
                    text = text,
                    callback = function()
                        local selected = highlight.selected_text
                        highlight:onClose()
                        self:askHumanBook(selected, explain)
                    end,
                }
            end
        end
        self.ui.highlight:addToHighlightDialog("00_humanbook_explain", selectionButton(_("Explain"), true))
        self.ui.highlight:addToHighlightDialog("01_humanbook_chat", selectionButton(_("Chat")))
    end
    if self.ui.dictionary and self.ui.dictionary.addToDictButtons then
        -- A long-press on one word opens the dictionary rather than the
        -- selection popup, so Explain and Chat go first there too. KOReader
        -- adds them in id order, each on top, so Explain's id sorts last to
        -- end up first.
        local function dictButton(id, text, explain)
            self.ui.dictionary:addToDictButtons{
                id = id,
                menu_text = text,
                text = text,
                insert_first = true,
                callback = function(dict_popup)
                    local selected = dict_popup.highlight and dict_popup.highlight.selected_text
                    selected = selected and {
                        text = selected.text, pos0 = selected.pos0, pos1 = selected.pos1,
                    } or { text = dict_popup.word }
                    dict_popup:onClose()
                    self:askHumanBook(selected, explain)
                end,
            }
        end
        dictButton("humanbook_explain", _("Explain"), true)
        -- The id predates the name Chat; keeping it keeps the button where
        -- readers who customised the dictionary buttons put it.
        dictButton("humanbook_ask", _("Chat"))
    end
    -- Positions left over from an earlier session (or an offline one) go out
    -- as soon as this screen settles.
    if #self.queue > 0 then self:scheduleFlush(FLUSH_DELAY) end
    if #self.notebook.queue > 0 then UIManager:scheduleIn(FLUSH_DELAY, function() self.notebook:flush() end) end
end

-- KOReader v2026.07.1 on Kobo does not declare fchmod (later builds do), so
-- declare it here when missing. mode_t is 32 bits on Linux; macOS builds
-- already declare it with their own 16-bit mode_t.
local function restrictToOwner(path)
    local ffi = require("ffi")
    if not pcall(function() return ffi.C.fchmod end) then
        ffi.cdef("int fchmod(int, unsigned int);")
    end
    local fd = ffi.C.open(path, ffi.C.O_RDONLY)
    if fd >= 0 then
        ffi.C.fchmod(fd, 384) -- 0600; Kobo's USB filesystem may ignore modes.
        ffi.C.close(fd)
    end
end

function HumanBook:flushSettings()
    self.settings:flush()
    -- A backup must not retain a signed-out account or a rotated token.
    local path = DataStorage:getSettingsDir() .. "/humanbook.lua"
    -- Tightening the mode is best effort: a KOReader build missing a symbol
    -- must not crash a sign-in or a book open.
    local ok, err = pcall(restrictToOwner, path)
    if not ok then logger.warn("Human Book: could not restrict settings file mode:", err) end
    os.remove(path .. ".old")
end

function HumanBook:apiBaseUrl()
    local server = self.settings:readSetting("server", "production")
    return Api.SERVERS[server] or Api.SERVERS.production
end

--- Signed in, or holding a developer token, or signed in before and needing
-- to renew: in each case positions are worth keeping for the account.
function HumanBook:signedIn()
    return self.auth.tokens ~= nil or self.settings:readSetting("token") ~= nil
end

function HumanBook:withAccessToken(callback)
    if self.auth.tokens then
        self.auth:withToken(callback)
    else
        callback(self.settings:readSetting("token"))
    end
end

--- Call the Human Book API without freezing the page: `callback(status, data, err)`.
function HumanBook:apiRequest(method, path, body, callback)
    local base_url = self:apiBaseUrl()
    local request = Diagnostics.beginRequest(method, path)
    local function complete(status, data, err)
        Diagnostics.endRequest(request, status, err)
        callback(status, data, err)
    end
    self:withAccessToken(function(token, err)
        if err then
            complete(nil, nil, err)
            return
        end
        ApiAsync.request(method, base_url .. path, token, body, complete)
    end)
end

-- Inspect cached state only: logging must not trigger DNS/radio queries or
-- alter the reconnect decision. Flush/check logs record their actual offline
-- branch separately. Both the in-memory and saved restore flags matter.
function HumanBook:traceNetwork(event)
    local tracking = self.tracking
    Diagnostics.log(event, {
        wifi_on_cached = NetworkMgr.is_wifi_on, connected_cached = NetworkMgr.is_connected,
        wifi_was_on = NetworkMgr.wifi_was_on,
        saved_wifi_was_on = G_reader_settings:isTrue("wifi_was_on"),
        auto_restore_wifi = G_reader_settings:isTrue("auto_restore_wifi"),
        auto_disable_wifi = G_reader_settings:isTrue("auto_disable_wifi"),
        wifi_enable_action = G_reader_settings:readSetting("wifi_enable_action", "prompt"),
        restore_supported = Device:hasWifiRestore() and true or false,
        pending_connection = NetworkMgr.pending_connection and true or false,
        pending_connectivity_check = NetworkMgr.pending_connectivity_check and true or false,
        suspended = self.suspended and true or false, signed_in = self:signedIn(),
        server = self.settings:readSetting("server", "production"),
        queued = #self.queue, flushing = self.flushing and true or false,
        tracking = tracking ~= nil, pending_check = tracking and tracking.pending_check,
    })
end

-- KOReader's runWhenOnline decides "online" with a DNS lookup that blocks the
-- page and has no timeout (koreader/koreader#16328). When Wi-Fi is connected
-- but that lookup fails, it asks to turn Wi-Fi on and drops the callback, so
-- the reader waits, says yes, and nothing happens. A connected Wi-Fi is
-- enough to try: the request itself has a timeout and says what went wrong.
function HumanBook:whenConnected(callback)
    local connected = NetworkMgr:isConnected() and true or false
    Diagnostics.log("network_check", { connected = connected, wifi_on = NetworkMgr:isWifiOn() and true or false })
    NetworkMgr:runWhenConnected(callback)
end

function HumanBook:withNetwork(callback)
    self:traceNetwork("network_requested")
    self:whenConnected(function()
        self:traceNetwork("network_ready")
        self.auth:withToken(function(_, err)
            if self.suspended then
                Diagnostics.log("network_action_skipped", { reason = "suspended" })
                return
            end
            if err then
                Diagnostics.log("network_action_skipped", { reason = "authentication_failed" })
                self:notify(err)
                return
            end
            callback()
        end)
    end)
end

function HumanBook:closeLogin()
    if self.login_dialog then
        local dialog = self.login_dialog
        self.login_dialog = nil
        dialog:finish()
    end
end

function HumanBook:signIn()
    self:whenConnected(function()
        self.auth:start(function(state, detail)
            self:closeLogin()
            if state == "starting" or state == "waiting" then
                self.login_dialog = LoginDialog.show(state == "waiting" and detail or nil, function()
                    self.auth:cancel()
                    self.login_dialog = nil
                end)
            elseif state == "signed_in" then
                self:refreshMenu()
                if not self.tracking then self:startTracking() end
                self:loadAccount(function(account)
                    local signed_in = account and T(_("Signed in as %1."), account.email) or _("Signed in.")
                    self:notify(signed_in .. " " .. _([[Books in your Human Book library support new features like "Chat" and "Explain" and work across devices. Open H › Library or use the Human Book folder. Add existing books with H › Add to library.]]))
                    self:offerWifiRestore()
                end)
            else
                self:notify(detail or _("Could not sign in. Please try again."))
            end
        end)
    end)
end

--- The access token carries no email, so ask Auth0 who signed in. The email
-- is what tells two accounts with the same name apart.
function HumanBook:loadAccount(callback)
    self.auth:withToken(function(token)
        if not token then callback(nil); return end
        ApiAsync.request("GET", "https://" .. AuthConfig.domain .. "/userinfo", token, nil, function(status, data)
            local account = status == 200 and type(data) == "table" and type(data.email) == "string"
                and { email = data.email, name = type(data.name) == "string" and data.name or nil } or nil
            if account then
                self.settings:saveSetting("account", account)
                self:flushSettings()
            end
            callback(account)
        end)
    end)
end

--- KOReader sorts its menu once per screen and a second sort breaks the
-- reader's, so the one item changes in place between Sign in and Account.
function HumanBook:refreshMenu(account_items)
    for _i, item in ipairs(account_items or self.account_items or {}) do
        if self:signedIn() then
            item.text, item.callback, item.sub_item_table = _("Account"), nil, self:accountMenuItems()
        else
            item.text, item.callback, item.sub_item_table = _("Sign in"), function() self:signIn() end, nil
        end
    end
end

function HumanBook:accountMenuItems()
    return {
        {
            text_func = function()
                local account = self.settings:readSetting("account")
                return account and account.email or _("Signed in to Human Book")
            end,
            enabled = false,
        },
        {
            text = _("Sign out"),
            callback = function() self:signOut() end,
        },
    }
end

function HumanBook:signOut()
    self:cancelPositionCheck()
    self:closeLogin()
    self:closeOffer()
    -- Positions not yet sent belong to the account signing out; another
    -- account signing in here must not receive them.
    UIManager:unschedule(self.sample_task)
    self.tracking = nil
    self.queue = {}
    self.position_times = {}
    self:saveQueue()
    -- So are its highlights, and what this Kobo knows of its notebook.
    self.notebook:forget()
    self:forgetLibrary()
    self.settings:delSetting("account")
    self.auth:signOut(function(revoked)
        self:notify(revoked and _("Signed out.")
            or _("Signed out on this device. Auth0 could not revoke the session; remove it from your account when online."))
    end)
    -- Auth clears the tokens before revoking, so the menu can change now.
    self:refreshMenu()
end

function HumanBook:stopNetworkWork()
    self:cancelPositionCheck()
    self.auth:stop()
    self:closeLogin()
end

function HumanBook:onSuspend()
    self.suspended = true
    self:traceNetwork("suspend")
    self:closeOffer()
    -- On a Kobo, Wi-Fi is already off by the time Suspend arrives.
    -- Save the current position for the next connection.
    if self.tracking then
        UIManager:unschedule(self.sample_task)
        self:samplePosition()
    end
    if self.unsaved > 0 then self:saveQueue() end
    if self.tracking then self.notebook:collect() end
    self.notebook:stop()
    self:stopDownload()
    self:stopNetworkWork()
end

--- Stop a Sync download: Wi-Fi is about to go, or KOReader is closing.
function HumanBook:stopDownload()
    if type(self.downloading) == "function" then self.downloading() end
    self.downloading = nil
end

function HumanBook:onResume()
    self.suspended = false
    self:traceNetwork("resume")
    if not self.tracking then return end
    -- Wi-Fi may still be reconnecting; if it is not up yet, NetworkConnected
    -- runs the check instead.
    UIManager:scheduleIn(1, function()
        self:traceNetwork("resume_sync")
        self:flushQueue()
        if self.tracking then self:checkOtherDevices("resume") end
        self:syncNotebook()
    end)
end

function HumanBook:onNetworkConnected()
    self:traceNetwork("network_connected")
    UIManager:scheduleIn(0.5, function()
        self:traceNetwork("network_connected_sync")
        self:flushQueue()
        self:syncNotebook()
        local tracking = self.tracking
        if not tracking then return end
        if not tracking.structure then
            self:prepareTracking(tracking)
        elseif tracking.pending_check then
            self:checkOtherDevices(tracking.pending_check)
        end
    end)
end

function HumanBook:onNetworkConnecting()
    self:traceNetwork("network_connecting")
end

function HumanBook:onNetworkDisconnected()
    self:traceNetwork("network_disconnected")
end

function HumanBook:onFlushSettings()
    if self.unsaved > 0 then self:saveQueue() end
end

--- KOReader added, edited or removed a highlight, note or bookmark.
function HumanBook:onAnnotationsModified()
    if self.tracking then self.notebook:changed() end
end

--- The open book's marks both ways when it can be mapped, else whatever
-- other books left queued.
function HumanBook:syncNotebook(done)
    if self.tracking and self.tracking.structure then
        self.notebook:sync(done)
    else
        self.notebook:flush(done)
    end
end

function HumanBook:onCloseDocument()
    self:traceNetwork("document_closed")
    if not self.tracking then return end
    self:closeOffer()
    UIManager:unschedule(self.sample_task)
    self:samplePosition()
    self.notebook:closing()
    self.tracking = nil
    self:saveQueue()
    self:flushQueue()
end

function HumanBook:onCloseWidget()
    UIManager:unschedule(self.sample_task)
    self.notebook:stop()
    if self.unsaved > 0 then self:saveQueue() end
    self:stopDownload()
    self:stopNetworkWork()
end

function HumanBook:booksDir()
    local dir = self.settings:readSetting("books_dir")
    if not dir then
        dir = BooksDir.initial(filemanagerutil.getHomeFolder(), self.settings:readSetting("books"))
        self.settings:saveSetting("books_dir", dir)
        self:flushSettings()
    end
    util.makePath(dir)
    return dir
end

function HumanBook:bookPath(book)
    return self:booksDir() .. "/" .. book.slug .. ".epub"
end

--- Whether `path` is the book KOReader has open, whose file must not be replaced.
function HumanBook:isOpen(path)
    return self.ui.document ~= nil and self.ui.document.file == path
end

--- Human Book metadata for the open document, if it was downloaded by this plugin.
function HumanBook:currentBook()
    if not (self.ui.document and self.ui.document.file) then return nil end
    local books = self.settings:readSetting("books", {})
    return books[self.ui.document.file]
end

--- Whether the open book is in the library: downloaded from it, or added
-- from this Kobo and still being read by Human Book.
function HumanBook:openBookAdded()
    if self:currentBook() then return true end
    local path = self.ui.document and self.ui.document.file
    return path ~= nil and self.settings:readSetting("uploads", {})[path] ~= nil
end

function HumanBook:rememberBook(path, book)
    local books = self.settings:readSetting("books", {})
    books[path] = { id = book.id, slug = book.slug, title = book.title }
    self.settings:saveSetting("books", books)
    self:flushSettings()
end

--- Chat answers about books in the library, about the copy the library
-- holds: positions map through its chunks. For any other open book, open the
-- library's copy when it has one, else offer to upload this file; once
-- processed, the upload is the library's copy.
--- `asked`: the reader chose Add to library, so there is nothing to confirm.
function HumanBook:offerToAdd(asked)
    local path = self.ui.document.file
    local props = self.ui.document:getProps()
    local title = props and props.title or Upload.filename(path)
    self:withNetwork(function()
        self:apiRequest("GET", "/library", nil, function(status, entries, err)
            if status ~= 200 or type(entries) ~= "table" then
                self:notify(T(_("Could not load library: %1"), err or ("HTTP " .. tostring(status))))
                return
            end
            local uploads = self.settings:readSetting("uploads", {})
            local existing
            for _, entry in ipairs(entries) do
                if entry.book and entry.book.id == uploads[path] then existing = entry end
            end
            if existing and existing.book.status == "error" then
                uploads[path] = nil
                self.settings:saveSetting("uploads", uploads)
                self:notify(T(_("Human Book could not read this book: %1"), existing.book.errorMessage or _("unknown error")))
                return
            elseif existing and existing.book.status ~= "ready" then
                self:notify(_("Human Book is still reading this book. Try again in a few minutes."))
                return
            end
            existing = existing or Upload.findByTitle(entries, title)
            if existing then
                UIManager:show(ConfirmBox:new{
                    text = T(_('There is a copy of "%1" in your Human Book library, if you open that one you will be able to chat and use all Human Book features, open it now?'), existing.book.title),
                    ok_text = _("Open"),
                    ok_callback = function() self:withNetwork(function() self:openEntry(existing) end) end,
                })
                return
            end
            local content_type, ext = Upload.typeFor(path)
            if not content_type then
                self:notify(T(_("Human Book can add EPUB, PDF, Word, HTML and Markdown books. This one is a %1 file."),
                    ext and ext:upper() or _("different")))
                return
            end
            local size = lfs.attributes(path, "size") or 0
            if size > Upload.MAX_BYTES then
                self:notify(T(_("Books up to %1 MB can be added from the Kobo. This one is %2 MB."),
                    Upload.MAX_BYTES / 1048576, string.format("%.1f", size / 1048576)))
                return
            end
            if asked then
                self:uploadOpenBook(path, title, content_type)
                return
            end
            UIManager:show(ConfirmBox:new{
                text = T(_('"%1" is a regular book on your Kobo. You need to add it to your Human Book library to be able to chat with it. Add it now?'), title),
                ok_text = _("Add"),
                ok_callback = function() self:uploadOpenBook(path, title, content_type) end,
            })
        end)
    end)
end

function HumanBook:uploadOpenBook(path, title, content_type)
    self:withNetwork(function()
        local progress = InfoMessage:new{ text = T(_("Adding “%1” to Human Book…"), title) }
        UIManager:show(progress)
        self:withAccessToken(function(token, token_err)
            if token_err then
                UIManager:close(progress)
                self:notify(T(_("Could not add this book: %1"), token_err))
                return
            end
            ApiAsync.upload(self:apiBaseUrl(), token, path, Upload.filename(path), content_type, function(status, book, err)
                UIManager:close(progress)
                if not (status and status >= 200 and status < 300 and type(book) == "table" and book.id) then
                    local refusal = status == 429 and type(book) == "table" and book.error
                    self:notify(refusal or (status == 413
                        and T(_("Books up to %1 MB can be added from the Kobo. This one is too large."), Upload.MAX_BYTES / 1048576)
                        or T(_("Could not add this book: %1"), err or ("HTTP " .. tostring(status)))))
                    return
                end
                -- Its title is the file name until processed, so the id finds it again.
                local uploads = self.settings:readSetting("uploads", {})
                uploads[path] = book.id
                self.settings:saveSetting("uploads", uploads)
                self:flushSettings()
                -- It reports progress rather than asking anything, so it closes itself, as Synced. does.
                UIManager:show(InfoMessage:new{ text = _("Added. Human Book is reading it, which takes a few minutes."), timeout = 3 })
            end)
        end)
    end)
end

function HumanBook:notify(text)
    UIManager:show(InfoMessage:new{ text = text })
end

--- The items in the H tab and under Tools > Human Book, as `{ id, item }`.
-- Each menu gets its own tables, since KOReader marks the items it sorts.
function HumanBook:menuEntries(account_items)
    local items = {}
    -- Greyed out rather than hidden: the menu is sorted once per screen.
    items[#items + 1] = { "humanbook_library", {
        text = _("Library"),
        enabled_func = function() return self:signedIn() end,
        callback = function() self:showLibrary() end,
    } }
    -- Chat is about the open book, so only the reader's menu has it.
    if self.ui.document then
        items[#items + 1] = { "humanbook_ask", {
            text = _("Chat"),
            callback = function() self:askHumanBook() end,
        } }
        items[#items + 1] = { "humanbook_add", {
            text_func = function()
                return self:openBookAdded() and _("Added to library") or _("Add to library")
            end,
            enabled_func = function() return self:signedIn() and not self:openBookAdded() end,
            callback = function() self:offerToAdd(true) end,
        } }
    end
    items[#items + 1] = { "humanbook_sync", {
        text_func = function() return self:syncLabel() end,
        enabled_func = function() return self:signedIn() end,
        callback = function() self:sync() end,
        separator = true,
    } }
    local account = {}
    account_items[#account_items + 1] = account
    items[#items + 1] = { "humanbook_account", account }
    items[#items + 1] = { "humanbook_settings", {
        text = _("Settings"),
        sub_item_table = self:settingsMenuItems(),
    } }
    items[#items + 1] = { "humanbook_feedback", {
        text = _("Send feedback"),
        callback = function() self:showFeedback() end,
    } }
    return items
end

function HumanBook:addToMainMenu(menu_items)
    self.account_items = {}
    -- Always under Tools, so a reader whose menus are customized, or who has
    -- not spotted the H, can still find it.
    local sub_items = {}
    for _, entry in ipairs(self:menuEntries(self.account_items)) do sub_items[#sub_items + 1] = entry[2] end
    menu_items.humanbook = {
        text = _("Human Book"),
        sorting_hint = "tools",
        sub_item_table = sub_items,
    }
    -- Only offer the tab when KOReader will draw it: one left out of a
    -- customized tab row would show as a blank row in the first tab.
    local name = self.ui.document and "reader" or "filemanager"
    local order = require("ui/elements/" .. name .. "_menu_order")
    if TAB_INSTALLED and HumanBookMenu.tabShown(order, MenuSorter:readMSSettings(name), HumanBookMenu.TAB) then
        menu_items[HumanBookMenu.TAB] = { icon = TAB_ICON }
        for _, entry in ipairs(self:menuEntries(self.account_items)) do menu_items[entry[1]] = entry[2] end
    end
    self:refreshMenu()
end

function HumanBook:settingsMenuItems()
    local function viewItem(view, label)
        return {
            text = label,
            radio = true,
            checked_func = function() return self:libraryView() == view end,
            callback = function() self:setLibraryView(view) end,
        }
    end
    local items = {
        {
            text = _("Library view"),
            sub_item_table = {
                viewItem(LibraryView.LIST, _("List")),
                viewItem(LibraryView.GRID, _("Grid")),
            },
            separator = true,
        },
        {
            text_func = function() return T(_("Download folder: %1"), BD.dirpath(self:booksDir())) end,
            keep_menu_open = true,
            callback = function(touchmenu_instance)
                require("ui/downloadmgr"):new{
                    onConfirm = function(path)
                        self.settings:saveSetting("books_dir", path)
                        self:flushSettings()
                        if touchmenu_instance then touchmenu_instance:updateItems() end
                        self:notify(_("Books download here from now on. The old folder keeps its copies."))
                    end,
                }:chooseDir(self:booksDir())
            end,
            separator = true,
        },
        {
            text = _("Check for updates"),
            callback = function() self:checkForUpdates() end,
        },
        {
            text = T(_("About Human Book (%1)"), Update.label(Version)),
            keep_menu_open = true,
            callback = function() self:showAbout() end,
        },
    }
    if self:developerMode() then
        items[#items].separator = true
        for _, item in ipairs(self:developerMenuItems()) do items[#items + 1] = item end
    end
    return items
end

-- The web's feedback form copy, word for word.
local FEEDBACK_PROMPT = _("Ask a question or share what you like, don't like, would love to add or change.")
local FEEDBACK_EMAIL_HINT = _("Email (optional)")
local FEEDBACK_EMAIL_NOTE = _("Leave an email if you'd like a response or to know when it's fixed!")
local FEEDBACK_SUBSCRIBE = _("Send me updates")
local FEEDBACK_SCREENSHOT = _("Include a screenshot of this page")
local FEEDBACK_NO_SCREENSHOT = _("Couldn't take the screenshot.") .. "\n" .. _("Untick it to send without one.")
local FEEDBACK_FAILED = _("Your feedback wasn’t sent") .. "\n" .. _("Try sending it again.")
local FEEDBACK_THANKS = _("Thanks!") .. "\n\n"
    .. _("If you've left your email we'll respond when we check your feedback, otherwise just check back soon.")

--- Send feedback, as on the web. Signed in, the account says who sent it;
-- signed out, an optional email does, with an unticked Send me updates. Typing on e-ink is slow, so the text is
-- kept as a draft until it has been sent. `failed` says why it was not.
function HumanBook:showFeedback(failed)
    local draft = self.feedback_draft or {}
    local signed_in = self:signedIn()
    -- MultiInputDialog sizes each box to its text or hint, so the prompt shows
    -- whole; InputDialog would give one line.
    local fields = {{ text = draft.message or "", hint = FEEDBACK_PROMPT, allow_newline = true }}
    if not signed_in then
        fields[2] = { text = draft.email or "", hint = FEEDBACK_EMAIL_HINT }
    end
    local dialog, subscribe, include_screenshot
    dialog = MultiInputDialog:new{
        title = _("Send feedback"),
        description = failed,
        fields = fields,
        buttons = {{
            { text = _("Cancel"), id = "close", callback = function() UIManager:close(dialog) end },
            {
                text = failed and _("Send again") or _("Send"),
                is_enter_default = true,
                callback = function()
                    local values = dialog:getFields()
                    local message = util.trim(values[1] or "")
                    if message == "" then return end
                    self.feedback_draft = {
                        message = message,
                        email = values[2],
                        subscribe = subscribe and subscribe.checked or false,
                        include_screenshot = include_screenshot.checked,
                    }
                    UIManager:close(dialog)
                    -- Now, while the page the reader is writing about shows:
                    -- sending may first ask for Wi-Fi.
                    if include_screenshot.checked then
                        self.feedback_draft.screenshot = self:captureScreenshot()
                        if not self.feedback_draft.screenshot then
                            self:showFeedback(FEEDBACK_NO_SCREENSHOT)
                            return
                        end
                    end
                    self:sendFeedback(signed_in)
                end,
            },
        }},
    }
    if not signed_in then
        -- Below the email, as on the web; field descriptions would sit above it.
        dialog:addWidget(FrameContainer:new{
            padding = dialog.description_padding,
            margin = dialog.description_margin,
            bordersize = 0,
            TextBoxWidget:new{
                text = FEEDBACK_EMAIL_NOTE,
                face = Font:getFace("x_smallinfofont"),
                width = math.floor(dialog.width * 0.9),
            },
        })
        -- Unticked: consent to mailings has to be the reader's own choice.
        subscribe = CheckButton:new{ text = FEEDBACK_SUBSCRIBE, checked = draft.subscribe or false, parent = dialog }
        dialog:addWidget(subscribe)
    end
    include_screenshot = CheckButton:new{
        text = FEEDBACK_SCREENSHOT,
        checked = draft.include_screenshot ~= false,
        parent = dialog,
    }
    dialog:addWidget(include_screenshot)
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

--- The screen as KOReader's own screenshots save it, in base64 for the API.
-- @treturn string|nil
function HumanBook:captureScreenshot()
    local path = self:coverCacheDir() .. "/feedback.png"
    UIManager:forceRePaint()
    local ok, err = pcall(function() Device.screen:shot(path) end)
    local file = ok and io.open(path, "rb")
    local image = file and file:read("*a")
    if file then file:close() end
    os.remove(path)
    if not image or image == "" or #image > Api.MAX_SCREENSHOT then
        logger.warn("Human Book: no feedback screenshot:", err, "bytes:", image and #image)
        return nil
    end
    return (mime.b64(image))
end

function HumanBook:sendFeedback(signed_in)
    self:whenConnected(function()
        self:withAccessToken(function(token, err)
            -- A lapsed sign-in must not lose the message; it is kept to send again.
            if err then
                logger.warn("Human Book: feedback not sent:", err)
                self:showFeedback(FEEDBACK_FAILED)
                return
            end
            local draft = self.feedback_draft
            local sending = InfoMessage:new{ text = _("Sending...") }
            UIManager:show(sending)
            local body = Api.feedbackBody{
                message = draft.message,
                email = not signed_in and draft.email or nil,
                subscribe = not signed_in and draft.subscribe or nil,
                screenshot = draft.screenshot,
                page = self.ui.document and "kobo:reader" or "kobo:library",
                book_id = self.ui.document and self:currentBook() and self:currentBook().id or nil,
                app_version = Update.label(Version),
                user_agent = T("KOReader %1 (%2)", require("version"):getShortVersion(), self:deviceName()),
                viewport = string.format("%dx%d", Device.screen:getWidth(), Device.screen:getHeight()),
                -- Where in the book, for a library book whose position is tracked.
                chunk_index = self.tracking and self.tracking.chunk,
                percentage = self.tracking and self.ui.rolling and self.ui.rolling:getLastPercent() or nil,
            }
            ApiAsync.request("POST", self:apiBaseUrl() .. "/feedback", signed_in and token or nil, body,
                function(status, _data, send_err)
                    UIManager:close(sending)
                    if not (status and status >= 200 and status < 300) then
                        logger.warn("Human Book: feedback not sent:", status or send_err)
                        self:showFeedback(FEEDBACK_FAILED)
                        return
                    end
                    self.feedback_draft = nil
                    self:notify(FEEDBACK_THANKS)
                end)
        end)
    end)
end

--- Signed out, offer to sign in rather than only saying so.
function HumanBook:offerSignIn(text)
    UIManager:show(ConfirmBox:new{
        text = text,
        ok_text = _("Sign in"),
        ok_callback = function() self:signIn() end,
    })
end

--- Chat about the open book, or about `selected` (KOReader's selected_text)
-- when the reader chose Chat or Explain on a selection. `explain` sends
-- Explain this at once instead of opening the chat box.
function HumanBook:askHumanBook(selected, explain)
    if not self:signedIn() then
        self:offerSignIn(_("Sign in with your phone to chat about your books."))
        return
    end
    local book = self:currentBook()
    if not book then
        self:offerToAdd()
        return
    end
    local passage = selected and self:passageFor(selected, book)
    local conversation = { book = book, passage = passage, messages = {}, turns = {} }
    if explain and passage then
        self:sendQuestion(conversation, Chat.EXPLAIN, _("Explain this"))
    else
        self:showAskDialog(conversation)
    end
end

--- The selected passage as the API takes it, with where it is in the book.
function HumanBook:passageFor(selected, book)
    local text = util.cleanupSelectedText(selected.text or "")
    if text == "" then return nil end
    local doc = self.ui.document
    local pos0 = type(selected.pos0) == "string" and selected.pos0 or nil
    local page = pos0 and doc:getPageFromXPointer(pos0) or doc:getCurrentPage()
    local section = self.ui.toc and self.ui.toc:getTocTitleByPage(pos0 or page) or nil
    if section == "" then section = nil end
    local location = section and T(_("%1 · page %2"), section, page) or T(_("Page %1"), page)
    return {
        text = text,
        chunk_index = self:chunkForSelection(selected, book) or (self.tracking and self.tracking.chunk) or 0,
        section_title = section,
        location = location,
    }
end

--- The chunk the selection starts in.
function HumanBook:chunkForSelection(selected, book)
    local structure = self:cachedStructure(book.id)
    if not (structure and self.ui.rolling and type(selected.pos0) == "string") then return nil end
    local chunk = Position.chunkAt(structure, self:fragmentsFor(structure), selected.pos0, self:compareXPointers())
    return chunk and chunk.index
end

--- KOReader's XPointer comparison, as Position.chunkAt takes it.
function HumanBook:compareXPointers()
    local doc = self.ui.document
    return function(a, b) return doc:compareXPointers(a, b) end
end

--- Which spine item each DocFragment of the open book is (Position.fragmentMap),
-- read once per opened book from the fragments' Source attributes.
function HumanBook:fragmentsFor(structure)
    local doc = self.ui.document
    local cached = self.fragments
    if cached and cached.document == doc and cached.structure == structure then return cached.map end
    local sources = {}
    while true do
        local xp = "/body/DocFragment[" .. (#sources + 1) .. "]"
        if not doc:isXPointerInDocument(xp) then break end
        -- The fragment's opening tag, without its content.
        local html = doc:getHTMLFromXPointers(xp, xp, 0, true) or ""
        sources[#sources + 1] = util.htmlEntitiesToUtf8(html:match('<DocFragment[^>]-%sSource="([^"]*)"') or "")
    end
    local map = Position.fragmentMap(structure, sources)
    -- The files, for mapping annotations through their XHTML (humanbook/cfi.lua).
    map.sources = sources
    self.fragments = { document = doc, structure = structure, map = map }
    return map
end

function HumanBook:showAskDialog(conversation)
    local passage = conversation.passage
    local first = #conversation.turns == 0
    local dialog
    local function send(question, label)
        UIManager:close(dialog)
        self:sendQuestion(conversation, question, label)
    end
    local buttons = {}
    if first and passage then
        buttons[#buttons + 1] = {{
            text = _("Explain"),
            callback = function() send(Chat.EXPLAIN, _("Explain this")) end,
        }}
    end
    buttons[#buttons + 1] = {
        { text = _("Close"), id = "close", callback = function() UIManager:close(dialog) end },
        {
            text = _("Send"),
            is_enter_default = true,
            callback = function()
                local question = util.trim(dialog:getInputText() or "")
                if question ~= "" then
                    send(question, question)
                elseif first and passage then
                    send(Chat.EXPLAIN, _("Explain this"))
                end
            end,
        },
    }
    dialog = InputDialog:new{
        title = _("Chat"),
        description = first and passage and ("“" .. passage.text .. "”\n" .. passage.location) or nil,
        input_hint = not first and _("Ask a follow-up")
            or passage and _("Ask about this passage")
            or _("Ask about this book"),
        buttons = buttons,
    }
    UIManager:show(dialog)
    -- With a passage, Explain is one tap; the keyboard opens on the box.
    if first and passage then dialog:onCloseKeyboard() else dialog:onShowKeyboard() end
end

--- `choice` is the id of the choice the reader tapped, if they tapped one.
function HumanBook:sendQuestion(conversation, question, label, choice)
    local first = #conversation.messages == 0
    local message = Chat.userMessage(question, first and conversation.passage or nil, choice)
    self:whenConnected(function()
        local cancel
        local progress = InfoMessage:new{
            text = _("Asking Human Book…"),
            dismiss_callback = function() if cancel then cancel() end end,
        }
        UIManager:show(progress)
        self:withAccessToken(function(token, err)
            if err then
                UIManager:close(progress)
                self:notify(err)
                return
            end
            local messages = {}
            for _, m in ipairs(conversation.messages) do messages[#messages + 1] = m end
            messages[#messages + 1] = message
            local passage = conversation.passage
            local chunk = passage and passage.chunk_index or (self.tracking and self.tracking.chunk)
            cancel = ApiAsync.chat(self:apiBaseUrl() .. "/chat", token,
                Chat.body(messages, conversation.book.id, chunk), function(status, text, chat_err, choices)
                    cancel = nil
                    progress.dismiss_callback = nil
                    UIManager:close(progress)
                    if status ~= 200 or not text then
                        logger.warn("Human Book: ask failed:", status, chat_err)
                        if status == 429 and chat_err then
                            self:notify(chat_err)
                        else
                            self:notify(T(_("Could not ask Human Book: %1"),
                                status and status ~= 200 and ("HTTP " .. status) or chat_err or _("no answer")))
                        end
                        return
                    end
                    local answer = Chat.assistantMessage(text)
                    conversation.messages = messages
                    conversation.messages[#messages + 1] = answer
                    conversation.turns[#conversation.turns + 1] = {
                        question = label, answer = text, choices = choices, message_id = answer.id,
                        chunk_index = chunk,
                    }
                    self:showAnswer(conversation)
                end)
        end)
    end)
end

function HumanBook:showAnswer(conversation)
    local viewer
    local turns = conversation.turns
    local text = Chat.transcript(conversation.passage, turns)
    -- The newest answer's choices go above the usual buttons, two to a row.
    -- A tap sends the label, with the choice's id for the server.
    local buttons = {}
    for i, choice in ipairs(turns[#turns].choices or {}) do
        if i % 2 == 1 then buttons[#buttons + 1] = {} end
        table.insert(buttons[#buttons], {
            text = choice.label,
            callback = function()
                UIManager:close(viewer)
                self:sendQuestion(conversation, choice.label, choice.label, choice.id)
            end,
        })
    end
    buttons[#buttons + 1] = {
        {
            text = _("Ask a follow-up"),
            callback = function()
                UIManager:close(viewer)
                self:showAskDialog(conversation)
            end,
        },
        { text = _("Close"), callback = function() UIManager:close(viewer) end },
    }
    viewer = TextViewer:new{
        title = _("Chat"),
        text = text,
        justified = false,
        buttons_table = buttons,
    }
    self:addRatingButtons(viewer, conversation)
    UIManager:show(viewer)
    -- After a follow-up, open at the newest question rather than the passage.
    if #turns > 1 and viewer.scroll_widget then
        local previous = {}
        for i = 1, #turns - 1 do previous[i] = turns[i] end
        local earlier = Chat.transcript(conversation.passage, previous)
        viewer.scroll_widget:scrollToRatio(#earlier / #text)
    end
end

--- Thumbs up and down for the newest answer, in the chat's title bar.
-- TextViewer's title bar has one icon each side, its menu and close, so the
-- thumbs are added beside close. They go first among the title bar's widgets:
-- close's tap zone reaches left over them, and a tap goes to the first widget
-- that takes it.
function HumanBook:addRatingButtons(viewer, conversation)
    local titlebar = viewer.titlebar
    local close = titlebar and titlebar.right_button
    if not close then return end
    local turn = conversation.turns[#conversation.turns]
    local buttons = {}
    local function refresh()
        for rating, button in pairs(buttons) do
            button:setIcon(RATING_ICONS[rating][turn.rating == rating and "on" or "off"])
        end
        UIManager:setDirty(viewer, "ui", titlebar.dimen)
    end
    -- Two paddings from close, as between the thumbs.
    local right = titlebar.width - 2 * close.padding_right - close.width
    for _i, rating in ipairs({ -1, 1 }) do
        local button = IconButton:new{
            icon = RATING_ICONS[rating][turn.rating == rating and "on" or "off"],
            width = close.width,
            height = close.height,
            padding = close.padding_right,
            callback = function() self:rateAnswer(conversation, turn, rating, refresh) end,
            show_parent = viewer,
        }
        right = right - button:getSize().w
        button.overlap_offset = { right, 0 }
        buttons[rating] = button
        table.insert(titlebar, 1, button)
    end
end

--- The thumb already chosen takes the rating back. The other asks for an
-- optional note, so a rating is two taps, Send included. `note` is one typed
-- before a screenshot failed.
function HumanBook:rateAnswer(conversation, turn, rating, refresh, note)
    if turn.rating == rating then
        self:sendRating(conversation, turn, 0, nil, nil, function()
            turn.rating = nil
            refresh()
        end)
        return
    end
    local dialog, include_screenshot
    dialog = InputDialog:new{
        input = note,
        description = note and FEEDBACK_NO_SCREENSHOT or nil,
        title = rating == 1 and _("Good answer") or _("Poor answer"),
        input_hint = rating == 1 and _("What was good about it? (optional)") or _("What was wrong with it? (optional)"),
        allow_newline = true,
        text_height = Font:getFace("cfont").size * 5,
        buttons = { {
            { text = _("Cancel"), id = "close", callback = function() UIManager:close(dialog) end },
            {
                text = _("Send"),
                id = "send",
                callback = function()
                    local text = dialog:getInputText()
                    UIManager:close(dialog)
                    local screenshot
                    if include_screenshot.checked then
                        screenshot = self:captureScreenshot()
                        if not screenshot then
                            self:rateAnswer(conversation, turn, rating, refresh, text)
                            return
                        end
                    end
                    self:sendRating(conversation, turn, rating, text, screenshot, function()
                        turn.rating = rating
                        refresh()
                        UIManager:show(InfoMessage:new{ text = _("Thanks. Sent with this chat."), timeout = 2 })
                    end)
                end,
            },
        } },
    }
    include_screenshot = CheckButton:new{ text = FEEDBACK_SCREENSHOT, checked = true, parent = dialog }
    dialog:addWidget(include_screenshot)
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function HumanBook:sendRating(conversation, turn, rating, note, screenshot, done)
    local body = Feedback.body{
        id = Feedback.uuid(Sync.randomHex(16, readRandom)),
        message_id = turn.message_id,
        book_id = conversation.book.id,
        rating = rating,
        comment = note,
        chunk_index = turn.chunk_index,
        messages = conversation.messages,
        screenshot = screenshot,
    }
    self:whenConnected(function()
        self:apiRequest("POST", "/chat/feedback", body, function(status, _data, err)
            if status ~= 204 then
                logger.warn("Human Book: rating not sent:", status, err)
                self:notify(T(_("Could not send the rating: %1"),
                    status and ("HTTP " .. status) or err or _("no answer")))
                return
            end
            done()
        end)
    end)
end

--- The plugin's version, with the commit and build date `make dist` bakes in,
-- for telling which build a device runs.
function HumanBook:showAbout()
    local build = Version.commit and T(_("%1 · %2, built %3"), Update.label(Version), Version.commit, Version.built)
        or Update.label(Version)
    local server = self:apiBaseUrl():gsub("^https?://", "")
    self:notify(table.concat({
        _("Human Book for KOReader"),
        T(_("Version: %1"), build),
        T(_("KOReader: %1"), require("version"):getShortVersion()),
        T(_("Device: %1"), self:deviceName()),
        T(_("Server: %1"), server),
    }, "\n"))
end

--- Ask the API which builds this account may install. Readers get the
-- production build, offered only when it is newer; developers choose between
-- it and the dev build. The download is small, so it runs in the foreground
-- like a book download.
function HumanBook:checkForUpdates()
    if not Version.build then
        self:notify(_("This copy of Human Book is a development build, so it does not update itself."))
        return
    end
    self:whenConnected(function()
        self:withAccessToken(function(token, token_err)
            if token_err then
                self:notify(T(_("Could not check for updates: %1"), token_err))
                return
            end
            local available, err = Update.available(self:apiBaseUrl(), token)
            if not available then
                self:notify(T(_("Could not check for updates: %1"), err))
                return
            end
            if available.developer then
                self:showBuilds(available.builds, token)
            else
                self:offerProduction(available.builds, token)
            end
        end)
    end)
end

local function koreaderVersion()
    local KOReaderVersion = require("version")
    return KOReaderVersion:getNormalizedCurrentVersion(),
        function(rev) return (KOReaderVersion:getNormalizedVersion(rev)) end
end

function HumanBook:offerProduction(builds, token)
    local published
    for _i, build in ipairs(builds) do
        if build.channel == "production" then published = build end
    end
    if not published then
        self:notify(_("Could not check for updates: no build is published."))
        return
    end
    local decision = Update.decide(Version, published, koreaderVersion())
    if decision == "current" then
        self:notify(T(_("Human Book %1 is up to date."), Update.label(Version)))
    elseif decision == "incompatible" then
        self:notify(T(_("Human Book %1 needs KOReader %2 or later. Update KOReader first."),
            Update.label(published), published.min_koreader))
    else
        UIManager:show(ConfirmBox:new{
            text = T(_("Human Book %1 is available. You have %2."), Update.label(published), Update.label(Version)),
            ok_text = _("Update"),
            ok_callback = function() self:installUpdate(published, token) end,
        })
    end
end

--- "Release 0.5.7 (545) · 3f2a1bc, built 2026-11-02"
local function buildLine(build)
    local channel = build.channel == "dev" and _("Dev") or _("Release")
    local line = T(_("%1 %2"), channel, Update.label(build))
    if build.commit then line = line .. " · " .. build.commit end
    if build.built then line = T(_("%1, built %2"), line, build.built) end
    return line
end

--- Developers: every published build, to install whichever they want to test.
function HumanBook:showBuilds(builds, token)
    local dialog
    local buttons = {}
    for _i, choice in ipairs(Update.choices(builds, self.settings:readSetting("installed_sha256"), koreaderVersion())) do
        local build = choice.build
        local text = buildLine(build)
        if choice.state == "installed" then
            text = T(_("%1 (installed)"), text)
        elseif choice.state == "incompatible" then
            text = T(_("%1 (needs KOReader %2)"), text, build.min_koreader)
        end
        table.insert(buttons, {{
            text = text,
            enabled = choice.state == "install",
            callback = function()
                UIManager:close(dialog)
                self:installUpdate(build, token)
            end,
        }})
    end
    table.insert(buttons, {{ text = _("Close"), callback = function() UIManager:close(dialog) end }})
    local installed = Version.commit and T(_("%1 · %2"), Update.label(Version), Version.commit) or Update.label(Version)
    dialog = ButtonDialog:new{
        title = #builds > 0 and T(_("Installed: %1\nInstall a build:"), installed)
            or T(_("Installed: %1\nNo builds are published."), installed),
        buttons = buttons,
    }
    UIManager:show(dialog)
end

function HumanBook:installUpdate(published, token)
    local progress = InfoMessage:new{ text = T(_("Updating Human Book to %1…"), Update.label(published)) }
    UIManager:show(progress)
    UIManager:forceRePaint()
    local ok, err = Update.install(published, self:apiBaseUrl(), token, PLUGIN_DIR)
    UIManager:close(progress)
    if not ok then
        logger.warn("Human Book: update failed:", err)
        self:notify(T(_("Could not update Human Book: %1"), err))
        return
    end
    -- The zip cannot carry its own checksum, so the plugin keeps it to tell
    -- developers which published build is installed.
    self.settings:saveSetting("installed_sha256", published.sha256)
    self:flushSettings()
    UIManager:askForRestart(T(_("Human Book updated to %1. Restart KOReader to use it."), Update.label(published)))
end

--- Tools for testing the plugin, hidden from readers. Shown in the emulator,
-- to an account with the developer claim, when an access token or a server
-- other than production is already set (so a developer can always switch
-- back), or when settings/humanbook.lua has developer = true.
function HumanBook:developerMode()
    return Device:isEmulator()
        or self.settings:isTrue("developer")
        or Claims.developer(self.auth.tokens and self.auth.tokens.access_token)
        or self.settings:readSetting("token") ~= nil
        or self.settings:readSetting("server", "production") ~= "production"
end

function HumanBook:developerMenuItems()
    return {
        {
            text = _("Server"),
            sub_item_table = {
                self:serverMenuItem("production", _("Production (api.humanbookproject.com)")),
                self:serverMenuItem("dev", _("Dev (dev-api.humanbookproject.com)")),
                self:serverMenuItem("local_dev", _("Local (localhost:2421)")),
            },
        },
    }
end

function HumanBook:serverMenuItem(key, label)
    return {
        text = label,
        radio = true,
        checked_func = function() return self.settings:readSetting("server", "production") == key end,
        callback = function()
            self:cancelPositionCheck()
            if self.settings:readSetting("server", "production") ~= key then self:forgetLibrary() end
            self.settings:saveSetting("server", key)
            self:flushSettings()
        end,
    }
end

--- The library opens from the list saved at the last load or Sync, so it
-- works with Wi-Fi off, as a Kobo mostly is. With Wi-Fi already on, it is
-- refreshed under the reader's eyes; only a Kobo that has never loaded the
-- library asks to connect.
function HumanBook:showLibrary()
    -- The API has no signed-out library: every reader's starter books live in their own.
    if not self:signedIn() then
        self:notify(_("Sign in with your phone to see your library."))
        return
    end
    local saved = self.settings:readSetting("library")
    if saved then
        self:openLibraryMenu(saved)
        if NetworkMgr:isConnected() then self:refreshLibrary() end
        return
    end
    -- In the background, so a network that can't resolve names leaves the
    -- page usable while the request gives up.
    self:withNetwork(function()
        local loading = InfoMessage:new{ text = _("Loading library…") }
        UIManager:show(loading)
        self:apiRequest("GET", "/library", nil, function(status, data)
            UIManager:close(loading)
            if status ~= 200 or type(data) ~= "table" then
                self:notify(_("Could not load the library. Check Wi-Fi and try again."))
                return
            end
            self:saveLibrary(data)
            self:openLibraryMenu(self.settings:readSetting("library"))
        end)
    end)
end

function HumanBook:libraryView()
    return self.settings:readSetting("library_view") == LibraryView.GRID and LibraryView.GRID or LibraryView.LIST
end

function HumanBook:setLibraryView(view)
    self.settings:saveSetting("library_view", view)
    self:flushSettings()
    local menu = self.library_menu
    if menu then
        UIManager:close(menu)
        self:openLibraryMenu(self.settings:readSetting("library"))
    end
end

--- A downloaded book is an EPUB the cover browser draws with its cover and
-- progress. One not on this Kobo is drawn the same way with a placeholder cover
-- (LibraryView.menuFields), so every row and tile lines up.
function HumanBook:libraryItems(entries)
    local items = {}
    -- Synced progress by file, for the cover browser (LibraryView.menuFields).
    self.library_progress = {}
    -- Titles by file of the books not on this Kobo.
    self.library_missing = {}
    for _i, entry in ipairs(entries or {}) do
        local path = self:bookPath(entry.book)
        local downloaded = util.fileExists(path)
        if downloaded and Sync.progressLabel(entry) then
            self.library_progress[path] = Sync.percent(entry.currentPercentage)
        end
        if not downloaded then self.library_missing[path] = entry.book.title end
        table.insert(items, {
            text = entry.book.title,
            file = path,
            mandatory = "",
            entry = entry,
        })
    end
    return items
end

function HumanBook:openLibraryMenu(entries)
    local items = self:libraryItems(entries)
    if #items == 0 then
        self:notify(_("Your Human Book library is empty."))
        return
    end
    local fields = LibraryView.menuFields(self:libraryView(), function(file) return self.library_progress[file] end,
        function(file) return self.library_missing[file] end)
    fields.name = "humanbook_library"
    fields.title = _("Human Book library")
    fields.item_table = items
    fields.covers_fullscreen = true
    fields.is_borderless = true
    fields.is_popout = false
    fields.is_enable_shortcut = false
    fields.title_bar_left_icon = "appbar.menu"
    fields.onLeftButtonTap = function() self:showLibraryActions() end
    fields.onMenuSelect = function(_menu, item) self:openEntry(item.entry) end
    local menu = Menu:new(fields)
    function menu.onCloseWidget(this)
        if self.library_menu == this then self.library_menu = nil end
        LibraryView.onCloseWidget(this)
    end
    self.library_menu = menu
    UIManager:show(menu)
end

--- Redraw the open library after a load, a Sync or a download, on the page
-- the reader is looking at.
function HumanBook:updateLibraryMenu()
    local menu = self.library_menu
    if not menu then return end
    menu:switchItemTable(nil, self:libraryItems(self.settings:readSetting("library")),
        (menu.page - 1) * menu.perpage + 1)
end

function HumanBook:saveLibrary(entries)
    local saved = Sync.savedLibrary(entries)
    -- Positions still waiting to upload are newer than what the server sent.
    for _, queued in ipairs(self.queue or {}) do
        Sync.readInLibrary(saved, queued.slug, queued.event)
    end
    self.settings:saveSetting("library", saved)
    self:flushSettings()
    self:updateLibraryMenu()
end

function HumanBook:refreshLibrary()
    self:apiRequest("GET", "/library", nil, function(status, data, err)
        if status == 200 and type(data) == "table" then
            self:saveLibrary(data)
        else
            logger.warn("Human Book: could not refresh the library:", status or err)
        end
    end)
end

--- The saved library and when it was synced belong to one account on one server.
function HumanBook:forgetLibrary()
    self.settings:delSetting("library")
    self.settings:delSetting("last_synced")
    self.settings:delSetting("covers")
end

local function agoText(seconds)
    local unit, n = Sync.elapsed(seconds)
    if unit == "minute" then return T(N_("1 minute ago", "%1 minutes ago", n), n) end
    if unit == "hour" then return T(N_("1 hour ago", "%1 hours ago", n), n) end
    if unit == "day" then return T(N_("1 day ago", "%1 days ago", n), n) end
    return _("just now")
end

--- "Sync (2 hours ago)": when Sync last finished without an error.
function HumanBook:syncLabel()
    local at = self.settings:readSetting("last_synced")
    if not at then return _("Sync") end
    return T(_("Sync (%1)"), agoText(os.time() - at))
end

function HumanBook:showLibraryActions()
    local dialog
    local function row(text, action)
        return {{ text = text, callback = function() UIManager:close(dialog); action() end }}
    end
    local grid = self:libraryView() == LibraryView.GRID
    dialog = ButtonDialog:new{
        buttons = {
            row(self:syncLabel(), function() self:sync() end),
            row(grid and _("Show as list") or _("Show as grid"), function()
                self:setLibraryView(grid and LibraryView.LIST or LibraryView.GRID)
            end),
        },
    }
    UIManager:show(dialog)
end

--- Open a library book by slug, for gestures, deep links and the HTTP
-- inspector used to drive the emulator in development.
--- Sync, as a Kindle does it: one tap, "Syncing…", "Synced." The quick
-- part happens under the message: this Kobo's reading positions go up and
-- the open book is checked against other devices, which may offer to jump
-- (the offer stands in for "Synced."). Books this Kobo lacks then download
-- in the background, one at a time, while the reader carries on.
function HumanBook:sync()
    self:traceNetwork("manual_sync")
    if not self:signedIn() then
        self:notify(_("Sign in with your phone to see your library."))
        return
    end
    self:withNetwork(function()
        local syncing = InfoMessage:new{ text = _("Syncing…") }
        UIManager:show(syncing)
        UIManager:forceRePaint()
        if self.tracking then
            UIManager:unschedule(self.sample_task)
            self:samplePosition()
        end
        -- The library loads alongside position reconciliation, which waits
        -- for all queued uploads before checking another device's position,
        -- and alongside the open book's highlights and bookmarks.
        local pending, entries, offered, failure = 3, nil, false, nil
        local function closeSyncing()
            if syncing then UIManager:close(syncing) end
            syncing = nil
        end
        local function done(err)
            failure = failure or err
            pending = pending - 1
            if pending > 0 then return end
            Diagnostics.log("manual_sync_finished", { success = failure == nil, offered = offered })
            if not failure then
                self.settings:saveSetting("last_synced", os.time())
                self:flushSettings()
            end
            closeSyncing()
            if not offered and not self.suspended then
                UIManager:show(InfoMessage:new{
                    text = failure or _("Synced."), timeout = failure and 5 or 2,
                })
            end
            if entries then self:downloadMissing(entries) end
        end
        self:apiRequest("GET", "/library", nil, function(status, data, err)
            local ok = status == 200 and type(data) == "table"
            if ok then
                entries = data
                self:saveLibrary(data)
            else
                logger.warn("Human Book: sync could not load the library:", status or err)
            end
            done(not ok and self:syncError(status) or nil)
        end)
        if self.tracking and self.tracking.structure then
            self:checkOtherDevices("sync", function(did_offer, err)
                offered = did_offer
                if did_offer then closeSyncing() end
                done(err)
            end)
        else
            self:flushQueue(function(_, err) done(err) end)
        end
        self:syncNotebook(done)
    end)
end

--- Fetch the library books this Kobo lacks, one at a time in a subprocess,
-- so a page turn never waits on the network. Quiet: the books are there the
-- next time Library opens. A failure ends the run; the next Sync picks up
-- the rest, since a part-written file never replaces a copy (download.lua).
function HumanBook:downloadMissing(entries)
    if self.downloading then return end
    local books = Sync.toDownload(entries, {
        exists = function(book) return util.fileExists(self:bookPath(book)) end,
        version = function(book_id)
            self:cachedStructure(book_id)
            return self.structure_versions[book_id]
        end,
        is_open = function(book) return self:isOpen(self:bookPath(book)) end,
    })
    if #books == 0 then
        self:fetchCovers(entries)
        return
    end
    logger.info("Human Book: sync downloading", #books, "books")
    local function step(i)
        local book = books[i]
        if not book or self.suspended then
            self.downloading = nil
            if not book then self:fetchCovers(entries) end
            return
        end
        self:withAccessToken(function(token, err)
            if err or self.suspended then
                self.downloading = nil
                return
            end
            local url = string.format("%s/books/%s/epub", self:apiBaseUrl(), book.id)
            self.downloading = ApiAsync.download(url, token, self:bookPath(book), function(ok, download_err)
                if not ok then
                    logger.warn("Human Book: sync could not download", book.title, download_err)
                    self.downloading = nil
                    return
                end
                -- Positions are mapped through the book's structure, so it is
                -- cached with the copy it describes, as openEntry does.
                self:apiRequest("GET", "/books/" .. book.id, nil, function(status, full)
                    if status == 200 then self:cacheStructure(full) end
                    self:invalidateCover(self:bookPath(book))
                    self:updateLibraryMenu()
                    step(i + 1)
                end)
            end)
        end)
    end
    self.downloading = true
    step(1)
end

--- Fetch the covers KOReader cannot take from a book's EPUB (see Covers), one
-- at a time in the background once Sync's downloads are done. A cover that
-- fails is tried again at the next Sync.
function HumanBook:fetchCovers(entries)
    if self.downloading then return end
    local fetched = self.settings:readSetting("covers", {})
    local function settle(book)
        fetched[tostring(book.id)] = Covers.version(book)
        self.settings:saveSetting("covers", fetched)
    end
    local books, settled = Covers.toFetch(entries, {
        exists = function(book) return util.fileExists(self:bookPath(book)) end,
        epub_has_cover = function(book) return self:epubHasCover(self:bookPath(book)) end,
        fetched = function(book) return fetched[tostring(book.id)] end,
    })
    for _i, book in ipairs(settled) do settle(book) end
    if #settled > 0 then self:flushSettings() end
    if #books == 0 then return end
    logger.info("Human Book: sync fetching", #books, "covers")
    local function step(i)
        local book = books[i]
        if not book or self.suspended then
            self.downloading = nil
            return
        end
        self:withAccessToken(function(token, err)
            if err or self.suspended then
                self.downloading = nil
                return
            end
            local image = string.format("%s/cover-%s.%s", self:coverCacheDir(),
                tostring(book.id):gsub("[^%w%-_]", "_"), Covers.extension(book.coverS3Key))
            local url = string.format("%s/books/%s/cover", self:apiBaseUrl(), book.id)
            self.downloading = ApiAsync.download(url, token, image, function(ok, download_err)
                if ok then
                    self:setCover(self:bookPath(book), image)
                    settle(book)
                    self:flushSettings()
                    self:updateLibraryMenu()
                else
                    logger.warn("Human Book: sync could not fetch the cover of", book.title, download_err)
                end
                os.remove(image)
                step(i + 1)
            end)
        end)
    end
    self.downloading = true
    step(1)
end

function HumanBook:coverCacheDir()
    local dir = DataStorage:getDataDir() .. "/cache/humanbook"
    util.makePath(dir)
    return dir
end

function HumanBook:epubHasCover(path)
    local Archiver = require("ffi/archiver")
    local reader = Archiver.Reader:new()
    if not reader:open(path) then return false end
    for _entry in reader:iterate() do end
    local opf_path = Covers.opfPath(reader:extractToMemory("META-INF/container.xml"))
    local has_cover = opf_path ~= nil and Covers.opfHasCover(reader:extractToMemory(opf_path))
    reader:close()
    return has_cover
end

--- Make `image` the book's cover, as KOReader's Book information › Set cover
-- does: a cover file beside the book's settings, used by the library, the
-- file browser and the sleep screen.
function HumanBook:setCover(path, image)
    local DocSettings = require("docsettings")
    local old = DocSettings:findCustomCoverFile(path)
    if old then os.remove(old) end
    DocSettings:flushCustomCover(path, image)
    self:invalidateCover(path)
end

--- Forget what the cover browser took from a book, after a new copy or cover.
function HumanBook:invalidateCover(path)
    LibraryView.bookInfoManager():deleteBookInfo(path)
    require("ui/widget/booklist").resetBookInfoCache(path)
end

function HumanBook:openSlug(slug)
    if not self:signedIn() then
        self:notify(_("Sign in with your phone to see your library."))
        return
    end
    for _i, entry in ipairs(self.settings:readSetting("library", {})) do
        if entry.book.slug == slug then
            self:openEntry(entry)
            return
        end
    end
    self:withNetwork(function()
        self:apiRequest("GET", "/library", nil, function(status, entries, err)
            if status ~= 200 or type(entries) ~= "table" then
                self:notify(T(_("Could not load library: %1"), err or ("HTTP " .. tostring(status))))
                return
            end
            self:saveLibrary(entries)
            for _i, entry in ipairs(self.settings:readSetting("library")) do
                if entry.book.slug == slug then
                    self:openEntry(entry)
                    return
                end
            end
            self:notify(T(_("Book not in library: %1"), slug))
        end)
    end)
end

--- Open a library book. Only one not yet on this Kobo needs Wi-Fi first.
function HumanBook:openEntry(entry)
    local book = entry.book
    local path = self:bookPath(book)
    if not util.fileExists(path) then
        self:withNetwork(function()
            self:downloadBook(book, path, function(ok, err)
                if not ok then
                    self:notify(T(_("Download failed: %1"), err))
                    return
                end
                self:showBook(path, book)
            end)
        end)
        return
    end
    -- The structure cached with the last download records which version of
    -- the book it was. A book edited on the server since then comes down
    -- again when Wi-Fi is on, so the copy here matches the structure
    -- positions are mapped through. Offline, or if that download fails, the
    -- copy here opens with the structure cached alongside it.
    self:cachedStructure(book.id)
    local version = self.structure_versions[book.id]
    local edited = version ~= nil and version ~= book.updatedAt and not self:isOpen(path)
    if edited and NetworkMgr:isConnected() then
        self:downloadBook(book, path, function(ok, err)
            if not ok then logger.warn("Human Book: kept the copy here of", book.slug, err) end
            self:showBook(path, book)
        end)
        return
    end
    self:showBook(path, book)
end

--- Download a book with the structure that describes that copy, in the
-- background so a slow network leaves the page usable: `callback(ok, err)`.
function HumanBook:downloadBook(book, path, callback)
    local progress = InfoMessage:new{ text = T(_("Downloading “%1”…"), book.title) }
    UIManager:show(progress)
    self:withAccessToken(function(token, token_err)
        if token_err then
            UIManager:close(progress)
            callback(false, token_err)
            return
        end
        local url = string.format("%s/books/%s/epub", self:apiBaseUrl(), book.id)
        ApiAsync.download(url, token, path, function(ok, err)
            if not ok then
                UIManager:close(progress)
                callback(false, err)
                return
            end
            self:invalidateCover(path)
            self:apiRequest("GET", "/books/" .. Sync.escapePath(book.id), nil, function(status, full)
                UIManager:close(progress)
                if status == 200 then self:cacheStructure(full) end
                callback(true)
            end)
        end)
    end)
end

function HumanBook:showBook(path, book)
    self:rememberBook(path, book)
    if self.library_menu then UIManager:close(self.library_menu) end
    -- Where to start (the first time on this device) is decided once the
    -- reader is open: see checkOtherDevices. A book whose structure is not
    -- cached gets it when tracking starts, or once Wi-Fi connects.
    local ReaderUI = require("apps/reader/readerui")
    ReaderUI:showReader(path)
end

function HumanBook:structureCachePath(book_id)
    local dir = DataStorage:getDataDir() .. "/cache/humanbook"
    util.makePath(dir)
    return dir .. "/" .. tostring(book_id):gsub("[^%w%-_]", "_") .. ".json"
end

function HumanBook:cachedStructure(book_id)
    if self.structures[book_id] then return self.structures[book_id] end
    local file = io.open(self:structureCachePath(book_id), "r")
    if not file then return nil end
    local raw = file:read("*a")
    file:close()
    local ok, cached = pcall(JSON.decode, raw)
    if not ok or type(cached) ~= "table" or type(cached.structure) ~= "table" then return nil end
    -- A structure cached before element_xpath existed cannot place the
    -- reader, so it counts as not cached and is fetched again.
    if not Position.hasXPaths(cached.structure) then return nil end
    self.structures[book_id] = cached.structure
    self.structure_versions[book_id] = cached.updatedAt
    return cached.structure
end

function HumanBook:cacheStructure(book)
    if type(book) ~= "table" or type(book.bookStructure) ~= "table" then return nil end
    self.structures[book.id] = book.bookStructure
    self.structure_versions[book.id] = book.updatedAt
    local file = io.open(self:structureCachePath(book.id), "w")
    if file then
        file:write(JSON.encode({ updatedAt = book.updatedAt, structure = book.bookStructure }))
        file:close()
    end
    return book.bookStructure
end

--- Without blocking: for work done while the reader is reading.
function HumanBook:loadStructure(book, callback)
    local cached = self:cachedStructure(book.id)
    if cached then
        callback(cached)
        return
    end
    self:apiRequest("GET", "/books/" .. Sync.escapePath(book.id), nil, function(status, data, err)
        if status == 200 then
            callback(self:cacheStructure(data))
        else
            logger.warn("Human Book: could not load the book structure:", status or err)
            callback(nil)
        end
    end)
end

--- Go to the page where a chunk starts. The current page goes on KOReader's
-- location stack first, so "Go back" returns to it.
function HumanBook:gotoChunk(structure, chunk_index, locator)
    local chunk = Position.chunkByIndex(structure, chunk_index)
    local fragments = self:fragmentsFor(structure)
    local revision = self.tracking and self.tracking.book.updatedAt
    local anchor = Anchor.parse(locator, revision, JSON.decode)
    local precise = anchor and Anchor.toXPointer(anchor, fragments, self.ui.document)
    local landing = precise or chunk and Position.chunkXPointer(chunk, fragments)
    if not (landing and self.ui.document:isXPointerInDocument(landing)) then return false end
    logger.dbg("Human Book: going to chunk", chunk_index, "at", landing)
    self.ui.link:addCurrentLocationToStack()
    self.ui.rolling:onGotoXPointer(landing)
    return true, precise and locator or nil
end

function HumanBook:deviceId()
    local id = self.settings:readSetting("device_id")
    if not id then
        id = "kobo-" .. Sync.randomHex(8, readRandom)
        self.settings:saveSetting("device_id", id)
        self:flushSettings()
    end
    return id
end

function HumanBook:deviceName()
    return Sync.deviceName(Device.model, Device:isEmulator())
end

--- Hide the generated contents page in Human Book's EPUBs, as the web and iOS
-- readers do. It is in the spine with linear="no", which KOReader shows unless
-- "Hide non-linear fragments" is on, and that is off by default.
-- DocSettingsLoad comes after plugins load and before ReaderRolling reads the
-- setting, so the book opens with it already applied.
function HumanBook:onDocSettingsLoad(doc_settings, document)
    if not (document and document.file) then return end
    if not self.settings:readSetting("books", {})[document.file] then return end
    -- Set once per book, so a reader who turns it off again keeps their choice.
    if doc_settings:isTrue("humanbook_hide_nonlinear") then return end
    doc_settings:makeTrue("humanbook_hide_nonlinear")
    doc_settings:makeTrue("hide_nonlinear_flows")
    -- A book opened before this was set may have been left on the contents
    -- page, the first fragment; without a position, KOReader opens it on the
    -- first page in the reading order instead.
    if Position.parseDocFragment(doc_settings:readSetting("last_xpointer")) == 1 then
        doc_settings:delSetting("last_xpointer")
    end
end

function HumanBook:onReaderReady()
    self:startTracking()
    -- Readers who signed in before the prompt existed are asked on opening a
    -- book, once the continue-from offer has had its turn.
    UIManager:scheduleIn(4, function()
        if self.tracking and not self.offer_dialog then self:offerWifiRestore() end
    end)
end

--- Begin reporting positions for the open book, if it came from Human Book and
-- there is an account to report them to.
function HumanBook:startTracking()
    UIManager:unschedule(self.sample_task)
    self.tracking = nil
    local book = self:currentBook()
    if not (book and self.ui.rolling and self:signedIn()) then return end
    local tracking = {
        book = book,
        session_id = Sync.randomHex(8, readRandom),
        last_move = self:moveState(),
    }
    self.tracking = tracking
    Diagnostics.log("tracking_started", { book = book.slug, session_id = tracking.session_id })
    -- Let KOReader finish restoring the page before saying where it opened.
    UIManager:scheduleIn(0.5, function()
        if self.tracking == tracking then self:prepareTracking(tracking) end
    end)
end

function HumanBook:prepareTracking(tracking)
    self:loadStructure(tracking.book, function(structure)
        if self.tracking ~= tracking or not structure then return end
        tracking.structure = structure
        self:checkOtherDevices("open")
        self.notebook:sync()
    end)
end

function HumanBook:moveState()
    local link = self.ui.link
    return {
        stack_depth = link and link.location_stack and #link.location_stack or 0,
        page = self.ui.document and self.ui.document:getCurrentPage() or nil,
    }
end

function HumanBook:onPageUpdate()
    if self.tracking then
        self:cancelPositionCheck()
        self.tracking.revision = (self.tracking.revision or 0) + 1
        self:closeOffer()
        UIManager:unschedule(self.sample_task)
        UIManager:scheduleIn(SAMPLE_DELAY, self.sample_task)
    end
end

HumanBook.onPosUpdate = HumanBook.onPageUpdate

--- Locate the page and queue a position when the reader reached a new chunk.
-- `cause` overrides what the location stack implies (open, resume); `chunk`
-- overrides the located chunk when the reader was sent to a known one.
function HumanBook:samplePosition(cause, chunk, destination)
    local tracking = self.tracking
    if not (tracking and tracking.structure and self.ui.document) then return end
    local xpointer = self.ui.document:getXPointer()
    local move = self:moveState()
    local kind = cause or Sync.classifyMove(tracking.last_move, move)
    tracking.last_move = move
    local match = Position.chunkAt(tracking.structure, self:fragmentsFor(tracking.structure), xpointer, self:compareXPointers())
    local located = match and match.index
    if chunk then
        -- Sent to a known chunk: the page it starts on may begin with the end
        -- of the paragraph before, which is not a move of its own.
        tracking.landing_chunk = located
    else
        if not located then return end
        chunk = located
        -- A new page within a long chunk is news too; layout repeats are not.
        if not cause and xpointer == tracking.xpointer then return end
        if not cause and chunk == tracking.landing_chunk then
            tracking.landing_chunk = nil
            if xpointer == tracking.xpointer then return end
        end
        tracking.landing_chunk = nil
    end
    tracking.chunk = chunk
    tracking.xpointer = xpointer
    local text = self.ui.document:getTextFromXPointer(xpointer)
    local anchor = match and Anchor.fromXPointer(xpointer, match.spine_index, tracking.book.updatedAt, text)
    self:enqueue(tracking.book.slug, Sync.event{
        id = Sync.randomHex(16, readRandom),
        chunk_index = chunk,
        percentage = self.ui.rolling and self.ui.rolling:getLastPercent(),
        locator = destination or anchor and JSON.encode(anchor) or xpointer,
        cause = kind,
        session_id = tracking.session_id,
        device_id = self:deviceId(),
        device_name = self:deviceName(),
        at = os.time(),
    })
end

function HumanBook:enqueue(slug, event)
    Sync.enqueue(self.queue, slug, event, self.inflight)
    -- Saved with the queue; the library is only read when it is opened.
    Sync.readInLibrary(self.settings:readSetting("library"), slug, event)
    if event.cause ~= "open" then self.position_times[slug] = event.occurredAt end
    Diagnostics.log("position_queued", {
        book = slug, event_id = event.id, cause = event.cause, chunk = event.chunkIndex,
        occurred_at = event.occurredAt, session_id = event.sessionId, queued = #self.queue,
    })
    self.unsaved = self.unsaved + 1
    if self.unsaved >= PERSIST_EVERY or event.cause ~= "page" then self:saveQueue() end
    self:scheduleFlush(event.cause == "page" and FLUSH_DELAY or 1)
end

function HumanBook:saveQueue()
    self.unsaved = 0
    self.settings:saveSetting("position_queue", self.queue)
    self.settings:saveSetting("position_times", self.position_times)
    self:flushSettings()
end

function HumanBook:scheduleFlush(delay)
    UIManager:unschedule(self.flush_task)
    UIManager:scheduleIn(delay, self.flush_task)
end

function HumanBook:syncError(status)
    if status == 401 then return _("Could not sync. Please sign in again.") end
    return _("Could not sync. Check Wi-Fi and try again.")
end

function HumanBook:finishFlush(err, status)
    self.flushing = false
    self.inflight = {}
    local waiters = self.flush_waiters or {}
    self.flush_waiters = nil
    err = self.flush_error or err
    self.flush_error = nil
    Diagnostics.log("flush_finished", { success = err == nil, queued = #self.queue, waiters = #waiters })
    for _, done in ipairs(waiters) do done(err == nil, err, status) end
end

--- Drain the queue, joining an existing upload when there is one. Every
-- waiter completes after all batches, or on failure, including on suspend.
-- Never turns Wi-Fi on: offline positions go when it next connects.
function HumanBook:flushQueue(done)
    if done then
        self.flush_waiters = self.flush_waiters or {}
        self.flush_waiters[#self.flush_waiters + 1] = done
    end
    if self.flushing then
        Diagnostics.log("flush_joined", { queued = #self.queue })
        return
    end
    if #self.queue == 0 then self:finishFlush(); return end
    local blocked = self.suspended and "suspended" or not self:signedIn() and "signed_out"
        or not NetworkMgr:isConnected() and "offline"
    if blocked then
        Diagnostics.log("flush_deferred", { reason = blocked, queued = #self.queue })
        self:traceNetwork("flush_deferred_network")
        self:finishFlush(_("Reading position saved on this Kobo. Connect to Wi-Fi and sync again."))
        return
    end
    local slug, events = Sync.nextBatch(self.queue, Sync.BATCH_SIZE)
    local ids = {}
    for _, event in ipairs(events) do ids[event.id] = true end
    self.flushing = true
    self.inflight = ids
    Diagnostics.log("flush_batch_started", { book = slug, count = #events, queued = #self.queue })
    self:apiRequest("POST", "/library/" .. Sync.escapePath(slug) .. "/positions", { events = events },
        function(status, _, err)
            Diagnostics.log("flush_batch_finished", {
                book = slug, count = #events, status = status or "no_response",
                outcome = status == 200 and "sent" or Sync.shouldRetry(status) and "retry" or "rejected",
                retry_seconds = Sync.shouldRetry(status) and RETRY_DELAY or nil,
                error = Diagnostics.errorKind(err),
            })
            self.inflight = {}
            if status == 200 or not Sync.shouldRetry(status) then
                if status ~= 200 then
                    logger.warn("Human Book: the server rejected", #events, "positions for", slug, "HTTP", status)
                    self.flush_error = self:syncError(status)
                end
                self.queue = Sync.remove(self.queue, ids)
                if status == 200 and self.tracking and self.tracking.book.slug == slug then
                    self.notebook:afterPositions()
                end
                self:saveQueue()
                if #self.queue > 0 then
                    -- Keep the upload marked busy until the next batch starts,
                    -- so callers in between join rather than start another.
                    UIManager:nextTick(function()
                        self.flushing = false
                        self:flushQueue()
                    end)
                else
                    self:finishFlush()
                end
            else
                logger.warn("Human Book: could not send positions:", status or err)
                self:scheduleFlush(RETRY_DELAY)
                self:finishFlush(self:syncError(status), status)
            end
        end)
end

--- One reconnect cycle owns its timers and immutable reading context. A
-- connected signal may precede DHCP/DNS; retry without requiring another one.
function HumanBook:cancelPositionCheck()
    local cycle = self.position_check
    self.position_check = nil
    if cycle and cycle.retry_task then UIManager:unschedule(cycle.retry_task) end
end

--- Offer to continue from where the reader got to on another device.
-- `reason` is "open", "resume" or "sync"; `done(offered, error)` completes
-- after pending uploads and the remote check, or when either fails.
function HumanBook:checkOtherDevices(reason, done, cycle)
    Diagnostics.log("remote_check", { reason = reason, queued = #self.queue })
    done = done or function() end
    local tracking = self.tracking
    if not (tracking and tracking.structure) then
        Diagnostics.log("remote_check_skipped", { reason = "not_tracking" })
        done(false)
        return
    end
    if not cycle then
        local active = self.position_check
        if active and active.tracking == tracking and active.revision == (tracking.revision or 0) then
            -- Manual sync gets its own completion; connection notifications join.
            if reason ~= "sync" then done(false); return end
        end
        self:cancelPositionCheck()
        cycle = { tracking = tracking, revision = tracking.revision or 0, attempt = 0,
            server = self.settings:readSetting("server", "production"),
            account = self.settings:readSetting("account") }
        self.position_check = cycle
    end
    local book = tracking.book
    local revision = cycle.revision
    local function current()
        return self.position_check == cycle and self.tracking == tracking and not self.suspended
            and (tracking.revision or 0) == revision
            and self.settings:readSetting("server", "production") == cycle.server
            and self.settings:readSetting("account") == cycle.account and self:signedIn()
    end
    if not current() then done(false); return end
    local function finish(offered, err, transient)
        if not current() then done(false); return end
        if transient and cycle.attempt < 5 then
            cycle.attempt = cycle.attempt + 1
            tracking.pending_check = reason
            cycle.retry_task = function()
                if current() then self:checkOtherDevices(reason, nil, cycle) end
            end
            local delay = 2 ^ (cycle.attempt - 1)
            Diagnostics.log("remote_check_retry", { attempt = cycle.attempt, delay = delay })
            UIManager:scheduleIn(delay, cycle.retry_task)
        else
            self:cancelPositionCheck()
            if not transient then tracking.pending_check = nil end
        end
        done(offered, err)
    end
    local first_open = reason == "open" and not self.settings:readSetting("opened_" .. book.id)
    -- The open is recorded once, where the book opened, before any jump.
    local function recordOpen()
        if reason ~= "open" or tracking.opened then return end
        tracking.opened = true
        self:samplePosition("open")
        self.settings:saveSetting("opened_" .. book.id, true)
        self:flushSettings()
    end
    if not NetworkMgr:isConnected() then
        Diagnostics.log("remote_check_deferred", { reason = "offline" })
        tracking.pending_check = reason
        recordOpen()
        finish(false, _("Reading position saved on this Kobo. Connect to Wi-Fi and sync again."), true)
        return
    end
    self:flushQueue(function(sent, flush_err, flush_status)
        if not current() then
            Diagnostics.log("remote_check_skipped", { reason = "interrupted" })
            done(false, _("Sync interrupted. Try again."))
            return
        end
        if not sent then
            Diagnostics.log("remote_check_deferred", { reason = "upload_failed" })
            tracking.pending_check = reason
            recordOpen()
            finish(false, flush_err, Sync.shouldRetry(flush_status) and flush_status ~= 401)
            return
        end
        tracking.pending_check = nil
        self:apiRequest("GET", "/library/" .. Sync.escapePath(book.slug) .. "/position", nil, function(status, position, err)
            if not current() then
                if self.tracking == tracking and (tracking.revision or 0) ~= revision then recordOpen() end
                Diagnostics.log("remote_check_skipped", { reason = "interrupted" })
                done(false, _("Sync interrupted. Try again."))
                return
            end
            if status ~= 200 or type(position) ~= "table" then
                logger.warn("Human Book: could not check other devices:", status or err)
                recordOpen()
                finish(false, self:syncError(status), Sync.shouldRetry(status) and status ~= 401)
                return
            end
            if (tracking.revision or 0) ~= revision then
                Diagnostics.log("remote_check_skipped", { reason = "reader_moved" })
                -- Even a move inside the debounce window invalidates the answer.
                -- Record that reading before an open event can consume its sample.
                self:samplePosition()
                recordOpen()
                done(false)
                return
            end
            self:cancelPositionCheck()
            tracking.pending_check = nil
            -- A book never read anywhere has "latest": null, which LuaJSON
            -- decodes to its null sentinel, a function, not nil.
            local latest = type(position.latest) == "table" and position.latest or nil
            local offer, no_offer_reason = Sync.offer(position, {
                device_id = self:deviceId(),
                current_chunk = not first_open and tracking.chunk or nil,
                precise = Anchor.parse(latest and latest.locator, book.updatedAt, JSON.decode) ~= nil,
                visible = function(locator)
                    local a = Anchor.parse(locator, book.updatedAt, JSON.decode)
                    local xp = a and Anchor.toXPointer(a, self:fragmentsFor(tracking.structure), self.ui.document)
                    return xp and self.ui.document:getPageFromXPointer(xp) == self.ui.document:getCurrentPage()
                end,
                local_at = self.position_times[book.slug],
                dismissed = not first_open and self.settings:readSetting("dismissed_" .. book.id) or nil,
                now = os.time(),
            })
            Diagnostics.log("remote_position_decision", {
                book = book.slug, reason = no_offer_reason or "offer",
                current_chunk = tracking.chunk, remote_chunk = offer and offer.chunk_index,
                local_at = self.position_times[book.slug], first_open = first_open and true or false,
            })
            if first_open then
                -- The first time a book opens here, start where the reader left
                -- off elsewhere without asking.
                if offer and self:gotoChunk(tracking.structure, offer.chunk_index, offer.locator) then
                    UIManager:show(Notification:new{
                        text = T(_("Opened at %1% · %2"), offer.percent, offer.detail),
                    })
                end
                recordOpen()
                done(false)
                return
            end
            recordOpen()
            if not offer then
                done(false)
                return
            end
            self:showOffer(offer)
            done(true)
        end)
    end)
end

--- Ask once to turn on KOReader's "Restore Wi-Fi connection on resume", so
-- positions read after waking reach other devices. See humanbook/wifi.lua.
function HumanBook:offerWifiRestore()
    if self.wifi_dialog or not Wifi.shouldOffer{
        has_restore = Device:hasWifiRestore() and true or false,
        signed_in = self:signedIn(),
        restore_on = G_reader_settings:isTrue("auto_restore_wifi"),
        asked = self.settings:isTrue("wifi_restore_asked"),
    } then
        return
    end
    self:showWifiRestore()
end

function HumanBook:showWifiRestore()
    local function answered()
        self.wifi_dialog = nil
        self.settings:saveSetting("wifi_restore_asked", true)
        self:flushSettings()
    end
    self.wifi_dialog = ConfirmBox:new{
        text = _("Keep your place in sync?") .. "\n\n"
            .. _("The Kobo turns Wi-Fi off when it sleeps. Human Book can reconnect it when the Kobo wakes, so your phone knows where you got to.") .. "\n\n"
            .. _("Uses a little more battery. You can change this in Network › Restore Wi-Fi connection on resume."),
        ok_text = _("Turn on"),
        cancel_text = _("Not now"),
        ok_callback = function()
            answered()
            G_reader_settings:makeTrue("auto_restore_wifi")
            G_reader_settings:flush()
        end,
        cancel_callback = answered,
        -- It appears after sign-in or a book opening, mid-tap for some readers.
        flush_events_on_show = true,
    }
    UIManager:show(self.wifi_dialog)
end

function HumanBook:closeOffer()
    if self.offer_dialog then UIManager:close(self.offer_dialog) end
    self.offer_dialog = nil
end

function HumanBook:showOffer(offer)
    self:closeOffer()
    local tracking = self.tracking
    offer.tracking = tracking
    offer.revision = tracking and (tracking.revision or 0)
    self.offer_dialog = ConfirmBox:new{
        text = T(_("Continue from %1%?"), offer.percent) .. "\n" .. offer.detail,
        ok_text = _("Go there"),
        cancel_text = _("Stay here"),
        ok_callback = function()
            self.offer_dialog = nil
            self:acceptOffer(offer)
        end,
        cancel_callback = function()
            self.offer_dialog = nil
            self:dismissOffer(offer)
        end,
    }
    UIManager:show(self.offer_dialog)
end

function HumanBook:acceptOffer(offer)
    local tracking = self.tracking
    if not (tracking and tracking.structure) or offer.tracking ~= tracking
        or offer.revision ~= (tracking.revision or 0) then
        Diagnostics.log("offer_skipped", { reason = "stale" })
        return
    end
    UIManager:unschedule(self.sample_task)
    local moved, destination = self:gotoChunk(tracking.structure, offer.chunk_index, offer.locator)
    if moved then
        Diagnostics.log("offer_accepted", { chunk = offer.chunk_index })
        self:samplePosition("resume", offer.chunk_index, destination)
    end
end

--- Staying here is remembered, so the same position is not offered again;
-- anything newer from another device still is.
function HumanBook:dismissOffer(offer)
    local tracking = self.tracking
    if not tracking or offer.tracking ~= tracking or offer.revision ~= (tracking.revision or 0) then return end
    Diagnostics.log("offer_dismissed", { chunk = offer.chunk_index })
    self.settings:saveSetting("dismissed_" .. tracking.book.id, offer.key)
    self:flushSettings()
end

-- Actions for gestures and for quick-menu plugins such as SimpleUI and Neo
-- QuickSettings, which offer KOReader's actions as shortcuts: a reader whose
-- menus are rearranged can still put Human Book wherever they like.
function HumanBook:onDispatcherRegisterActions()
    Dispatcher:registerAction("humanbook_menu", {
        category = "none", event = "HumanBookShowMenu", title = _("Human Book"), general = true,
    })
    Dispatcher:registerAction("humanbook_library", {
        category = "none", event = "HumanBookShowLibrary", title = _("Human Book: Library"), general = true,
    })
    Dispatcher:registerAction("humanbook_sync", {
        category = "none", event = "HumanBookSync", title = _("Human Book: Sync"), general = true,
    })
end

--- The H tab's items as a menu of their own, for the Human Book action.
function HumanBook:onHumanBookShowMenu()
    local account_items = {}
    local items = { icon = TAB_ICON }
    for _, entry in ipairs(self:menuEntries(account_items)) do items[#items + 1] = entry[2] end
    self:refreshMenu(account_items)
    local container = CenterContainer:new{
        covers_header = true,
        ignore = "height",
        dimen = Device.screen:getSize(),
    }
    container[1] = require("ui/widget/touchmenu"):new{
        width = Device.screen:getWidth(),
        tab_item_table = { items },
        show_parent = container,
        close_callback = function() UIManager:close(container) end,
    }
    UIManager:show(container)
    return true
end

function HumanBook:onHumanBookShowLibrary()
    self:showLibrary()
    return true
end

function HumanBook:onHumanBookSync()
    self:sync()
    return true
end

if Device:isEmulator() then
    logger.info("Human Book plugin loaded")
end

return HumanBook
