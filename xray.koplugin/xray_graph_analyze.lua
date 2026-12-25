--[[
    xray_graph_analyze.lua
    One-shot AI analysis of relationships among characters already in the
    X-Ray cache / series graph. Does not invent new people.
]]

local UIManager = require("ui/uimanager")
local InfoMessage = require("ui/widget/infomessage")

local plugin_path = ((...) or ""):match("(.-)[^%.]+$") or ""
local SeriesGraph = require(plugin_path .. "xray_series_graph")
local utils = require(plugin_path .. "xray_utils")

local M = {}

local REQUEST_TIMEOUT = 180
local POLL_INTERVAL = 2
local MAX_PEOPLE = 80
local MAX_DESC = 220
local MAX_BOOK_TEXT = 18000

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

local function trim(s)
    if type(s) ~= "string" then return "" end
    return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function clip(s, n)
    s = trim(s):gsub("%s+", " ")
    if #s <= n then return s end
    return s:sub(1, n - 1) .. "…"
end

function M:cancelGraphAnalyze()
    local job = self._graph_analyze_job
    self._graph_analyze_job = nil
    if not job then return end
    job.cancelled = true
    if job.timer then UIManager:unschedule(job.timer) end
    if job.pid and self.ai_helper and self.ai_helper.cancelAsyncChild then
        self.ai_helper:cancelAsyncChild(job.pid)
    end
    if job.result_file then os.remove(job.result_file) end
    if job.message then UIManager:close(job.message) end
end

function M:collectGraphAnalyzePeople(graph, ctx, store)
    store = store or SeriesGraph:new()
    ctx = ctx or {}
    local people = store:visiblePeople(graph, ctx)
    if #people > MAX_PEOPLE then
        local trimmed = {}
        for i = 1, MAX_PEOPLE do trimmed[i] = people[i] end
        people = trimmed
    end
    return people
end

function M:buildGraphAnalyzeManifest(people)
    local lines = {}
    for _, person in ipairs(people or {}) do
        local aliases = {}
        for _, alias in ipairs(person.aliases or {}) do
            if type(alias) == "string" and alias ~= "" then table.insert(aliases, alias) end
        end
        local bits = {
            person.id or "?",
            person.name or "?",
        }
        if #aliases > 0 then table.insert(bits, "aka " .. table.concat(aliases, ", ")) end
        if person.role and person.role ~= "" then table.insert(bits, person.role) end
        if person.occupation and person.occupation ~= "" then table.insert(bits, person.occupation) end
        if person.gender and person.gender ~= "" then table.insert(bits, person.gender) end
        local desc = person.description
        if type(desc) == "string" and desc ~= "" and desc ~= "---" then
            table.insert(bits, clip(desc, MAX_DESC))
        end
        table.insert(lines, "- " .. table.concat(bits, " | "))
    end
    return table.concat(lines, "\n")
end

function M:collectGraphAnalyzeBookText(ctx)
    ctx = ctx or {}
    if not self.ui or not self.ui.document or not self.chapter_analyzer then return "" end
    local page = tonumber(ctx.page) or (self.getCurrentDocPage and self:getCurrentDocPage()) or 1
    local end_page = page
    if ctx.full_book then
        local ok, total = pcall(function() return self.ui.document:getPageCount() end)
        if ok and tonumber(total) then end_page = tonumber(total) end
    end
    if end_page < 1 then end_page = 1 end
    local ok, text = pcall(function()
        return self.chapter_analyzer:getTextFromPageRange(self.ui, 1, end_page, MAX_BOOK_TEXT)
    end)
    if ok and type(text) == "string" then return text end
    return ""
end

