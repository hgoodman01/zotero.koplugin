-- zoterolibrary.lua
-- Builds an in-memory index of the synced Zotero library for browsing:
-- readable entries (items with a PDF/EPUB attachment), the collection tree,
-- hidden collections, search and sorting. Pure Lua; all storage goes through
-- zoteroapi.lua.

local API = require("zoteroapi")

local Lib = {}

local READABLE = {
    ["application/pdf"] = "PDF",
    ["application/epub+zip"] = "EPUB",
}

-- Stored files (uploaded or saved from the web). Linked files live on the
-- Mac's disk and can't be fetched.
local LINK_OK = {
    imported_file = true,
    imported_url = true,
}

local SORTS = { "title", "author", "year", "added" }
Lib.SORTS = SORTS

local RECENT_MAX = 30

local function lower(s)
    return string.lower(s or "")
end

local function sortTitle(s)
    s = lower(s)
    s = s:gsub("^the%s+", ""):gsub("^an?%s+", "")
    -- natural order: "LW 2" before "LW 10"
    s = s:gsub("%d+", function(n) return string.format("%010d", tonumber(n) or 0) end)
    return s
end

local function creatorName(c)
    if c.name and c.name ~= "" then return c.name end
    local last, first = c.lastName or "", c.firstName or ""
    if first ~= "" and last ~= "" then return last .. ", " .. first end
    return last ~= "" and last or first
end

local function yearOf(data, meta)
    local s = (meta and meta.parsedDate) or data.date or ""
    return s:match("(%d%d%d%d)") or ""
end

function Lib.invalidate()
    Lib.idx = nil
end

local function settings()
    return API.getSettings()
end

function Lib.getHiddenNames()
    return settings():readSetting("hidden_collections", {})
end

function Lib.setHiddenNames(list)
    settings():saveSetting("hidden_collections", list)
    settings():flush()
    Lib.invalidate()
end

function Lib.toggleHiddenName(name)
    local list, found = {}, false
    for _, n in ipairs(Lib.getHiddenNames()) do
        if lower(n) == lower(name) then found = true else table.insert(list, n) end
    end
    if not found then table.insert(list, name) end
    Lib.setHiddenNames(list)
    return not found
end

function Lib.isHiddenName(name)
    for _, n in ipairs(Lib.getHiddenNames()) do
        if lower(n) == lower(name) then return true end
    end
    return false
end

function Lib.getSort()
    return settings():readSetting("sort_by", "title")
end

function Lib.setSort(s)
    settings():saveSetting("sort_by", s)
    settings():flush()
end

function Lib.getShowEmpty()
    return settings():isTrue("show_empty_collections")
end

function Lib.toggleShowEmpty()
    settings():toggle("show_empty_collections")
    settings():flush()
end

