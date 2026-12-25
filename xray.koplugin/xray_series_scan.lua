--[[
    xray_series_scan.lua
    Background multi-book series scan. Opens other EPUBs through a second
    DocumentRegistry instance so the reader can stay in the current book.
    Results go to each book's sidecar cache and the series character graph.
]]

local UIManager = require("ui/uimanager")
local InfoMessage = require("ui/widget/infomessage")
local ButtonDialog = require("ui/widget/buttondialog")
local logger = require("logger")
local DataStorage = require("datastorage")

local plugin_path = ((...) or ""):match("(.-)[^%.]+$") or ""
local SeriesManager = require(plugin_path .. "xray_seriesmanager")
local SeriesGraph = require(plugin_path .. "xray_series_graph")
local Gedcom = require(plugin_path .. "xray_gedcom")
local utils = require(plugin_path .. "xray_utils")

local M = {}

local POLL_INTERVAL = 2
local REQUEST_TIMEOUT = 300
local PACING_SECONDS = 3
local MIN_CHAPTER_CHARS = 100
local MAX_CHAPTER_CHARS = 50000

local function t(self, key, fallback)
    if self.loc and self.loc.t then
        local val = self.loc:t(key)
        if val and val ~= "" and val ~= key then return val end
    end
    return fallback
end

local function notify(text, timeout)
    UIManager:show(InfoMessage:new{ text = text, timeout = timeout or 4 })
end

local function discreet(text)
    local ok, Notification = pcall(require, "ui/widget/notification")
    if ok and Notification then
        UIManager:show(Notification:new{ text = text, timeout = 2 })
    end
end

local function trim(s)
    if type(s) ~= "string" then return "" end
    return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function norm_title(s)
    s = trim(s):lower()
    s = s:gsub("’", "'"):gsub("%s+", " ")
    return s
end

local ROMAN = {
    i = 1, ii = 2, iii = 3, iv = 4, v = 5, vi = 6, vii = 7, viii = 8, ix = 9, x = 10,
    xi = 11, xii = 12, xiii = 13, xiv = 14, xv = 15, xvi = 16, xvii = 17, xviii = 18,
    xix = 19, xx = 20, xxi = 21, xxii = 22, xxiii = 23, xxiv = 24, xxv = 25,
}

local function roman_prefix(title)
    local token = trim(title):match("^([IVXLCDMivxlcdm]+)%f[%A]")
    if not token then return nil end
    return ROMAN[token:lower()]
end

local function is_part_header(title)
    local lower = norm_title(title)
    return lower:find("partie", 1, true) ~= nil
        or lower:match("^part%s+") ~= nil
        or lower:match("^book%s+") ~= nil
end

local function is_back_matter(title)
    local lower = norm_title(title)
    if lower:find("répertoire", 1, true) or lower:find("repertoire", 1, true) then return true end
    if lower:find("académie", 1, true) or lower:find("academie", 1, true) then return true end
    if lower:find("biograph", 1, true) then return true end
    return false
end

local function chapter_id(chapter)
    return tostring(chapter.title or ("Chapter " .. tostring(chapter.toc_index or 1)))
        .. "_" .. tostring(chapter.page or chapter.toc_index or 0)
end

local function same_book_path(a, b)
    if not a or not b then return false end
    if a == b then return true end
    local function canon(path)
        path = tostring(path):gsub("\\", "/")
        path = path:gsub("^/sdcard/", "/storage/emulated/0/")
        return path
    end
    return canon(a) == canon(b)
end

function M:getSeriesScanJobPath(slug)
    if not slug or slug == "" then return nil end
    return DataStorage:getSettingsDir() .. "/xray/series/" .. slug .. ".scan.lua"
end

function M:loadSeriesScanJob(slug)
    local path = self:getSeriesScanJobPath(slug)
    if not path then return nil end
    local f = io.open(path, "r")
    if not f then return nil end
    f:close()
    local ok, data = pcall(dofile, path)
    if ok and type(data) == "table" then return data end
    return nil
end

local function slim_job(job)
    local books = {}
    for i, book in ipairs(job.books or {}) do
        books[i] = {
            index = book.index,
            title = book.title,
            path = book.path,
            start_index = book.start_index,
        }
    end
    return {
        slug = job.slug,
        series_name = job.series_name,
        books = books,
        book_i = job.book_i,
        chapter_i = job.chapter_i,
        chapter_total = job.chapter_total,
        processed = job.processed,
        skipped = job.skipped,
        paused = job.paused,
        running = job.running,
        pause_reason = job.pause_reason,
        updated_at = os.time(),
    }
end

