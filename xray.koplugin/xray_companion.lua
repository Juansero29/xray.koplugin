--[[
    xray_companion.lua
    Live book companion: zip bundle, self-hosted token URL, and progress upload.
]]

local UIManager = require("ui/uimanager")
local InfoMessage = require("ui/widget/infomessage")
local InputDialog = require("ui/widget/inputdialog")
local logger = require("logger")
local json = require("json")

local plugin_path = ((...) or ""):match("(.-)[^%.]+$") or ""
local Zip = require(plugin_path .. "xray_zip")
local RichFields = require(plugin_path .. "xray_rich_fields")
local SeriesGraph = require(plugin_path .. "xray_series_graph")
local Gedcom = require(plugin_path .. "xray_gedcom")

local M = {}

local function t(self, key, fallback)
    if self.loc and self.loc.t then
        local val = self.loc:t(key)
        if val and val ~= key then
            return val
        end
    end
    return fallback
end

local function trim(s)
    if type(s) ~= "string" then return "" end
    return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function readFile(path)
    local fh = io.open(path, "rb")
    if not fh then return nil end
    local data = fh:read("*a")
    fh:close()
    return data
end

function M:companionSettings()
    local settings = self.ai_helper and self.ai_helper.settings or {}
    return {
        url = trim(settings.companion_url or ""),
        token = trim(settings.companion_token or ""),
        live = settings.companion_live ~= false,
    }
end

function M:companionConfigured()
    local cfg = self:companionSettings()
    return cfg.url ~= "" and cfg.token ~= ""
end

function M:companionLiveUrl()
    local cfg = self:companionSettings()
    if cfg.url == "" or cfg.token == "" then return nil end
    local base = cfg.url:gsub("/+$", "")
    return base .. "/?token=" .. cfg.token .. "&live=1"
end

function M:companionPublicUrl(ctx)
    local site = SeriesGraph.SITE_URL
    if not ctx then return site end
    local extra = string.format("&series=%s&book=%s&chapter=%s",
        tostring(ctx.slug or ""),
        tostring(ctx.book_index or ""),
        tostring(ctx.chapter_index or ""))
    return site .. extra
end

function M:buildCompanionManifest(ctx)
    ctx = ctx or self:getSeriesGraphContext()
    local props = self.ui and self.ui.document and self.ui.document.getProps and self.ui.document:getProps() or {}
    return {
        format = "xray-character-map-bundle",
        version = 1,
        series_slug = ctx.slug,
        series_name = ctx.series_name,
        book_index = ctx.book_index,
        chapter_index = ctx.chapter_index,
        page = ctx.page,
        ch_start_page = ctx.ch_start_page,
        ch_end_page = ctx.ch_end_page,
        chapter_pct = ctx.chapter_pct,
        book_title = props.title,
        exported_at = os.time(),
    }
end

function M:exportCompanionZip()
    local ged_path, err, _, ctx = self:exportSeriesGedcom()
    if not ged_path then return nil, err end
    local sidecar_path = RichFields.sidecarPathForGedcom(ged_path)
    local ged = readFile(ged_path)
    local sidecar = sidecar_path and readFile(sidecar_path) or "{}"
    if not ged then return nil, "ged missing" end
    local zip_path = ged_path:gsub("%.ged$", "") .. ".zip"
    local manifest = self:buildCompanionManifest(ctx)
    local ok, zip_err = Zip.writeStoreZip(zip_path, {
        { name = "manifest.json", data = json.encode(manifest) },
        { name = (ctx.slug or "series") .. ".ged", data = ged },
        { name = (ctx.slug or "series") .. ".xray.json", data = sidecar or "{}" },
    })
    if not ok then return nil, zip_err end
    self:sharePathHint(zip_path)
    return zip_path, nil, ctx
end