-- Build (or return) the index.
function Lib.get()
    if Lib.idx then return Lib.idx end

    local items = API.getItems() or {}
    local colls = API.getCollections() or {}

    local hidden_names = {}
    for _, n in ipairs(Lib.getHiddenNames()) do hidden_names[lower(n)] = true end

    -- collection tree
    local cname, cparent, children = {}, {}, { [""] = {} }
    for k, c in pairs(colls) do
        local d = c.data or {}
        cname[k] = d.name or k
        local p = d.parentCollection
        if p == false or p == nil or colls[p] == nil then p = "" end
        cparent[k] = p
        children[p] = children[p] or {}
        table.insert(children[p], k)
    end

    local hidden = {}
    local function isHidden(k, depth)
        if hidden[k] ~= nil then return hidden[k] end
        local h = hidden_names[lower(cname[k])] == true
        if not h and cparent[k] ~= "" and depth < 64 then
            h = isHidden(cparent[k], depth + 1)
        end
        hidden[k] = h
        return h
    end
    for k in pairs(colls) do isHidden(k, 0) end

    -- entries: one per parent item (or standalone attachment) with >=1 readable file
    local entries = {}
    for k, it in pairs(items) do
        local d = it.data
        if d and d.itemType == "attachment" and READABLE[d.contentType] and LINK_OK[d.linkMode] then
            local ekey, edata, emeta
            local pkey = d.parentItem
            if pkey then
                local parent = items[pkey]
                if parent and parent.data then
                    ekey, edata, emeta = pkey, parent.data, parent.meta or {}
                end
            else
                ekey, edata, emeta = k, d, it.meta or {}
            end

            if ekey then
                local e = entries[ekey]
                if not e then
                    local creators = {}
                    for _, c in ipairs(edata.creators or {}) do
                        local n = creatorName(c)
                        if n ~= "" then table.insert(creators, n) end
                    end
                    local tags = {}
                    for _, t in ipairs(edata.tags or {}) do
                        if t.tag then table.insert(tags, t.tag) end
                    end
                    local first = (edata.creators or {})[1]
                    e = {
                        key = ekey,
                        title = (edata.title and edata.title ~= "") and edata.title or (d.filename or ekey),
                        creators = creators,
                        author_short = emeta.creatorSummary
                            or (first and (first.lastName or first.name)) or "",
                        year = yearOf(edata, emeta),
                        added = edata.dateAdded or "",
                        publisher = edata.publisher or edata.publicationTitle or "",
                        item_type = edata.itemType or "",
                        collections = edata.collections or {},
                        tags = tags,
                        attachments = {},
                        doi = edata.DOI or "",
                        isbn = edata.ISBN or "",
                        series = edata.series or "",
                    }
                    entries[ekey] = e
                end
                table.insert(e.attachments, {
                    key = k,
                    format = READABLE[d.contentType],
                    filename = d.filename or d.title or k,
                    title = d.title or d.filename or k,
                })
            end
        end
    end

    -- visibility, per-collection lists, search text
    local by_coll, unfiled, visible = {}, {}, {}
    for key, e in pairs(entries) do
        local any_known, any_visible = false, false
        local coll_names = {}
        for _, ck in ipairs(e.collections) do
            if colls[ck] then
                any_known = true
                if not hidden[ck] then
                    any_visible = true
                    by_coll[ck] = by_coll[ck] or {}
                    table.insert(by_coll[ck], e)
                    table.insert(coll_names, cname[ck])
                end
            end
        end
        -- Hidden only when every collection the item is in is hidden.
        e.visible = (not any_known) or any_visible
        e.collection_names = coll_names
        if e.visible then
            table.insert(visible, e)
            if not any_known then table.insert(unfiled, e) end
            local formats, seen = {}, {}
            for _, a in ipairs(e.attachments) do
                if not seen[a.format] then seen[a.format] = true; table.insert(formats, a.format) end
            end
            table.sort(formats)
            e.formats = table.concat(formats, "/")
            e.blob = lower(table.concat({
                e.title, table.concat(e.creators, " "), e.year, table.concat(e.tags, " "),
                e.publisher, e.doi, e.isbn, e.series, table.concat(coll_names, " "),
            }, " "))
        end
    end

    -- recursive unique counts
    local counts = {}
    local function subtree(k, acc, depth)
        for _, e in ipairs(by_coll[k] or {}) do acc[e.key] = true end
        if depth < 64 then
            for _, ch in ipairs(children[k] or {}) do
                if not hidden[ch] then subtree(ch, acc, depth + 1) end
            end
        end
        return acc
    end
    for k in pairs(colls) do
        if not hidden[k] then
            local n = 0
            for _ in pairs(subtree(k, {}, 0)) do n = n + 1 end
            counts[k] = n
        end
    end

    Lib.idx = {
        entries = entries,
        visible = visible,
        unfiled = unfiled,
        by_coll = by_coll,
        children = children,
        cname = cname,
        hidden = hidden,
        counts = counts,
    }
    return Lib.idx
end

local sort_cache = setmetatable({}, { __mode = "k" })
local function key(e)
    local k = sort_cache[e]
    if not k then k = sortTitle(e.title); sort_cache[e] = k end
    return k
end

function Lib.sortEntries(list, how)
    how = how or Lib.getSort()
    local cmp
    if how == "author" then
        cmp = function(a, b)
            local x, y = lower(a.creators[1] or a.author_short), lower(b.creators[1] or b.author_short)
            if x ~= y then
                if x == "" then return false end -- no author: sort to the end
                if y == "" then return true end
                return x < y
            end
            return key(a) < key(b)
        end
    elseif how == "year" then
        cmp = function(a, b)
            if a.year ~= b.year then return a.year > b.year end
            return key(a) < key(b)
        end
    elseif how == "added" then
        cmp = function(a, b)
            if a.added ~= b.added then return a.added > b.added end
            return key(a) < key(b)
        end
    else
        cmp = function(a, b) return key(a) < key(b) end
    end
    table.sort(list, cmp)
    return list