function M:collectGraphAnalyzeCacheNotes(ctx)
    ctx = ctx or {}
    local notes = {}
    local lists = {
        self.characters,
        self.book_data and self.book_data.characters,
    }
    local seen = {}
    for _, list in ipairs(lists) do
        for _, character in ipairs(list or {}) do
            local visible = true
            if self.isEntityVisibleAtCurrentPosition and not ctx.full_book then
                visible = self:isEntityVisibleAtCurrentPosition(character)
            end
            local name = character and character.name
            if visible and type(name) == "string" and not seen[name:lower()] then
                seen[name:lower()] = true
                local desc = character.description
                if self.resolveDescriptionForPage then
                    desc = self:resolveDescriptionForPage(character) or desc
                end
                if type(desc) == "string" and desc ~= "" and desc ~= "---" then
                    table.insert(notes, "- " .. name .. ": " .. clip(desc, MAX_DESC))
                end
            end
        end
    end

    if ctx.slug and self.series_manager and self.series_manager.loadSeriesCache then
        local cache = self.series_manager:loadSeriesCache(ctx.slug)
        local books = cache and cache.books
        local current = tonumber(ctx.book_index) or 1
        if type(books) == "table" then
            for idx, book in pairs(books) do
                local n = tonumber(idx)
                if n and n < current and type(book) == "table" then
                    for _, character in ipairs(book.characters or {}) do
                        if character and character.name and character.description then
                            table.insert(notes, string.format("- [Book %s] %s: %s",
                                tostring(n), character.name, clip(character.description, 160)))
                        end
                    end
                end
            end
        end
    end
    local joined = table.concat(notes, "\n")
    if #joined > 12000 then
        joined = joined:sub(1, 12000)
    end
    return joined
end

function M:buildGraphAnalyzePrompt(people, ctx, book_text, cache_notes)
    ctx = ctx or {}
    local helper = self.ai_helper
    local title = (self.book_data and (self.book_data.title or self.book_data.book_title)) or ctx.series_name or "Book"
    local series = ctx.series_name or ""
    local spoiler_line
    if ctx.full_book then
        spoiler_line = "Spoiler mode: full book. You may use the supplied text through the end of this volume."
    else
        spoiler_line = string.format(
            "Spoiler-free mode: use ONLY facts visible at book %s, chapter %s, page %s. Ignore later events.",
            tostring(ctx.book_index or 1), tostring(ctx.chapter_index or 1), tostring(ctx.page or 1))
    end

    local prompt = table.concat({
        "You extract relationships for a series character graph.",
        "Book: " .. tostring(title),
        "Series: " .. tostring(series),
        spoiler_line,
        "",
        "KNOWN PEOPLE (use these exact names or ids; do NOT invent new people):",
        self:buildGraphAnalyzeManifest(people),
        "",
        "CACHE NOTES:",
        (cache_notes and cache_notes ~= "") and cache_notes or "(none)",
        "",
        "BOOK TEXT:",
        (book_text and book_text ~= "") and book_text or "(no book text available; use cache notes only)",
        "",
        "RULES:",
        "- Return relationships ONLY among the known people listed above.",
        "- Distinguish blood/family (kind=FAM) from other links (kind=ASSO).",
        "- FAM type must be one of: spouse, parent, child, sibling.",
        "- For parent, `from` is the parent and `to` is the child.",
        "- For child, `from` is the child and `to` is the parent.",
        "- ASSO needs a short rela label such as Ally, Rival, Mentor, Servant.",
        "- Attach visible_from.book_index and visible_from.chapter_index when you can.",
        "- Attach a short quote or evidence snippet when the text supports it.",
        "- Skip uncertain guesses. Prefer fewer well-supported links.",
        "",
        "Return ONLY JSON of this shape:",
        '{"relations":[{"kind":"FAM","type":"spouse","from":"Name A","to":"Name B","rela":"","note":"","quote":"","visible_from":{"book_index":1,"chapter_index":1}}]}',
    }, "\n")

    if helper and helper.getTargetLanguageMandate then
        prompt = prompt .. "\n\n" .. helper:getTargetLanguageMandate()
    end
    if helper and helper.sanitize_utf8 then
        prompt = helper:sanitize_utf8(prompt)
    end
    return prompt
end

function M:parseGraphAnalyzePayload(data)
    if type(data) ~= "table" then return nil end
    if type(data.relations) == "table" then return data end
    if type(data.families) == "table" or type(data.associations) == "table" then return data end
    return nil
end

function M:applyGraphAnalyzeResult(data, character, opts)
    local payload = self:parseGraphAnalyzePayload(data)
    if not payload then
        notify(t(self, "graph_analyze_failed", "The relationship analysis could not be read."))
        return false
    end
    local graph, ctx, store = self:syncSeriesGraphFromBook()
    local stats = store:mergeAnalyzedRelations(graph, payload, ctx)
    store:save(ctx.slug, graph)
    self._series_graph = graph
    self._series_graph_ctx = ctx

    local added = tonumber(stats.added) or 0
    if added == 0 then
        notify(t(self, "graph_analyze_none", "No new relationships were found among the known characters."))
    else
        notify((t(self, "graph_analyze_done", "Added %d relationship(s) to the series graph.")):format(added))
    end
    if character and self.showCharacterRelationships then
        UIManager:nextTick(function()
            self:showCharacterRelationships(character, opts)
        end)
    end
    return true, stats
