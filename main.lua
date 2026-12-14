local Blitbuffer = require("ffi/blitbuffer")
local ButtonDialog = require("ui/widget/buttondialog")
local ConfirmBox = require("ui/widget/confirmbox")
local DataStorage = require("datastorage")
local DocSettings = require("docsettings")
local Device = require("device")
local Dispatcher = require("dispatcher")  -- luacheck:ignore
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local InfoMessage = require("ui/widget/infomessage")
local InputDialog = require("ui/widget/inputdialog")
local Menu = require("ui/widget/menu")
local MultiInputDialog = require("ui/widget/multiinputdialog")
local SpinWidget = require("ui/widget/spinwidget")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local lfs = require("libs/libkoreader-lfs")
local _ = require("gettext")
local T = require("ffi/util").template
local Screen = Device.screen

local ZoteroAPI = require("zoteroapi")
local Lib = require("zoterolibrary")

local DEFAULT_LINES_PER_PAGE = 14
local AUTO_SYNC_AFTER = 6 * 3600 -- seconds

local SORT_LABELS = {
    title = _("Title"),
    author = _("Author"),
    year = _("Year (newest)"),
    added = _("Date added (newest)"),
}

local function getNetworkMgr()
    local ok, NetworkMgr = pcall(require, "ui/network/manager")
    if ok then return NetworkMgr end
end

-- Turn Wi-Fi on (or prompt) before network work, the way other KOReader plugins do.
local function whenOnline(fn)
    local NetworkMgr = getNetworkMgr()
    if NetworkMgr and NetworkMgr.runWhenOnline then
        NetworkMgr:runWhenOnline(fn)
    else
        fn()
    end
end

local function isOnline()
    local NetworkMgr = getNetworkMgr()
    return NetworkMgr and NetworkMgr.isOnline and NetworkMgr:isOnline()
end

local function notify(text, icon, timeout)
    UIManager:show(InfoMessage:new{
        text = text,
        icon = icon or "notice-info",
        timeout = timeout or 3,
    })
end

-- Reflow: KOReader keeps it per book in the sidecar as kopt_text_wrap
-- (1 = on) alongside kopt_max_columns. Set on first open only, so a choice
-- made later in the reader (e.g. reflow off for a scanned book) sticks.
local function reflowEnabledByDefault()
    return ZoteroAPI.getSettings():nilOrTrue("reflow_pdfs")
end

local function getBookReflow(path)
    local ok, ds = pcall(DocSettings.open, DocSettings, path)
    if not ok or not ds then return nil end
    return ds:readSetting("kopt_text_wrap"), ds
end

local function setBookReflow(path, on)
    local _v, ds = getBookReflow(path)
    if not ds then return false end
    ds:saveSetting("kopt_text_wrap", on and 1 or 0)
    if on and ds:readSetting("kopt_max_columns") == nil then
        ds:saveSetting("kopt_max_columns", 2) -- split two-column journal pages
    end
    ds:flush()
    return true
end

local function applyDefaultReflow(path)
    if not reflowEnabledByDefault() then return end
    if not path:lower():match("%.pdf$") then return end
    local current = getBookReflow(path)
    if current == nil then setBookReflow(path, true) end
end

local function lastSyncText()
    local t = ZoteroAPI.getLastSyncTime()
    if not t then return _("never") end
    return os.date("%b %d %H:%M", t)
end

-------------------------------------------------------------------------------
-- Browser
-------------------------------------------------------------------------------

local ZoteroBrowser = Menu:extend{
    no_title = false,
    is_borderless = true,
    is_popout = false,
    parent = nil,
    title_bar_left_icon = "appbar.search",
    covers_full_screen = true,
    return_arrow_propagation = false,
    items_max_lines = 2,
}

function ZoteroBrowser:init()
    Menu.init(self)
    -- The navigation stack survives closing and reopening (e.g. after reading),
    -- so the tab comes back to where you were.
    self.stack = self.stack or {}
    self.paths = self.stack -- Menu enables its back arrow when #paths > 0
end