function M:saveSeriesScanJob(job)
    if type(job) ~= "table" or not job.slug then return false end
    local path = self:getSeriesScanJobPath(job.slug)
    if not path then return false end
    if SeriesManager.ensureDirectory then
        SeriesManager:ensureDirectory(path)
    end
    job = slim_job(job)
    local chunks = { "-- X-Ray series scan job\nreturn " }
    local function serialize(obj, indent, seen)
        seen = seen or {}
        local kind = type(obj)
        if kind == "table" then
            if seen[obj] then
                table.insert(chunks, "{}")
                return
            end
            seen[obj] = true
            table.insert(chunks, "{\n")
            local child = indent .. "  "
            for k, v in pairs(obj) do
                if type(v) ~= "function" and type(v) ~= "userdata" then
                    table.insert(chunks, child)
                    if type(k) == "number" then
                        table.insert(chunks, "[" .. tostring(k) .. "]")
                    elseif type(k) == "string" and k:match("^[%a_][%w_]*$") then
                        table.insert(chunks, k)
                    else
                        table.insert(chunks, "[" .. string.format("%q", tostring(k)) .. "]")
                    end
                    table.insert(chunks, " = ")
                    serialize(v, child, seen)
                    table.insert(chunks, ",\n")
                end
            end
            table.insert(chunks, indent .. "}")
        elseif kind == "string" then
            table.insert(chunks, string.format("%q", obj))
        elseif kind == "number" or kind == "boolean" then
            table.insert(chunks, tostring(obj))
        else
            table.insert(chunks, "nil")
        end
    end
    serialize(job, "")
    local tmp = path .. ".tmp"
    local f = io.open(tmp, "w")
    if not f then return false end
    f:write(table.concat(chunks))
    f:write("\n")
    f:close()
    os.remove(path)
    local ok = os.rename(tmp, path)
    return ok and true or false
end

function M:clearSeriesScanJob(slug)
    local path = self:getSeriesScanJobPath(slug)
    if path then pcall(os.remove, path) end
end

function M:isSeriesScanActive()
    local job = self._series_scan_job
    return job ~= nil and job.running == true and job.paused ~= true
end

function M:getSeriesScanProgressText()
    local job = self._series_scan_job or (self._series_scan_slug and self:loadSeriesScanJob(self._series_scan_slug))
    if not job then
        return t(self, "series_scan_menu", "Scan series books")
    end
    if job.paused then
        return t(self, "series_scan_paused_menu", "Series scan paused")
    end
    local book = job.books and job.books[job.book_i or 1]
    local ch = job.chapter_i or 0
    local total = job.chapter_total or 0
    local idx = book and book.index or "?"
    local fmt = t(self, "series_scan_progress", "Series scan: tome %s, chapter %s/%s")
    return fmt:format(tostring(idx), tostring(ch), tostring(total))
end

function M:gedcomCoverageForBook(graph, book_index)
    book_index = tonumber(book_index)
    if type(graph) ~= "table" or not book_index then return nil end
    local cov = graph.gedcom_coverage
    if type(cov) == "table" and tonumber(cov.book_index) == book_index then
        return tonumber(cov.through_chapter)
    end
    if book_index == 1 and type(graph.imported_gedcom) == "string" then
        return Gedcom.chapterFromPath(graph.imported_gedcom)
    end
    return nil
end

function M:buildSeriesScanChapters(toc, is_non_narrative)
    local chapters = {}
    local numbered = 0
    for i, entry in ipairs(toc or {}) do
        local title = entry.title or ""
        local skip = false
        if is_non_narrative and is_non_narrative(title) then skip = true end
        if is_part_header(title) or is_back_matter(title) then skip = true end
        if not skip then
            local roman = roman_prefix(title)
            if roman then numbered = numbered + 1 end
            table.insert(chapters, {
                title = title,
                page = entry.page,
                xpointer = entry.xpointer,
                toc_index = entry.toc_index or i,
                depth = entry.depth,
                numbered_index = roman and numbered or nil,
                scan_index = #chapters + 1,
            })
        end
    end
    for i, ch in ipairs(chapters) do
        ch.scan_index = i
        local nxt = chapters[i + 1]
        if nxt and nxt.page and ch.page then
            ch.end_page = math.max(ch.page, nxt.page - 1)
        end
    end
    return chapters
end

function M:fillSeriesScanChapterPages(chapters, cache)
    local pages = {}
    for _, ev in ipairs((cache and cache.timeline) or {}) do
        local title = ev and ev.chapter
        local page = ev and tonumber(ev.page)
        if type(title) == "string" and page and not title:find("^%[Book ") then
            local key = norm_title(title)
            if not pages[key] or page < pages[key] then
                pages[key] = page
            end
        end
    end
    for _, ch in ipairs(chapters or {}) do
        local page = tonumber(ch.page)
        if not page or page <= 0 then
            ch.page = pages[norm_title(ch.title or "")]
        end
    end
    for i, ch in ipairs(chapters or {}) do
        local nxt = chapters[i + 1]
        if nxt and nxt.page and ch.page then
            ch.end_page = math.max(ch.page, nxt.page - 1)
        end
    end
    return chapters
end

function M:isSeriesScanChapterComplete(chapter, cache, opts)
    if not chapter or type(cache) ~= "table" then return false end
    opts = opts or {}
    local title = chapter.title or ""
    local cid = chapter_id(chapter)
    local fetched = cache.chapters_fetched
    if type(fetched) == "table" then
        if fetched[cid] then return true end
        for key, val in pairs(fetched) do
            if val and type(key) == "string" then
                local key_title = key:match("^(.-)_%-?%d+$") or key
                if norm_title(key_title) == norm_title(title) then
                    return true
                end
            end
        end
    end

    -- After a GEDCOM import, later chapters stay pending unless this scan
    -- already marked them fetched. A full-book last_fetch_page must not skip them.
    local coverage = tonumber(opts.gedcom_coverage)
    if coverage and chapter.numbered_index then
        return chapter.numbered_index <= coverage
    end

    local last_page = tonumber(cache.last_fetch_page)
    local ch_page = tonumber(chapter.page)
    if last_page and ch_page and ch_page > 0 and ch_page <= last_page then
        return true
    end
    return false