function M:httpPostJson(url, payload, token)
    local ok_http, http = pcall(require, "socket.http")
    local ltn12 = require("ltn12")
    if not ok_http or not http then
        return nil, "http unavailable"
    end
    local body = json.encode(payload)
    local response = {}
    local _, code = http.request({
        url = url,
        method = "POST",
        headers = {
            ["Content-Type"] = "application/json",
            ["Content-Length"] = tostring(#body),
            ["Authorization"] = "Bearer " .. tostring(token or ""),
        },
        source = ltn12.source.string(body),
        sink = ltn12.sink.table(response),
    })
    return tonumber(code), table.concat(response)
end

local function cache_path_for(book_path)
    if not book_path then return nil end
    local ok, DocSettings = pcall(require, "docsettings")
    if ok and DocSettings and DocSettings.getSidecarDir then
        return DocSettings:getSidecarDir(book_path) .. "/xray_cache.lua"
    end
    return book_path .. ".sdr/xray_cache.lua"
end

local function file_mtime(path)
    if not path then return 0 end
    local ok, lfs = pcall(require, "libs/libkoreader-lfs")
    if not ok or type(lfs) ~= "table" then
        ok, lfs = pcall(require, "lfs")
    end
    if ok and type(lfs) == "table" and lfs.attributes then
        local attr = lfs.attributes(path)
        return tonumber(attr and attr.modification) or 0
    end
    local f = io.open(path, "r")
    if not f then return 0 end
    f:close()
    return 1
end

-- Shared storage on the tablet can leave a rewritten file with an old mtime.
-- The timestamps written inside the Lua files are the reliable clock.
local function file_stamp(path, key)
    if not path or not key then return 0 end
    local f = io.open(path, "r")
    if not f then return 0 end
    local stamp = 0
    for line in f:lines() do
        local value = line:match("^%s*" .. key .. "%s*=%s*(%d+)")
        if value then
            stamp = tonumber(value) or 0
            break
        end
    end
    f:close()
    return stamp
end

function M.cacheIsNewerThanGraph(graph_updated_at, cache_cached_at)
    graph_updated_at = tonumber(graph_updated_at) or 0
    cache_cached_at = tonumber(cache_cached_at) or 0
    if graph_updated_at <= 0 then return true end
    if cache_cached_at <= 0 then return false end
    return cache_cached_at > graph_updated_at
end

function M.companionSyncPlan(prev, now)
    prev = prev or {}
    now = now or {}
    if now.force or not now.has_snapshot then
        return "snapshot"
    end
    if tonumber(prev.book_index) ~= tonumber(now.book_index)
        or tonumber(prev.chapter_index) ~= tonumber(now.chapter_index) then
        return "snapshot"
    end
    if tostring(prev.data_sig or "") ~= tostring(now.data_sig or "")
        or tostring(prev.vis_sig or "") ~= tostring(now.vis_sig or "") then
        return "snapshot"
    end
    if tonumber(prev.page) ~= tonumber(now.page) then
        return "position"
    end
    return "skip"
end

function M.companionVisibilitySignature(snap)
    snap = snap or {}
    local ids = {}
    for id, _ in pairs(snap.people or {}) do
        table.insert(ids, tostring(id))
    end
    table.sort(ids)
    local fam, asso, narr = 0, 0, 0
    for _ in pairs(snap.families or {}) do fam = fam + 1 end
    for _ in ipairs(snap.associations or {}) do asso = asso + 1 end
    for _ in pairs(snap.chapter_narratives or {}) do narr = narr + 1 end
    return table.concat(ids, ",") .. "|" .. fam .. "|" .. asso .. "|" .. narr
end

function M:companionDataSignature()
    local parts = {}
    local store = self.getSeriesGraphStore and self:getSeriesGraphStore() or SeriesGraph:new()
    local ctx = self.getSeriesGraphContext and self:getSeriesGraphContext() or {}
    local graph_path = store.getGraphPath and store:getGraphPath(ctx.slug)
    local graph_stamp = file_stamp(graph_path, "updated_at")
    if graph_stamp <= 0 then graph_stamp = file_mtime(graph_path) end
    table.insert(parts, "g:" .. tostring(graph_stamp))
    local books = self.seriesBookCaches and self:seriesBookCaches() or {}
    if #books == 0 then
        local file = self.ui and self.ui.document and self.ui.document.file
        if file then table.insert(books, { path = file }) end
    end
    for _, book in ipairs(books) do
        local cache_path = cache_path_for(book.path)
        local cache_stamp = file_stamp(cache_path, "cached_at")
        if cache_stamp <= 0 then cache_stamp = file_mtime(cache_path) end
        table.insert(parts, tostring(book.index or 0) .. ":" .. tostring(cache_stamp))
    end
    local chars = (self.book_data and self.book_data.characters) or self.characters or {}
    table.insert(parts, "c:" .. tostring(#chars))
    return table.concat(parts, ";")
end

function M:companionGraphIsStale()
    local store = self.getSeriesGraphStore and self:getSeriesGraphStore() or SeriesGraph:new()
    local ctx = self.getSeriesGraphContext and self:getSeriesGraphContext() or {}
    local graph_path = store.getGraphPath and store:getGraphPath(ctx.slug)
    local graph_mtime = file_mtime(graph_path)
    if graph_mtime == 0 and file_stamp(graph_path, "updated_at") == 0 then return true end
    local graph = self._series_graph
    if (not graph or graph.series_slug ~= ctx.slug) and store.load then
        graph = store:load(ctx.slug)
    end
    if graph and tonumber(graph.graph_version) ~= tonumber(SeriesGraph.VERSION) then
        return true
    end
    local graph_stamp = tonumber(graph and graph.updated_at) or file_stamp(graph_path, "updated_at")
    if graph_stamp <= 0 then graph_stamp = graph_mtime end
    local books = self.seriesBookCaches and self:seriesBookCaches() or {}
    for _, book in ipairs(books) do
        local cache_path = cache_path_for(book.path)
        local cache_stamp = file_stamp(cache_path, "cached_at")
        if cache_stamp <= 0 then cache_stamp = file_mtime(cache_path) end
        if M.cacheIsNewerThanGraph(graph_stamp, cache_stamp) then
            return true
        end
    end
    return false
end

function M:companionGraphMissingFriezes(graph, ctx)
    graph = graph or self._series_graph
    if not graph then return true end
    ctx = ctx or (self.getSeriesGraphContext and self:getSeriesGraphContext()) or {}
    local store = self.getSeriesGraphStore and self:getSeriesGraphStore() or SeriesGraph:new()
    if not store.missingTimelineFriezes then return false end
    if not self.cache_manager then
        self.cache_manager = require(plugin_path .. "xray_cachemanager"):new()
    end
    local books = self.seriesBookCaches and self:seriesBookCaches() or {}
    for _, book in ipairs(books) do
        local cache = book.path and self.cache_manager:loadCache(book.path) or nil
        if type(cache) == "table" and store:missingTimelineFriezes(graph, cache, book.index, ctx) then
            return true
        end
    end
    return false
end

function M:ensureCompanionGraph()
    if self:companionGraphIsStale() and self.rebuildSeriesGraphFromCaches then
        return self:rebuildSeriesGraphFromCaches()
    end
    local store = self.getSeriesGraphStore and self:getSeriesGraphStore() or SeriesGraph:new()
    local ctx = self.getSeriesGraphContext and self:getSeriesGraphContext() or {}
    local graph = self._series_graph
    if not graph then
        graph = store:load(ctx.slug) or store:emptyGraph(ctx.slug, ctx.series_name)
    end
    self._series_graph = graph
    self._series_graph_ctx = ctx
    return graph, ctx, store
end

function M:buildCompanionSnapshotPayload(graph, ctx, store)
    store = store or SeriesGraph:new()
    local snap = store:snapshotAt(graph, ctx)
    local lang = self.loc and self.loc.getLanguage and self.loc:getLanguage() or "en"
    local mention = (lang == "fr") and "Première mention" or "First mention"
    local ged = Gedcom.write(snap, {
        source = ctx.series_name or ctx.slug,
        first_mention_type = mention,
        note = string.format("X-Ray snapshot at book %s, chapter %s.",
            tostring(ctx.book_index or 1), tostring(ctx.chapter_index or 1)),
    })
    if self.collectCompanionPlaces then
        ctx.places = self:collectCompanionPlaces(ctx)
    end
    local sidecar = RichFields.buildSidecar(snap, ctx)
    local payload = self:buildCompanionManifest(ctx)
    payload.mode = "snapshot"
    payload.ged = ged
    payload.sidecar = sidecar
    payload.vis_sig = M.companionVisibilitySignature(snap)
    return payload, snap
end

-- The companion file list reads the tablet export. Keep that export aligned
-- with the live snapshot, otherwise tome 4 chapters never reach the site.
function M:writeCompanionExport(ged, sidecar, ctx)
    ctx = ctx or {}
    local slug = ctx.slug
    if not slug or slug == "" then return false end
    local store = self.getSeriesGraphStore and self:getSeriesGraphStore() or SeriesGraph:new()
    local ged_path = store.getExportPath and store:getExportPath(slug)
    if not ged_path or type(ged) ~= "string" or ged == "" then return false end
    if store.ensureDirectory then store:ensureDirectory(ged_path) end
    local f = io.open(ged_path, "w")
    if not f then return false end
    f:write(ged)
    f:close()
    local sidecar_path = RichFields.sidecarPathForGedcom(ged_path)
    if sidecar_path and type(sidecar) == "table" then
        RichFields.writeSidecar(sidecar_path, sidecar)
    end
    return true
end

function M:syncCompanionNow(opts)
    opts = opts or {}
    if not self:companionConfigured() then
        return false, "not_configured"
    end
    local cfg = self:companionSettings()
    if not cfg.live and not opts.force then
        return false, "live_disabled"
    end

    local graph, ctx, store = self:ensureCompanionGraph()
    local data_sig = self:companionDataSignature()
    local snap = store:snapshotAt(graph, ctx)
    local vis_sig = M.companionVisibilitySignature(snap)
    local now = {
        force = opts.force and true or false,
        has_snapshot = self._companion_has_snapshot and true or false,
        book_index = ctx.book_index,
        chapter_index = ctx.chapter_index,
        page = ctx.page,
        data_sig = data_sig,
        vis_sig = vis_sig,
    }
    local plan = M.companionSyncPlan(self._companion_last, now)
    if plan == "skip" then
        return true, "unchanged"
    end

    local payload = self:buildCompanionManifest(ctx)
    payload.mode = plan
    payload.data_sig = data_sig
    payload.vis_sig = vis_sig
    if plan == "snapshot" then
        if self:companionGraphMissingFriezes(graph, ctx) and self.rebuildSeriesGraphFromCaches then
            graph, ctx, store = self:rebuildSeriesGraphFromCaches()
            data_sig = self:companionDataSignature()
        end
        local built = self:buildCompanionSnapshotPayload(graph, ctx, store)
        payload = built
        payload.mode = "snapshot"
        payload.data_sig = data_sig
    end

    local url = cfg.url:gsub("/+$", "") .. "/api/live/sync"
    local code, response = self:httpPostJson(url, payload, cfg.token)
    if code == 409 and plan == "position" then
        if self:companionGraphMissingFriezes(graph, ctx) and self.rebuildSeriesGraphFromCaches then
            graph, ctx, store = self:rebuildSeriesGraphFromCaches()
            data_sig = self:companionDataSignature()
        end
        local built = self:buildCompanionSnapshotPayload(graph, ctx, store)
        built.mode = "snapshot"
        built.data_sig = data_sig
        code, response = self:httpPostJson(url, built, cfg.token)
        plan = "snapshot"
        payload = built
    end
    if code ~= 200 then
        logger.warn("XRay companion sync failed:", tostring(code), tostring(response))
        return false, tostring(code or response or "sync failed")
    end
    if plan == "snapshot" and payload.ged and payload.sidecar then
        pcall(function() self:writeCompanionExport(payload.ged, payload.sidecar, ctx) end)
    end
    self._companion_last_sync = os.time()
    self._companion_last_chapter = ctx.chapter_index
    self._companion_has_snapshot = true
    self._companion_last = {
        book_index = ctx.book_index,
        chapter_index = ctx.chapter_index,
        page = ctx.page,
        data_sig = data_sig,
        vis_sig = vis_sig,
    }
    return true, plan
end

function M:scheduleCompanionSync()
    if self.destroyed or not self:companionConfigured() then return end
    local cfg = self:companionSettings()
    if not cfg.live then return end
    self._companion_sync_gen = (self._companion_sync_gen or 0) + 1
    local gen = self._companion_sync_gen
    UIManager:scheduleIn(2.5, function()
        if self.destroyed or gen ~= self._companion_sync_gen then return end
        pcall(function() self:syncCompanionNow() end)
    end)
end

function M:showCompanionSettings()
    local cfg = self:companionSettings()
    local dialog
    dialog = InputDialog:new{
        title = t(self, "companion_settings", "Live companion server"),
        input = cfg.url,
        input_hint = "http://192.168.1.160:3000",
        description = t(self, "companion_settings_hint",
            "Enter the companion server URL hosted on your Mac or home server."),
        buttons = {{
            {
                text = t(self, "cancel", "Cancel"),
                callback = function() UIManager:close(dialog) end,
            },
            {
                text = t(self, "companion_next_token", "Next: token"),
                is_enter_default = true,
                callback = function()
                    local url = trim(dialog:getInputText() or "")
                    UIManager:close(dialog)
                    self:showCompanionTokenDialog(url)
                end,
            },
        }},
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

function M:showCompanionTokenDialog(url)
    local cfg = self:companionSettings()
    local dialog
    dialog = InputDialog:new{
        title = t(self, "companion_token", "Companion token"),
        input = cfg.token,
        input_hint = t(self, "companion_token_hint", "Token printed by the local server"),
        buttons = {{
            {
                text = t(self, "cancel", "Cancel"),
                callback = function() UIManager:close(dialog) end,
            },
            {
                text = t(self, "save", "Save"),
                is_enter_default = true,
                callback = function()
                    local token = trim(dialog:getInputText() or "")
                    UIManager:close(dialog)
                    if self.ai_helper and self.ai_helper.saveSettings then
                        self.ai_helper:saveSettings({
                            companion_url = url,
                            companion_token = token,
                            companion_live = true,
                        })
                    end
                    UIManager:show(InfoMessage:new{
                        text = t(self, "companion_saved", "Companion server saved. Live updates are on."),
                        timeout = 3,
                    })
                    self:scheduleCompanionSync()
                end,
            },
        }},
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

return M