end

function M:startGraphAnalyze(character, opts)
    local helper = self.ai_helper
    if not helper then return false end
    if (helper.hasApiKey and not helper:hasApiKey()) or not utils:isSilentNetworkAvailable() then
        notify(t(self, "graph_analyze_offline", "Relationship analysis needs a connection and an API key."))
        return false
    end
    if self._graph_analyze_job then
        notify(t(self, "graph_analyze_busy", "Relationship analysis is already running."))
        return false
    end
    if self.applyLanguageLogic then pcall(function() self:applyLanguageLogic() end) end

    local graph, ctx, store = self:syncSeriesGraphFromBook()
    local people = self:collectGraphAnalyzePeople(graph, ctx, store)
    if #people < 2 then
        notify(t(self, "graph_analyze_no_people", "Need at least two visible characters before analyzing relationships."))
        return false
    end
    if self.stopBackgroundAIForManualRequest and not self:stopBackgroundAIForManualRequest() then
        notify(t(self, "graph_analyze_busy", "X-Ray is busy with another request. Try again shortly."))
        return false
    end

    local book_text = self:collectGraphAnalyzeBookText(ctx)
    local cache_notes = self:collectGraphAnalyzeCacheNotes(ctx)
    local prompt = self:buildGraphAnalyzePrompt(people, ctx, book_text, cache_notes)
    local request = helper:buildComprehensiveRequest(nil, nil, nil, prompt)
    if not request then
        notify(t(self, "graph_analyze_failed", "The relationship analysis could not be started."))
        return false
    end

    local DataStorage = require("datastorage")
    local job = {
        character = character,
        opts = opts,
        result_file = DataStorage:getSettingsDir() .. "/xray/graph_analyze_" .. tostring(os.time()) .. ".json",
    }
    job.pid = helper:makeRequestAsync(request, job.result_file)
    if not job.pid then
        notify(t(self, "graph_analyze_busy", "X-Ray is busy with another request. Try again shortly."))
        return false
    end
    self._graph_analyze_job = job
    job.message = InfoMessage:new{
        text = t(self, "graph_analyze_progress", "Analyzing relationships among known characters..."),
        modal = true,
    }
    UIManager:show(job.message)

    local started = os.time()
    local function poll()
        if job.cancelled or self.destroyed then return end
        local data, code, message = helper:checkAsyncResult(job.result_file, job.pid)
        if data == nil and os.difftime(os.time(), started) < REQUEST_TIMEOUT then
            job.timer = UIManager:scheduleIn(POLL_INTERVAL, poll) or poll
            return
        end
        if data ~= nil then job.pid, job.result_file = nil, nil end
        local keep_character, keep_opts = job.character, job.opts
        self:cancelGraphAnalyze()
        if data == nil then
            notify(t(self, "graph_analyze_failed", "The relationship analysis timed out."))
            return
        end
        if data == false then
            notify((t(self, "graph_analyze_error", "Relationship analysis failed: %s")):format(tostring(message or code or "error")))
            return
        end
        self:applyGraphAnalyzeResult(data, keep_character, keep_opts)
    end
    job.timer = UIManager:scheduleIn(POLL_INTERVAL, poll) or poll
    return true
end

function M:confirmGraphAnalyze(character, opts)
    local ConfirmBox = require("ui/widget/confirmbox")
    local graph, ctx, store = self:syncSeriesGraphFromBook()
    local people = self:collectGraphAnalyzePeople(graph, ctx, store)
    UIManager:show(ConfirmBox:new{
        text = (t(self, "graph_analyze_confirm",
            "Analyze relationships among %d known characters using the current X-Ray cache and text up to your reading position?")):format(#people),
        ok_text = t(self, "graph_analyze", "Analyze relationships"),
        ok_callback = function()
            self:startGraphAnalyze(character, opts)
        end,
    })
end

return M