end

function M:defaultSeriesScanStart(book, chapters, cache, graph)
    chapters = chapters or {}
    cache = cache or {}
    local coverage = self:gedcomCoverageForBook(graph, book and book.index)
    if coverage and coverage > 0 then
        for _, ch in ipairs(chapters) do
            if ch.numbered_index and ch.numbered_index > coverage then
                if not self:isSeriesScanChapterComplete(ch, cache, { gedcom_coverage = coverage }) then
                    return ch.scan_index
                end
            end
        end
        return (#chapters > 0) and (#chapters + 1) or 1
    end
    for _, ch in ipairs(chapters) do
        if not self:isSeriesScanChapterComplete(ch, cache) then
            return ch.scan_index
        end
    end
    return (#chapters > 0) and 1 or 1
end

function M:listSeriesScanBooks()
    if not self.series_manager then
        self.series_manager = SeriesManager:new()
    end
    local info = self.getCurrentSeriesInfo and self:getCurrentSeriesInfo() or nil
    local doc_file = self.ui and self.ui.document and self.ui.document.file
    local books, seen = {}, {}

    local function prefer(existing, candidate)
        if not existing then return candidate end
        local function score(b)
            local n = 0
            if b.path and self.cache_manager and self.cache_manager.loadCache then
                local ok, cache = pcall(function() return self.cache_manager:loadCache(b.path) end)
                if ok and cache then n = n + 2 end
            end
            if b.path and doc_file and b.path == doc_file then n = n + 1 end
            return n
        end
        if score(candidate) > score(existing) then return candidate end
        return existing
    end

    local function add(book)
        if not book or not book.path or book.path == "" then return end
        local idx = tonumber(book.index)
        if not idx then return end
        local item = {
            index = idx,
            title = book.title or ("Book " .. tostring(idx)),
            author = book.author,
            path = book.path,
            is_current = doc_file ~= nil and same_book_path(book.path, doc_file),
        }
        local key = tostring(idx)
        seen[key] = prefer(seen[key], item)
    end

    if doc_file then
        local scanned = self.series_manager:scanFolderForEpubs(doc_file)
        local slug = info and info.slug
        local series_name = info and info.name
        for _, meta in ipairs(scanned or {}) do
            local matches = false
            if slug and meta.series and SeriesManager:makeSlug(meta.series) == slug then
                matches = true
            elseif series_name and meta.series and SeriesManager:makeSlug(meta.series) == SeriesManager:makeSlug(series_name) then
                matches = true
            end
            if matches then
                add({
                    index = meta.series_index,
                    title = meta.title,
                    author = meta.author,
                    path = meta.path,
                })
            end
        end
    end

    if info and info.slug and self.series_manager.loadSeriesCache then
        local cache = self.series_manager:loadSeriesCache(info.slug)
        if cache and cache.books then
            for idx, b in pairs(cache.books) do
                local path = (cache.book_paths and cache.book_paths[tonumber(idx)]) or (b and b.path)
                if path then
                    add({
                        index = tonumber(idx),
                        title = b.title,
                        author = b.author,
                        path = path,
                    })
                end
            end
        end
    end

    if info and doc_file then
        add({
            index = info.index,
            title = (self.book_data and (self.book_data.book_title or self.book_data.title)) or info.name,
            path = doc_file,
        })
    end

    for _, item in pairs(seen) do
        table.insert(books, item)
    end
    table.sort(books, function(a, b) return (a.index or 0) < (b.index or 0) end)
    return books, info
end

function M:openSeriesScanDocument(path)
    if not path or path == "" then return nil, "missing path" end
    local current = self.ui and self.ui.document
    if current and same_book_path(current.file, path) then
        return { ui = self.ui, document = current, owned = false }
    end
    if self._series_scan_open_document then
        return self._series_scan_open_document(path)
    end
    local ok_reg, DocumentRegistry = pcall(require, "document/documentregistry")
    if not ok_reg or not DocumentRegistry or not DocumentRegistry.openDocument then
        return nil, "DocumentRegistry unavailable"
    end
    local ok, doc = pcall(function()
        return DocumentRegistry:openDocument(path)
    end)
    if not ok or not doc then
        return nil, tostring(doc or "open failed")
    end
    if doc.loadDocument then
        pcall(function() doc:loadDocument() end)
    end
    -- Do not render a second CRE document. These EPUBs are large, and a second
    -- layout pass can exhaust RAM while the current book is still open.
    return { ui = { document = doc }, document = doc, owned = true }
end

function M:extractSeriesScanChapterText(handle, chapter, next_chapter)
    if not handle or not handle.document or not chapter then return "" end
    local doc = handle.document
    local ChapterAnalyzer = require(plugin_path .. "xray_chapteranalyzer")
    local utf8_sub = ChapterAnalyzer.utf8_sub or function(s) return s end

    -- Background CRE instances have no reader rolling view. The shared chapter
    -- analyzer then treats them as PDF and calls getPageText(), which can crash.
    if handle.owned then
        if doc.getTextFromXPointers and chapter.xpointer then
            local end_xp = next_chapter and next_chapter.xpointer
            if not end_xp and doc.getEndXPointer then
                local ok_end, xp = pcall(function() return doc:getEndXPointer() end)
                if ok_end then end_xp = xp end
            end
            if end_xp then
                local ok, txt = pcall(function()
                    return doc:getTextFromXPointers(chapter.xpointer, end_xp)
                end)
                if ok and type(txt) == "string" and #txt > 0 then
                    if #txt > MAX_CHAPTER_CHARS then return utf8_sub(txt, 1, MAX_CHAPTER_CHARS) end
                    return txt
                end
            end
        end
        if doc.getTextFromXPointer and chapter.xpointer then
            local ok, txt = pcall(function() return doc:getTextFromXPointer(chapter.xpointer) end)
            if ok and type(txt) == "string" then
                if #txt > MAX_CHAPTER_CHARS then return utf8_sub(txt, 1, MAX_CHAPTER_CHARS) end
                return txt
            end
        end
        return ""
    end

    return ChapterAnalyzer:getSingleChapterText(handle.ui, chapter, next_chapter, nil, MAX_CHAPTER_CHARS) or ""
end

function M:closeSeriesScanDocument(handle)
    if not handle or not handle.owned or not handle.document then return end
    pcall(function()
        if handle.document.close then handle.document:close() end
    end)
    handle.document = nil
    collectgarbage("collect")
end

function M:loadSeriesScanCache(path)
    if not self.cache_manager then
        self.cache_manager = require(plugin_path .. "xray_cachemanager"):new()
    end
    local cache = path and self.cache_manager:loadCache(path) or nil
    if type(cache) ~= "table" then
        cache = {
            cache_version = "6.1",
            characters = {},
            locations = {},
            terms = {},
            timeline = {},
            historical_figures = {},
            chapters_fetched = {},
        }
    end
    cache.characters = cache.characters or {}
    cache.locations = cache.locations or {}
    cache.terms = cache.terms or {}
    cache.timeline = cache.timeline or {}
    cache.chapters_fetched = cache.chapters_fetched or {}
    return cache
end

function M:saveSeriesScanCache(path, cache)
    if not path or type(cache) ~= "table" then return false end
    if not self.cache_manager then
        self.cache_manager = require(plugin_path .. "xray_cachemanager"):new()
    end
    cache.cached_at = os.time()
    cache.cache_version = cache.cache_version or "6.1"
    return self.cache_manager:saveCache(path, cache)
end

local function snapshot_plugin_book(plugin)
    return {
        characters = plugin.characters,
        locations = plugin.locations,
        terms = plugin.terms,
        timeline = plugin.timeline,
        historical_figures = plugin.historical_figures,
        chapters_fetched = plugin.chapters_fetched,
        book_data = plugin.book_data,
        ui = plugin.ui,
    }
end

local function restore_plugin_book(plugin, snap)
    plugin.characters = snap.characters
    plugin.locations = snap.locations
    plugin.terms = snap.terms
    plugin.timeline = snap.timeline
    plugin.historical_figures = snap.historical_figures
    plugin.chapters_fetched = snap.chapters_fetched
    plugin.book_data = snap.book_data
    plugin.ui = snap.ui
end

function M:withSeriesScanBookState(book, cache, handle, fn)
    local current_file = self.ui and self.ui.document and self.ui.document.file
    local is_current = book and book.path and current_file and same_book_path(book.path, current_file)
    if is_current then
        return fn()
    end
    local snap = snapshot_plugin_book(self)
    self.characters = cache.characters
    self.locations = cache.locations
    self.terms = cache.terms
    self.timeline = cache.timeline
    self.historical_figures = cache.historical_figures or {}
    self.chapters_fetched = cache.chapters_fetched
    self.book_data = cache
    if handle and handle.ui then
        self.ui = handle.ui
    end
    local ok, a, b, c = pcall(fn)
    cache.characters = self.characters
    cache.locations = self.locations
    cache.terms = self.terms
    cache.timeline = self.timeline
    cache.historical_figures = self.historical_figures
    cache.chapters_fetched = self.chapters_fetched
    restore_plugin_book(self, snap)
    if not ok then error(a) end
    return a, b, c
end

function M:feedSeriesGraphFromScan(book, cache)
    local graph, ctx, store
    if self.loadOrCreateSeriesGraph then
        graph, ctx, store = self:loadOrCreateSeriesGraph()
    else
        store = SeriesGraph:new()
        local slug = (book and book.slug) or "series"
        graph = store:load(slug) or store:emptyGraph(slug, slug)
        ctx = { slug = slug, book_index = book and book.index }
    end
    local current_index = ctx and tonumber(ctx.book_index)
    local scan_index = book and tonumber(book.index)
    if scan_index and current_index and scan_index == current_index and self.syncSeriesGraphFromBook then
        self:syncSeriesGraphFromBook()
        return
    end
    store:feedFromBook(graph, { characters = cache.characters or {} }, {
        slug = ctx and ctx.slug,
        series_name = ctx and ctx.series_name,
        book_index = scan_index,
    })
    store:save(ctx.slug, graph)
    self._series_graph = graph
end

function M:pauseSeriesScan(reason)
    local job = self._series_scan_job
    if not job then return end
    job.paused = true
    job.running = false
    job.pause_reason = reason
    if job.timer then
        UIManager:unschedule(job.timer)
        job.timer = nil
    end
    if job.pid and self.ai_helper and self.ai_helper.cancelAsyncChild then
        self.ai_helper:cancelAsyncChild(job.pid)
        job.pid = nil
    end
    if job.result_file then
        pcall(os.remove, job.result_file)
        job.result_file = nil
    end
    self:saveSeriesScanJob(job)
    self:closeSeriesScanDocument(job.handle)
    job.handle = nil
    if self.log then
        self:log("XRayPlugin: Series scan paused" .. (reason and (": " .. tostring(reason)) or "."))
    end
end

function M:cancelSeriesScan()
    local job = self._series_scan_job
    self:pauseSeriesScan("cancelled")
    if job and job.slug then
        self:clearSeriesScanJob(job.slug)
    end
    self._series_scan_job = nil
end

function M:_seriesScanBusy()
    if self.is_sequential_scan_active then return true end
    if self._graph_analyze_job then return true end
    if self.bg_fetch_active then return true end
    return false
end

function M:_seriesScanNextChapter(job)
    local book = job.books[job.book_i]
    if not book then return nil end
    local chapters = book.chapters or {}
    while job.chapter_i <= #chapters do
        local ch = chapters[job.chapter_i]
        if job.chapter_i >= (book.start_index or 1) then
            if not self:isSeriesScanChapterComplete(ch, book.cache, { gedcom_coverage = book.gedcom_coverage }) then
                return ch
            end
        end
        job.chapter_i = job.chapter_i + 1
        job.skipped = (job.skipped or 0) + 1
    end
    return nil
end

function M:_seriesScanFinishBook(job)
    local book = job.books[job.book_i]
    if book then
        if book.cache and book.path then
            self:saveSeriesScanCache(book.path, book.cache)
            self:feedSeriesGraphFromScan(book, book.cache)
        end
        book.cache = nil
        book.chapters = nil
    end
    self:closeSeriesScanDocument(job.handle)
    job.handle = nil
    job.book_i = (job.book_i or 1) + 1
    job.chapter_i = 1
    job.chapter_total = 0
end

function M:_seriesScanDone(job, success, err)
    job.running = false
    job.paused = not success
    self:closeSeriesScanDocument(job.handle)
    job.handle = nil
    if success then
        self:clearSeriesScanJob(job.slug)
        self._series_scan_job = nil
        notify(t(self, "series_scan_done", "Series scan finished."), 5)
        self:offerSeriesScanAnalyze()
    else
        self:saveSeriesScanJob(job)
        notify((t(self, "series_scan_error", "Series scan stopped: %s")):format(tostring(err or "error")), 6)
    end
end

function M:_seriesScanPrepareBook(job)
    local book = job.books[job.book_i]
    if not book then
        self:_seriesScanDone(job, true)
        return false
    end
    local handle, err = self:openSeriesScanDocument(book.path)
    if not handle then
        self:_seriesScanDone(job, false, err or "could not open book")
        return false
    end
    job.handle = handle
    local raw_toc
    pcall(function()
        if handle.document.getToc then raw_toc = handle.document:getToc() end
    end)
    local toc = utils:flattenTOC(raw_toc) or {}
    local chapters = self:buildSeriesScanChapters(toc, function(title)
        return self.isNonNarrativeChapter and self:isNonNarrativeChapter(title)
    end)
    if #chapters == 0 then
        self:_seriesScanDone(job, false, "no chapters in " .. tostring(book.title))
        return false
    end
    book.cache = self:loadSeriesScanCache(book.path)
    self:fillSeriesScanChapterPages(chapters, book.cache)
    book.chapters = chapters
    local graph
    if self.loadOrCreateSeriesGraph then
        graph = select(1, self:loadOrCreateSeriesGraph())
    end
    book.gedcom_coverage = self:gedcomCoverageForBook(graph, book.index)
    book.start_index = book.start_index or 1
    job.chapter_i = math.max(job.chapter_i or 1, book.start_index or 1)
    job.chapter_total = #chapters
    return true
end

function M:_seriesScanProcess(job)
    if self.destroyed or not job or job.paused or not job.running then return end
    if utils.isLowMemory and utils:isLowMemory() then
        collectgarbage("collect")
        if utils:isLowMemory() then
            self:pauseSeriesScan("low memory")
            notify(t(self, "series_scan_low_memory", "Series scan paused: device memory is low."), 5)
            return
        end
    end
    if self:_seriesScanBusy() then
        job.timer = UIManager:scheduleIn(3, function() self:_seriesScanProcess(job) end)
        return
    end

    local book = job.books[job.book_i]
    if not book then
        self:_seriesScanDone(job, true)
        return
    end
    if not job.handle then
        if not self:_seriesScanPrepareBook(job) then return end
        book = job.books[job.book_i]
    end

    local chapter = self:_seriesScanNextChapter(job)
    if not chapter then
        self:_seriesScanFinishBook(job)
        job.timer = UIManager:scheduleIn(0.2, function() self:_seriesScanProcess(job) end)
        return
    end

    local progress = self:getSeriesScanProgressText()
    discreet(progress)
    if self.log then self:log("XRayPlugin: " .. progress .. " — " .. tostring(chapter.title)) end

    local ChapterAnalyzer = require(plugin_path .. "xray_chapteranalyzer")
    local next_chapter = book.chapters[chapter.scan_index + 1]
    local text = ""
    self:withSeriesScanBookState(book, book.cache, job.handle, function()
        text = self:extractSeriesScanChapterText(job.handle, chapter, next_chapter) or ""
    end)
    if not text or #text < MIN_CHAPTER_CHARS then
        book.cache.chapters_fetched[chapter_id(chapter)] = true
        job.chapter_i = job.chapter_i + 1
        self:saveSeriesScanCache(book.path, book.cache)
        self:saveSeriesScanJob(job)
        job.timer = UIManager:scheduleIn(0.1, function() self:_seriesScanProcess(job) end)
        return
    end

    if ChapterAnalyzer.injectPageMarkers and chapter.page then
        text = ChapterAnalyzer:injectPageMarkers(text, chapter.page, chapter.end_page or chapter.page)
    end

    local prompt, req_params
    self:withSeriesScanBookState(book, book.cache, job.handle, function()
        local props = (job.handle.document.getProps and job.handle.document:getProps()) or {}
        local title = props.title or book.title or "Book"
        local author = props.authors or props.author or book.author or "Author"
        local manifest = self.buildCompactEntityManifest and self:buildCompactEntityManifest() or ""
        prompt = self.ai_helper:buildChapterDeltaPrompt(title, author, chapter.title, manifest, text)
        if prompt then
            req_params = self.ai_helper:buildComprehensiveRequest(nil, nil, nil, prompt)
        end
    end)
    text = nil
    collectgarbage("step", 100)

    if not prompt or not req_params then
        self:_seriesScanDone(job, false, "could not build AI request")
        return
    end

    local result_file = DataStorage:getSettingsDir() .. "/xray/bg_series_scan_" .. tostring(os.time()) .. ".json"
    local pid, err_code, err_msg = self.ai_helper:makeRequestAsync(req_params, result_file)
    if not pid then
        if err_code == "error_busy" then
            job.timer = UIManager:scheduleIn(2, function() self:_seriesScanProcess(job) end)
            return
        end
        self:_seriesScanDone(job, false, err_msg or err_code or "AI request failed")
        return
    end

    job.pid = pid
    job.result_file = result_file
    job.current_chapter = chapter
    local start_t = os.time()

    local function poll()
        if self.destroyed or not job.running or job.paused then
            return
        end
        local data, p_err = self.ai_helper:checkAsyncResult(result_file, pid)
        if data == nil then
            if os.time() - start_t < REQUEST_TIMEOUT then
                job.timer = UIManager:scheduleIn(POLL_INTERVAL, poll)
            else
                pcall(os.remove, result_file)
                if self.ai_helper.cancelAsyncChild then self.ai_helper:cancelAsyncChild(pid) end
                job.pid = nil
                self:_seriesScanDone(job, false, "AI request timed out")
            end
            return
        end
        pcall(os.remove, result_file)
        job.pid = nil
        job.result_file = nil
        if type(data) ~= "table" then
            job.retries = (job.retries or 0) + 1
            if job.retries <= 2 then
                job.timer = UIManager:scheduleIn(5, function() self:_seriesScanProcess(job) end)
            else
                job.retries = 0
                book.cache.chapters_fetched[chapter_id(chapter)] = true
                job.chapter_i = job.chapter_i + 1
                self:saveSeriesScanJob(job)
                job.timer = UIManager:scheduleIn(PACING_SECONDS, function() self:_seriesScanProcess(job) end)
            end
            if self.log then
                self:log("XRayPlugin: Series scan chapter failed: " .. tostring(p_err))
            end
            return
        end

        job.retries = 0
        local delta = data
        if data.chapters and type(data.chapters) == "table" then
            delta = data.chapters[1] or data
        end
        self:withSeriesScanBookState(book, book.cache, job.handle, function()
            if self.mergeSequentialChapterDelta then
                self:mergeSequentialChapterDelta(delta, chapter, chapter.toc_index or chapter.scan_index, true)
            end
        end)
        book.cache.chapters_fetched[chapter_id(chapter)] = true
        self:saveSeriesScanCache(book.path, book.cache)
        self:feedSeriesGraphFromScan(book, book.cache)
        job.chapter_i = job.chapter_i + 1
        job.processed = (job.processed or 0) + 1
        self:saveSeriesScanJob(job)
        job.timer = UIManager:scheduleIn(PACING_SECONDS, function() self:_seriesScanProcess(job) end)
    end

    job.timer = UIManager:scheduleIn(POLL_INTERVAL, poll)
end

function M:startSeriesScan(job)
    if not job or not job.books or #job.books == 0 then
        notify(t(self, "series_scan_no_books", "No series books selected."))
        return false
    end
    if self.ai_helper and self.ai_helper.hasApiKey and not self.ai_helper:hasApiKey() then
        if self.showWelcomeCard then self:showWelcomeCard() end
        return false
    end
    if self:isSeriesScanActive() then
        self:showSeriesScanStatus()
        return false
    end
    job.running = true
    job.paused = false
    job.book_i = job.book_i or 1
    job.chapter_i = job.chapter_i or 1
    job.processed = job.processed or 0
    self._series_scan_job = job
    self._series_scan_slug = job.slug
    self:saveSeriesScanJob(job)
    notify(t(self, "series_scan_started", "Series scan started in the background."), 3)
    UIManager:scheduleIn(0.1, function() self:_seriesScanProcess(job) end)
    return true
end

function M:resumeSeriesScan()
    local info = self.getCurrentSeriesInfo and self:getCurrentSeriesInfo()
    local slug = (info and info.slug) or self._series_scan_slug
    local job = self._series_scan_job or (slug and self:loadSeriesScanJob(slug))
    if not job then
        notify(t(self, "series_scan_nothing_to_resume", "No paused series scan to resume."))
        return false
    end
    job.paused = false
    return self:startSeriesScan(job)
end

function M:offerSeriesScanAnalyze()
    local dialog
    dialog = ButtonDialog:new{
        title = t(self, "series_scan_analyze_offer", "Scan finished. Analyze relationships among known characters now?"),
        buttons = {
            {
                {
                    text = t(self, "series_scan_analyze_now", "Analyze relationships"),
                    is_enter_default = true,
                    callback = function()
                        UIManager:close(dialog)
                        if self.confirmGraphAnalyze then self:confirmGraphAnalyze() end
                    end,
                },
                {
                    text = t(self, "series_scan_later", "Later"),
                    callback = function() UIManager:close(dialog) end,
                },
            },
        },
    }
    UIManager:show(dialog)
end

function M:showSeriesScanStatus()
    local job = self._series_scan_job
    local progress = self:getSeriesScanProgressText()
    local dialog
    local buttons = {}
    if job and job.running and not job.paused then
        table.insert(buttons, {{
            text = t(self, "series_scan_pause", "Pause"),
            callback = function()
                UIManager:close(dialog)
                self:pauseSeriesScan("user")
                notify(t(self, "series_scan_paused", "Series scan paused."), 3)
            end,
        }})
    else
        table.insert(buttons, {{
            text = t(self, "series_scan_resume", "Resume"),
            callback = function()
                UIManager:close(dialog)
                self:resumeSeriesScan()
            end,
        }})
    end
    table.insert(buttons, {{
        text = t(self, "series_scan_cancel", "Cancel scan"),
        callback = function()
            UIManager:close(dialog)
            self:cancelSeriesScan()
            notify(t(self, "series_scan_cancelled", "Series scan cancelled."), 3)
        end,
    }})
    table.insert(buttons, {{
        text = t(self, "close", "Close"),
        callback = function() UIManager:close(dialog) end,
    }})
    dialog = ButtonDialog:new{
        title = progress,
        buttons = buttons,
    }
    UIManager:show(dialog)
end

function M:_pickSeriesScanStart(book, chapters, default_index, on_done)
    local Menu = require("ui/widget/menu")
    local items = {}
    for _, ch in ipairs(chapters) do
        local label = ch.title or ("Chapter " .. tostring(ch.scan_index))
        if ch.numbered_index then
            label = string.format("%d. %s", ch.numbered_index, ch.title)
        else
            label = string.format("%d. %s", ch.scan_index, ch.title)
        end
        if ch.scan_index == default_index then
            label = "● " .. label
        end
        table.insert(items, {
            text = label,
            callback = function()
                if self._series_scan_chapter_menu then
                    UIManager:close(self._series_scan_chapter_menu)
                    self._series_scan_chapter_menu = nil
                end
                on_done(ch.scan_index)
            end,
        })
    end
    local menu = Menu:new{
        title = (t(self, "series_scan_pick_start", "Start chapter for %s")):format(book.title or ""),
        item_table = items,
    }
    self._series_scan_chapter_menu = menu
    UIManager:show(menu)
end

function M:_reviewSeriesScanSelection(selected, info)
    local graph
    if self.loadOrCreateSeriesGraph then
        graph = select(1, self:loadOrCreateSeriesGraph())
    end
    local prepared = {}
    local function prepare_next(i)
        local book = selected[i]
        if not book then
            local lines = { t(self, "series_scan_review", "Scan these books in the background?") }
            for _, item in ipairs(prepared) do
                local start_ch = item.chapters[item.start_index]
                local start_label = start_ch and (start_ch.title or tostring(item.start_index)) or tostring(item.start_index)
                table.insert(lines, string.format("• %s — %s %s",
                    tostring(item.index), item.title or "", start_label))
            end
            local dialog
            dialog = ButtonDialog:new{
                title = table.concat(lines, "\n"),
                buttons = {
                    {
                        {
                            text = t(self, "cancel", "Cancel"),
                            callback = function() UIManager:close(dialog) end,
                        },
                        {
                            text = t(self, "series_scan_start", "Start scan"),
                            is_enter_default = true,
                            callback = function()
                                UIManager:close(dialog)
                                local job_books = {}
                                for _, item in ipairs(prepared) do
                                    table.insert(job_books, {
                                        index = item.index,
                                        title = item.title,
                                        path = item.path,
                                        start_index = item.start_index,
                                    })
                                end
                                self:startSeriesScan({
                                    slug = info and info.slug,
                                    series_name = info and info.name,
                                    books = job_books,
                                    book_i = 1,
                                    chapter_i = 1,
                                })
                            end,
                        },
                    },
                },
            }
            UIManager:show(dialog)
            return
        end

        local handle, err = self:openSeriesScanDocument(book.path)
        if not handle then
            notify((t(self, "series_scan_open_failed", "Could not open %s: %s")):format(book.title or book.path, tostring(err)), 5)
            return
        end
        local raw_toc
        pcall(function()
            if handle.document.getToc then raw_toc = handle.document:getToc() end
        end)
        local toc = utils:flattenTOC(raw_toc) or {}
        local chapters = self:buildSeriesScanChapters(toc, function(title)
            return self.isNonNarrativeChapter and self:isNonNarrativeChapter(title)
        end)
        self:closeSeriesScanDocument(handle)
        local cache = self:loadSeriesScanCache(book.path)
        self:fillSeriesScanChapterPages(chapters, cache)
        local default_index = self:defaultSeriesScanStart(book, chapters, cache, graph)
        if default_index > #chapters then default_index = #chapters end
        if default_index < 1 then default_index = 1 end

        local dialog
        local start_ch = chapters[default_index]
        dialog = ButtonDialog:new{
            title = (t(self, "series_scan_book_start", "%s\nStart at: %s")):format(
                book.title or "", start_ch and start_ch.title or tostring(default_index)),
            buttons = {
                {{
                    text = t(self, "series_scan_use_default", "Use this start chapter"),
                    is_enter_default = true,
                    callback = function()
                        UIManager:close(dialog)
                        book.chapters = chapters
                        book.start_index = default_index
                        table.insert(prepared, book)
                        prepare_next(i + 1)
                    end,
                }},
                {{
                    text = t(self, "series_scan_change_start", "Choose another chapter"),
                    callback = function()
                        UIManager:close(dialog)
                        self:_pickSeriesScanStart(book, chapters, default_index, function(idx)
                            book.chapters = chapters
                            book.start_index = idx
                            table.insert(prepared, book)
                            prepare_next(i + 1)
                        end)
                    end,
                }},
                {{
                    text = t(self, "cancel", "Cancel"),
                    callback = function() UIManager:close(dialog) end,
                }},
            },
        }
        UIManager:show(dialog)
    end
    prepare_next(1)
end

function M:showSeriesScanDialog()
    if self:isSeriesScanActive() or (self._series_scan_job and self._series_scan_job.paused) then
        self:showSeriesScanStatus()
        return
    end
    local info = self.getCurrentSeriesInfo and self:getCurrentSeriesInfo()
    if info and info.slug then
        local saved = self:loadSeriesScanJob(info.slug)
        if saved and saved.books and #saved.books > 0 then
            self._series_scan_job = saved
            self._series_scan_slug = info.slug
            self:showSeriesScanStatus()
            return
        end
    end

    local books, series_info = self:listSeriesScanBooks()
    if not books or #books == 0 then
        notify(t(self, "series_scan_none_found", "No series books were found on this device."))
        return
    end

    local selected = {}
    local Menu = require("ui/widget/menu")
    local menu
    local function rebuild()
        local items = {}
        for _, book in ipairs(books) do
            local mark = selected[book.path] and "☑ " or "☐ "
            local current = book.is_current and (" " .. t(self, "series_scan_current", "(current)")) or ""
            table.insert(items, {
                text = string.format("%s%s. %s%s", mark, tostring(book.index), book.title or "", current),
                callback = function()
                    selected[book.path] = not selected[book.path]
                    local items = rebuild()
                    if menu.updateItems then
                        menu.item_table = items
                        menu:updateItems()
                    else
                        UIManager:close(menu)
                        menu.item_table = items
                        UIManager:show(menu)
                    end
                end,
            })
        end
        table.insert(items, {
            text = t(self, "series_scan_continue", "Continue with selected books"),
            callback = function()
                UIManager:close(menu)
                local chosen = {}
                for _, book in ipairs(books) do
                    if selected[book.path] then table.insert(chosen, book) end
                end
                if #chosen == 0 then
                    notify(t(self, "series_scan_no_books", "No series books selected."))
                    return
                end
                self:_reviewSeriesScanSelection(chosen, series_info)
            end,
        })
        if menu then
            menu.item_table = items
        end
        return items
    end

    menu = Menu:new{
        title = t(self, "series_scan_pick_books", "Select series books to scan"),
        item_table = rebuild(),
    }
    UIManager:show(menu)
end

function M:onSeriesScanReaderReady()
    local info = self.getCurrentSeriesInfo and self:getCurrentSeriesInfo()
    if not info or not info.slug then return end
    self._series_scan_slug = info.slug
    local job = self:loadSeriesScanJob(info.slug)
    if job and job.books and #job.books > 0 then
        job.running = false
        job.paused = true
        self._series_scan_job = job
        discreet(t(self, "series_scan_resume_hint", "A series scan is paused. Resume it from Series Context."))
    end
end

return M