end

-- Visible subcollections of k ("" for top level), sorted by name.
function Lib.subcollections(k)
    local idx = Lib.get()
    local out = {}
    local show_empty = Lib.getShowEmpty()
    for _, ch in ipairs(idx.children[k or ""] or {}) do
        if not idx.hidden[ch] and (show_empty or (idx.counts[ch] or 0) > 0) then
            table.insert(out, ch)
        end
    end
    table.sort(out, function(a, b) return lower(idx.cname[a]) < lower(idx.cname[b]) end)
    return out
end

function Lib.collectionEntries(k)
    local list = {}
    for _, e in ipairs(Lib.get().by_coll[k] or {}) do table.insert(list, e) end
    return Lib.sortEntries(list)
end

-- All visible entries in a collection and its visible subcollections.
function Lib.collectionEntriesDeep(k)
    local idx, seen, list = Lib.get(), {}, {}
    local function walk(c, depth)
        for _, e in ipairs(idx.by_coll[c] or {}) do
            if not seen[e.key] then seen[e.key] = true; table.insert(list, e) end
        end
        if depth < 64 then
            for _, ch in ipairs(idx.children[c] or {}) do
                if not idx.hidden[ch] then walk(ch, depth + 1) end
            end
        end
    end
    walk(k, 0)
    return Lib.sortEntries(list)
end

function Lib.all()
    local list = {}
    for _, e in ipairs(Lib.get().visible) do table.insert(list, e) end
    return Lib.sortEntries(list)
end

function Lib.unfiled()
    local list = {}
    for _, e in ipairs(Lib.get().unfiled) do table.insert(list, e) end
    return Lib.sortEntries(list)
end

-- Every word of the query must appear somewhere in title, creators, year,
-- tags, publisher, DOI, ISBN, series or collection names. Plain matching,
-- so characters like ( or + are safe.
function Lib.search(query)
    local words = {}
    for w in lower(query):gmatch("%S+") do table.insert(words, w) end
    local list = {}
    for _, e in ipairs(Lib.get().visible) do
        local ok = true
        for _, w in ipairs(words) do
            if not e.blob:find(w, 1, true) then ok = false; break end
        end
        if ok then table.insert(list, e) end
    end
    return Lib.sortEntries(list)
end

function Lib.isEntryCached(e)
    for _, a in ipairs(e.attachments) do
        if API.isCached(a.key) then return true end
    end
    return false
end

function Lib.downloaded()
    local list = {}
    for _, e in ipairs(Lib.get().visible) do
        if Lib.isEntryCached(e) then table.insert(list, e) end
    end
    return Lib.sortEntries(list)
end

function Lib.getRecentKeys()
    return settings():readSetting("recent_items", {})
end

function Lib.addRecent(key)
    local list = { key }
    for _, k in ipairs(Lib.getRecentKeys()) do
        if k ~= key and #list < RECENT_MAX then table.insert(list, k) end
    end
    settings():saveSetting("recent_items", list)
    settings():flush()
end

function Lib.recent()
    local idx, list = Lib.get(), {}
    for _, k in ipairs(Lib.getRecentKeys()) do
        local e = idx.entries[k]
        if e and e.visible then table.insert(list, e) end
    end
    return list -- newest first, not re-sorted
end

function Lib.entry(key)
    return Lib.get().entries[key]
end

function Lib.collectionName(k)
    return Lib.get().cname[k] or k
end

function Lib.collectionCount(k)
    return Lib.get().counts[k] or 0
end

-- Top-level collection names (for the hidden-collections setting), sorted.
function Lib.allTopLevelNames()
    local idx, out = Lib.get(), {}
    for _, k in ipairs(idx.children[""] or {}) do table.insert(out, idx.cname[k]) end
    table.sort(out, function(a, b) return lower(a) < lower(b) end)
    return out
end

return Lib