-- view: { type = "root" | "collection" | "all" | "recent" | "downloaded" | "unfiled" | "search",
--         key = collection key, query = search text, title = string }
function ZoteroBrowser:currentView()
    return self.stack[#self.stack] or { type = "root", title = "Zotero" }
end

function ZoteroBrowser:push(view)
    -- remember which row we came from so Back returns to it
    local cur = self.stack[#self.stack]
    if cur then cur.return_to = view.from_key else self.root_return_to = view.from_key end
    table.insert(self.stack, view)
    self:render()
end

function ZoteroBrowser:onReturn()
    table.remove(self.stack)
    local cur = self.stack[#self.stack]
    local back_to = cur and cur.return_to or (not cur and self.root_return_to)
    self:render(back_to and { row_id = back_to } or nil)
    return true
end

function ZoteroBrowser:resetToRoot()
    for i = #self.stack, 1, -1 do self.stack[i] = nil end
end

local function entryRow(e)
    local text = e.title
    if e.author_short and e.author_short ~= "" then
        text = text .. "  · " .. e.author_short
    end
    local cached = Lib.isEntryCached(e)
    return {
        text = text,
        mandatory = e.formats .. (cached and " ✓" or ""),
        row_kind = "entry",
        row_id = "e:" .. e.key,
        entry_key = e.key,
    }
end

local function collectionRow(k)
    return {
        text = Lib.collectionName(k) .. "/",
        mandatory = tostring(Lib.collectionCount(k)),
        row_kind = "collection",
        row_id = "c:" .. k,
        collection_key = k,
    }
end

local function virtualRow(id, text, count)
    return {
        text = text,
        mandatory = count and tostring(count) or nil,
        row_kind = "virtual",
        row_id = "v:" .. id,
        view_type = id,
        bold = true,
    }
end

function ZoteroBrowser:buildRows(view)
    local rows = {}
    if view.type == "root" then
        local recent = Lib.recent()
        if #recent > 0 then table.insert(rows, virtualRow("recent", _("Recently opened"), #recent)) end
        local downloaded = Lib.downloaded()
        if #downloaded > 0 then table.insert(rows, virtualRow("downloaded", _("Downloaded"), #downloaded)) end
        table.insert(rows, virtualRow("all", _("All items"), #Lib.get().visible))
        for _i, k in ipairs(Lib.subcollections("")) do table.insert(rows, collectionRow(k)) end
        local unfiled = Lib.get().unfiled
        if #unfiled > 0 then table.insert(rows, virtualRow("unfiled", _("Unfiled items"), #unfiled)) end
        table.insert(rows, {
            text = T(_("Sort by: %1"), SORT_LABELS[Lib.getSort()] or Lib.getSort()),
            row_kind = "sort", row_id = "x:sort", dim = true,
        })
        table.insert(rows, {
            text = _("Sync library"),
            mandatory = lastSyncText(),
            row_kind = "sync", row_id = "x:sync", dim = true,
        })
        table.insert(rows, {
            text = _("Zotero settings"),
            row_kind = "settings", row_id = "x:settings", dim = true,
        })
        return rows
    end

    local entries
    if view.type == "collection" then
        for _i, k in ipairs(Lib.subcollections(view.key)) do table.insert(rows, collectionRow(k)) end
        entries = Lib.collectionEntries(view.key)
    elseif view.type == "all" then
        entries = Lib.all()
    elseif view.type == "recent" then
        entries = Lib.recent()
    elseif view.type == "downloaded" then
        entries = Lib.downloaded()
    elseif view.type == "unfiled" then
        entries = Lib.unfiled()
    elseif view.type == "search" then
        entries = Lib.search(view.query or "")
    end
    for _i, e in ipairs(entries or {}) do table.insert(rows, entryRow(e)) end

    if #rows == 0 then
        table.insert(rows, {
            text = view.type == "search" and _("No results") or _("No items"),
            row_kind = "label", dim = true,
        })
    end
    return rows
end

function ZoteroBrowser:render(itemmatch)
    local view = self:currentView()
    local rows = self:buildRows(view)
    local title = view.title or "Zotero"
    if view.type == "search" then
        local n = (#rows == 1 and rows[1].row_kind == "label") and 0 or #rows
        title = T(_("Search: %1 (%2)"), view.query, n)
    end
    self:switchItemTable(title, rows, nil, itemmatch)
end

-- Search (magnifying glass in the title bar)
function ZoteroBrowser:onLeftButtonTap()
    local dialog
    dialog = InputDialog:new{
        title = _("Search Zotero"),
        input = "",
        input_hint = _("title, author, year, tag, series…"),
        description = _("Every word must match. Hidden collections are left out."),
        buttons = {{
            {
                text = _("Cancel"),
                id = "close",
                callback = function() UIManager:close(dialog) end,
            },
            {
                text = _("Search"),
                is_enter_default = true,
                callback = function()
                    local query = dialog:getInputText()
                    UIManager:close(dialog)
                    if query == nil or query:match("^%s*$") then return end
                    -- a new search replaces an old one instead of stacking
                    if self:currentView().type == "search" then table.remove(self.stack) end
                    self:push({ type = "search", query = query, title = query })
                end,
            },
        }},
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function ZoteroBrowser:onMenuSelect(item)
    local kind = item.row_kind
    if kind == "collection" then
        self:push({ type = "collection", key = item.collection_key,
            title = Lib.collectionName(item.collection_key), from_key = item.row_id })
    elseif kind == "virtual" then
        self:push({ type = item.view_type, title = item.text, from_key = item.row_id })
    elseif kind == "entry" then
        self:openEntry(item.entry_key)
    elseif kind == "sync" then
        self.plugin:onZoteroSyncAction()
    elseif kind == "sort" then
        self:showSortDialog()
    elseif kind == "settings" then
        self.plugin:showQuickSettings()
    end
    return true
end

function ZoteroBrowser:onMenuHold(item)
    if item.row_kind == "entry" then
        self:showEntryDetails(item.entry_key)
    elseif item.row_kind == "collection" then
        self:showCollectionActions(item.collection_key)
    end
    return true
end

function ZoteroBrowser:showSortDialog()
    local dialog
    local buttons = {}
    for _i, s in ipairs(Lib.SORTS) do
        table.insert(buttons, {{
            text = (Lib.getSort() == s and "✓ " or "") .. SORT_LABELS[s],
            callback = function()
                UIManager:close(dialog)
                Lib.setSort(s)
                self:render({ row_id = "x:sort" })
            end,
        }})
    end
    dialog = ButtonDialog:new{ title = _("Sort items by"), buttons = buttons }
    UIManager:show(dialog)
end

function ZoteroBrowser:openEntry(key)
    local e = Lib.entry(key)
    if not e then return end
    if #e.attachments == 1 then
        self:openAttachment(e, e.attachments[1])
        return
    end
    local dialog
    local buttons = {}
    for _i, a in ipairs(e.attachments) do
        local cached = ZoteroAPI.isCached(a.key)
        table.insert(buttons, {{
            text = a.format .. ": " .. a.title .. (cached and " ✓" or ""),
            callback = function()
                UIManager:close(dialog)
                self:openAttachment(e, a)
            end,
        }})
    end
    dialog = ButtonDialog:new{ title = e.title, buttons = buttons }
    UIManager:show(dialog)
end

-- Download if needed, then fn(path) on success.
function ZoteroBrowser:fetch(att, fn)
    local function go()
        local msg = InfoMessage:new{ text = _("Downloading…"), icon = "notice-info" }
        UIManager:show(msg)
        UIManager:forceRePaint()
        UIManager:scheduleIn(0.05, function()
            local path, err = ZoteroAPI.downloadAndGetPath(att.key)
            UIManager:close(msg)
            if err then
                notify(_("Could not open file. ") .. tostring(err), "notice-warning", 5)
            else
                fn(path)
            end
        end)
    end
    if ZoteroAPI.isCached(att.key) then go() else whenOnline(go) end
end

function ZoteroBrowser:openAttachment(e, att)
    self:fetch(att, function(path)
        pcall(applyDefaultReflow, path)
        Lib.addRecent(e.key)
        local ReaderUI = require("apps/reader/readerui")
        self.close_callback()
        ReaderUI:showReader(path)
    end)
end

function ZoteroBrowser:showEntryDetails(key)
    local e = Lib.entry(key)
    if not e then return end
    local lines = { e.title }
    if #e.creators > 0 then table.insert(lines, table.concat(e.creators, "; ")) end
    local pub = {}
    if e.publisher ~= "" then table.insert(pub, e.publisher) end
    if e.year ~= "" then table.insert(pub, e.year) end
    if #pub > 0 then table.insert(lines, table.concat(pub, ", ")) end
    if e.series ~= "" then table.insert(lines, _("Series: ") .. e.series) end
    if #e.collection_names > 0 then
        table.insert(lines, _("In: ") .. table.concat(e.collection_names, ", "))
    end
    if #e.tags > 0 then table.insert(lines, _("Tags: ") .. table.concat(e.tags, ", ")) end

    local dialog
    local buttons = {}
    for _i, a in ipairs(e.attachments) do
        local cached = ZoteroAPI.isCached(a.key)
        local label = #e.attachments > 1 and (a.format .. ": " .. a.title) or a.format
        local row = {{
            text = _("Open ") .. label,
            callback = function()
                UIManager:close(dialog)
                self:openAttachment(e, a)
            end,
        }}
        if cached and a.format == "PDF" then
            local _d, path = ZoteroAPI.getDirAndPath(a.key)
            local cur = path and getBookReflow(path)
            local on = (cur == 1) or (cur == nil and reflowEnabledByDefault())
            table.insert(buttons, {{
                text = on and _("Reflow: on (tap to turn off)") or _("Reflow: off (tap to turn on)"),
                callback = function()
                    UIManager:close(dialog)
                    setBookReflow(path, not on)
                    notify(on and _("Reflow off for this book.") or _("Reflow on for this book."))
                end,
            }})
        end
        if cached then
            table.insert(row, {
                text = _("Remove download"),
                callback = function()
                    UIManager:close(dialog)
                    ZoteroAPI.removeLocalCopy(a.key)
                    notify(_("Removed. Your highlights are kept and come back if you download it again."))
                    self:render({ row_id = "e:" .. e.key })
                end,
            })
        else
            table.insert(row, {
                text = _("Download"),
                callback = function()
                    UIManager:close(dialog)
                    self:fetch(a, function()
                        notify(_("Downloaded for offline reading."), "check")
                        self:render({ row_id = "e:" .. e.key })
                    end)
                end,
            })
        end
        table.insert(buttons, row)
    end
    table.insert(buttons, {{ text = _("Close"), callback = function() UIManager:close(dialog) end }})
    dialog = ButtonDialog:new{ title = table.concat(lines, "\n"), buttons = buttons }
    UIManager:show(dialog)
end

function ZoteroBrowser:showCollectionActions(k)
    local name = Lib.collectionName(k)
    local entries = Lib.collectionEntriesDeep(k)
    local dialog
    dialog = ButtonDialog:new{
        title = name,
        buttons = {
            {{
                text = T(_("Download all for offline (%1 items)"), #entries),
                callback = function()
                    UIManager:close(dialog)
                    self:downloadMany(entries)
                end,
            }},
            {{
                text = _("Hide this collection"),
                callback = function()
                    UIManager:close(dialog)
                    Lib.toggleHiddenName(name)
                    notify(T(_("%1 is hidden. Undo in Zotero > Settings > Hidden collections."), name))
                    self:render()
                end,
            }},
            {{ text = _("Close"), callback = function() UIManager:close(dialog) end }},
        },
    }
    UIManager:show(dialog)
end

-- Download every attachment of the given entries, one at a time, so the
-- screen keeps updating.
function ZoteroBrowser:downloadMany(entries)
    local queue = {}
    for _i, e in ipairs(entries) do
        for _j, a in ipairs(e.attachments) do
            if not ZoteroAPI.isCached(a.key) then table.insert(queue, a) end
        end
    end
    if #queue == 0 then
        notify(_("Everything here is already downloaded."), "check")
        return
    end
    whenOnline(function()
        local done, failed, msg = 0, 0, nil
        local step
        step = function()
            if msg then UIManager:close(msg) end
            if done + failed >= #queue then
                notify(T(_("Downloaded %1 files. %2 failed."), done, failed),
                    failed > 0 and "notice-warning" or "check", 5)
                self:render()
                return
            end
            msg = InfoMessage:new{
                text = T(_("Downloading %1 of %2…"), done + failed + 1, #queue),
                icon = "notice-info",
            }
            UIManager:show(msg)
            UIManager:forceRePaint()
            UIManager:scheduleIn(0.05, function()
                local _path, err = ZoteroAPI.downloadAndGetPath(queue[done + failed + 1].key)
                if err then failed = failed + 1 else done = done + 1 end
                step()
            end)
        end
        step()
    end)
end

-------------------------------------------------------------------------------
-- Plugin
-------------------------------------------------------------------------------

local Plugin = WidgetContainer:extend{
    name = "zotero",
    is_doc_only = false,
}

function Plugin:onDispatcherRegisterActions()
    Dispatcher:registerAction("zotero_open_action", {
        category = "none",
        event = "ZoteroOpenAction",
        title = _("Zotero Open"),
        general = true,
    })
    Dispatcher:registerAction("zotero_sync_action", {
        category = "none",
        event = "ZoteroSyncAction",
        title = _("Zotero Sync"),
        general = true,
    })
end

function Plugin:init()
    self.initialized = false
    self:onDispatcherRegisterActions()
    self.ui.menu:registerToMainMenu(self)
    local ok = xpcall(self.initAPIAndBrowser, self.initError, self)
    self.initialized = ok and true or false
end

function Plugin:initError(e)
    print("Could not initialize Zotero: " .. tostring(e))
end

function Plugin:checkInitialized()
    if not self.initialized or self.browser == nil then
        notify(_("Zotero could not start. Check the plugin's settings."), "notice-warning")
        return false
    end
    return true
end

function Plugin:initAPIAndBrowser()
    self.zotero_dir_path = DataStorage:getDataDir() .. "/zotero"
    lfs.mkdir(self.zotero_dir_path)
    ZoteroAPI.init(self.zotero_dir_path)
    self.browser = ZoteroBrowser:new{
        plugin = self,
        close_callback = function()
            UIManager:close(self.zotero_dialog)
        end,
        items_per_page = self:getItemsPerPage(),
    }
    self.zotero_dialog = FrameContainer:new{
        padding = 0,
        bordersize = 0,
        background = Blitbuffer.COLOR_WHITE,
        self.browser,
    }
    self.browser.show_parent = self.zotero_dialog
end

function Plugin:addToMainMenu(menu_items)
    menu_items.zotero = {
        text = _("Zotero"),
        sorting_hint = "search",
        sub_item_table = {
            {
                text = _("Browse"),
                callback = function() self:onZoteroOpenAction() end,
            },
            {
                text = _("Synchronize"),
                callback = function() self:onZoteroSyncAction() end,
            },
            {
                text = _("Settings"),
                sub_item_table = {
                    {
                        text = _("Hidden collections"),
                        sub_item_table_func = function() return self:hiddenCollectionsMenu() end,
                    },
                    {
                        text = _("Show empty collections"),
                        checked_func = function() return Lib.getShowEmpty() end,
                        callback = function() Lib.toggleShowEmpty() end,
                    },
                    {
                        text = _("Reflow PDFs when first opened"),
                        help_text = _("Turns on KOReader's reflow (with two-column detection) the first time a Zotero PDF is opened. You can still turn it off for a single book in the reader or by long-pressing the item."),
                        checked_func = function() return reflowEnabledByDefault() end,
                        callback = function()
                            ZoteroAPI.getSettings():flipNilOrTrue("reflow_pdfs")
                            ZoteroAPI.getSettings():flush()
                        end,
                    },
                    {
                        text = _("Sync when opened (if already online)"),
                        checked_func = function()
                            return ZoteroAPI.getSettings():nilOrTrue("auto_sync")
                        end,
                        callback = function()
                            ZoteroAPI.getSettings():flipNilOrTrue("auto_sync")
                            ZoteroAPI.getSettings():flush()
                        end,
                        separator = true,
                    },
                    {
                        text = _("Configure Zotero account"),
                        callback = function() self:setAccount() end,
                    },
                    {
                        text = _("Enable WebDAV storage"),
                        checked_func = function() return ZoteroAPI.getWebDAVEnabled() end,
                        callback = function() ZoteroAPI.toggleWebDAVEnabled() end,
                    },
                    {
                        text = _("Configure WebDAV account"),
                        callback = function() self:setWebdavAccount() end,
                    },
                    {
                        text = _("Check WebDAV connection"),
                        callback = function()
                            whenOnline(function()
                                local result = ZoteroAPI.checkWebDAV()
                                if result == nil then
                                    notify(_("Success, WebDAV works!"), "check")
                                else
                                    notify(_("WebDAV could not connect: ") .. result, "notice-warning", 5)
                                end
                            end)
                        end,
                    },
                    {
                        text = _("Items per page"),
                        callback = function() self:setItemsPerPage() end,
                    },
                },
            },
            {
                text = _("Maintenance"),
                sub_item_table = {
                    {
                        text = _("Resync entire library"),
                        callback = function()
                            UIManager:show(ConfirmBox:new{
                                text = _("Download the whole library list again? Downloaded files are kept."),
                                ok_text = _("Resync"),
                                ok_callback = function()
                                    ZoteroAPI.resetSyncState()
                                    Lib.invalidate()
                                    self:onZoteroSyncAction()
                                end,
                            })
                        end,
                    },
                },
            },
        },
    }
end

-- The same account and WebDAV settings as the main menu, reachable from the tab.
function Plugin:showQuickSettings()
    local dialog
    local function item(text, fn)
        return {{ text = text, callback = function() UIManager:close(dialog); fn() end }}
    end
    dialog = ButtonDialog:new{
        title = _("Zotero settings") .. "\n" .. _("More in the top menu: magnifying glass tab > Zotero"),
        buttons = {
            item(_("Configure WebDAV account"), function() self:setWebdavAccount() end),
            item(_("Check WebDAV connection"), function()
                whenOnline(function()
                    local result = ZoteroAPI.checkWebDAV()
                    if result == nil then
                        notify(_("Success, WebDAV works!"), "check")
                    else
                        notify(_("WebDAV could not connect: ") .. result, "notice-warning", 5)
                    end
                end)
            end),
            item(_("Configure Zotero account"), function() self:setAccount() end),
            item((ZoteroAPI.getWebDAVEnabled() and "✓ " or "") .. _("Use WebDAV storage"), function()
                ZoteroAPI.toggleWebDAVEnabled(); ZoteroAPI.saveModifiedItems()
            end),
            item((ZoteroAPI.getSettings():nilOrTrue("reflow_pdfs") and "✓ " or "") .. _("Reflow PDFs when first opened"), function()
                ZoteroAPI.getSettings():flipNilOrTrue("reflow_pdfs"); ZoteroAPI.getSettings():flush()
            end),
            item(_("Items per page"), function() self:setItemsPerPage() end),
            {{ text = _("Close"), callback = function() UIManager:close(dialog) end }},
        },
    }
    UIManager:show(dialog)
end

function Plugin:hiddenCollectionsMenu()
    local items = {}
    for _i, name in ipairs(Lib.allTopLevelNames()) do
        table.insert(items, {
            text = name,
            checked_func = function() return Lib.isHiddenName(name) end,
            callback = function() Lib.toggleHiddenName(name) end,
        })
    end
    if #items == 0 then
        table.insert(items, { text = _("Sync first to see your collections"), enabled = false })
    end
    return items
end

function Plugin:setAccount()
    local dialog
    dialog = MultiInputDialog:new{
        title = _("Zotero account"),
        fields = {
            { text = ZoteroAPI.getUserID(), hint = _("User ID (integer)") },
            { text = ZoteroAPI.getAPIKey(), hint = _("API Key") },
        },
        buttons = {{
            {
                text = _("Cancel"),
                id = "close",
                callback = function() UIManager:close(dialog) end,
            },
            {
                text = _("Update"),
                callback = function()
                    local fields = dialog:getFields()
                    if not string.match(fields[1], "^%s*[0-9]+%s*$") then
                        notify(_("The User ID must be an integer number."), "notice-warning")
                        return
                    end
                    ZoteroAPI.setUserID((fields[1]:gsub("%s", "")))
                    ZoteroAPI.setAPIKey((fields[2]:gsub("%s", "")))
                    ZoteroAPI.saveModifiedItems()
                    UIManager:close(dialog)
                end,
            },
        }},
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function Plugin:setWebdavAccount()
    local dialog
    dialog = MultiInputDialog:new{
        title = _("WebDAV credentials"),
        fields = {
            { text = ZoteroAPI.getWebDAVUrl(), hint = _("URL") },
            { text = ZoteroAPI.getWebDAVUser(), hint = _("Username") },
            { text = ZoteroAPI.getWebDAVPassword(), hint = _("Password"), text_type = "password" },
        },
        buttons = {{
            {
                text = _("Cancel"),
                id = "close",
                callback = function() UIManager:close(dialog) end,
            },
            {
                text = _("Update"),
                callback = function()
                    local fields = dialog:getFields()
                    ZoteroAPI.setWebDAVUrl(fields[1])
                    ZoteroAPI.setWebDAVUser(fields[2])
                    ZoteroAPI.setWebDAVPassword(fields[3])
                    ZoteroAPI.saveModifiedItems()
                    UIManager:close(dialog)
                end,
            },
        }},
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function Plugin:setItemsPerPage()
    UIManager:show(SpinWidget:new{
        title_text = _("Items per page"),
        value = self:getItemsPerPage(),
        value_min = 4,
        value_max = 30,
        callback = function(d)
            ZoteroAPI.getSettings():saveSetting("items_per_page", d.value)
            ZoteroAPI.getSettings():flush()
            if self.browser then self.browser.items_per_page = d.value end
        end,
    })
end

function Plugin:getItemsPerPage()
    return ZoteroAPI.getSettings():readSetting("items_per_page", DEFAULT_LINES_PER_PAGE)
end

function Plugin:onZoteroOpenAction()
    if not self:checkInitialized() then return end

    local ok, err = pcall(function()
        self.browser.items_per_page = self:getItemsPerPage()
        self.browser:init()
        UIManager:show(self.zotero_dialog, "full", Geom:new{
            w = Screen:getWidth(),
            h = Screen:getHeight(),
        })
        self.browser:render()
    end)
    if not ok then
        -- a stale view (e.g. a collection deleted in Zotero) shouldn't lock the tab
        print("Zotero: open failed: " .. tostring(err))
        self.browser:resetToRoot()
        pcall(function() self.browser:render() end)
    end

    if ZoteroAPI.getSettings():nilOrTrue("auto_sync") and isOnline() then
        local last = ZoteroAPI.getLastSyncTime() or 0
        if os.time() - last > AUTO_SYNC_AFTER then
            self:sync(true)
        end
    end
end

function Plugin:onZoteroSyncAction()
    if not self:checkInitialized() then return end
    whenOnline(function() self:sync(false) end)
end

-- quiet = true for the automatic sync on open: no "up to date" popup.
function Plugin:sync(quiet)
    local msg = InfoMessage:new{
        text = _("Syncing Zotero library…"),
        icon = "notice-info",
    }
    UIManager:show(msg)
    UIManager:forceRePaint()
    UIManager:scheduleIn(0.1, function()
        local e = ZoteroAPI.syncAllItems()
        UIManager:close(msg)
        Lib.invalidate()
        if e == nil then
            if not quiet then notify(_("Zotero library is up to date."), "check") end
        else
            notify(tostring(e), "notice-warning", 5)
        end
        if self.browser and self.browser.item_table then
            local ok = pcall(function() self.browser:render() end)
            if not ok then
                self.browser:resetToRoot()
                pcall(function() self.browser:render() end)
            end
        end
    end)
end

return Plugin
