--[[
    xray_graph_ui.lua
    Richer character sheet actions, relationship list, and GEDCOM export/open/share.
]]

local UIManager = require("ui/uimanager")
local InfoMessage = require("ui/widget/infomessage")
local ButtonDialog = require("ui/widget/buttondialog")
local logger = require("logger")

local plugin_path = ((...) or ""):match("(.-)[^%.]+$") or ""
local SeriesGraph = require(plugin_path .. "xray_series_graph")
local Gedcom = require(plugin_path .. "xray_gedcom")
local SeriesManager = require(plugin_path .. "xray_seriesmanager")
local utils = require(plugin_path .. "xray_utils")

local M = {}

local function t(self, key, fallback)
    if self.loc and self.loc.t then
        local val = self.loc:t(key)
        if val and val ~= "" and val ~= key then return val end
    end
    return fallback
end

local function graph_store()
    return SeriesGraph:new()
end

function M:getSeriesGraphStore()
    if not self._series_graph_store then
        self._series_graph_store = graph_store()
    end
    return self._series_graph_store
end

function M:resolveSeriesGraphIdentity()
    local info
    if self.getCurrentSeriesInfo then
        info = self:getCurrentSeriesInfo()
    end
    if (not info or not info.slug) and self.series_manager and self.book_data then
        local props = self.ui and self.ui.document and self.ui.document.getProps and self.ui.document:getProps() or {}
        local title = utils.sanitizeMetadata and utils:sanitizeMetadata(props.title) or props.title
        local author = utils.sanitizeMetadata and utils:sanitizeMetadata(props.authors) or props.authors
        info = self.series_manager:getSeriesInfo(self.book_data, props, title, author)
    end
    if info and info.slug and info.slug ~= "" and info.slug ~= "series" then
        return info.slug, info.name or info.slug, tonumber(info.index) or tonumber(self.book_data and self.book_data.series_index) or 1
    end

    local title = (self.book_data and (self.book_data.series or self.book_data.title or self.book_data.book_title))
        or (self.ui and self.ui.document and self.ui.document.getProps and (self.ui.document:getProps() or {}).title)
        or "book"
    if type(title) == "table" then title = table.concat(title, " ") end
    local slug = SeriesManager:makeSlug(tostring(title or "book"))
    if slug == "" then slug = "book" end
    return slug, tostring(title), 1
end

function M:getSeriesGraphContext()
    local slug, name, index = self:resolveSeriesGraphIdentity()
    local page = self.getCurrentDocPage and self:getCurrentDocPage() or 1
    local chapter = self.getCurrentChapterIndex and self:getCurrentChapterIndex(page) or 1
    local full_book = self.ai_helper and self.ai_helper.settings and self.ai_helper.settings.spoiler_setting == "full_book"
    local ctx = {
        slug = slug,
        series_name = name,
        book_index = index,
        chapter_index = chapter,
        page = page,
        full_book = full_book and true or false,
    }
    if self.isPositionGateUnlocked then
        ctx.is_gate_unlocked = function(gate)
            return self:isPositionGateUnlocked(gate, chapter, page, { is_state_update = false })
        end
    end
    return ctx
end

function M:loadOrCreateSeriesGraph()
    local store = self:getSeriesGraphStore()
    local ctx = self:getSeriesGraphContext()
    local graph = store:load(ctx.slug) or store:emptyGraph(ctx.slug, ctx.series_name)
    graph.series_name = ctx.series_name or graph.series_name
    return graph, ctx, store
end

function M:resolvedCharacterForGraph(character)
    if not character then return nil end
    local copy = {
        name = (self.getDisplayName and self:getDisplayName(character)) or character.name,
        aliases = self.getUnlockedAliases and self:getUnlockedAliases(character) or character.aliases,
        role = character.role,
        status = character.status,
        gender = character.gender,
        occupation = character.occupation,
        description = character.description,
        visible_from = character.visible_from,
        states = character.states,
        graph_id = character.graph_id,
    }
    if self.resolveEntityState then
        local role, status, desc = self:resolveEntityState(character)
        copy.role = role or copy.role
        copy.status = status or copy.status
        copy.description = desc or copy.description
    end
    if self.resolveDescriptionForPage and (not copy.description or copy.description == "") then
        copy.description = self:resolveDescriptionForPage(character)
    end
    if self.resolveEntityDetail then
        copy.gender = self:resolveEntityDetail(character, "gender") or copy.gender
        copy.occupation = self:resolveEntityDetail(character, "occupation") or copy.occupation
    end
    return copy
end

function M:syncSeriesGraphFromBook()
    local graph, ctx, store = self:loadOrCreateSeriesGraph()
    local book_data = self.book_data or { characters = self.characters }
    if self.characters and (not book_data.characters or #book_data.characters == 0) then
        book_data = { characters = self.characters }
    end

    local feed = { characters = {} }
    for _, character in ipairs((book_data and book_data.characters) or self.characters or {}) do
        local visible = true
        if self.isEntityVisibleAtCurrentPosition and not ctx.full_book then
            visible = self:isEntityVisibleAtCurrentPosition(character)
        end
        if visible then
            table.insert(feed.characters, self:resolvedCharacterForGraph(character))
        end
    end

    store:feedFromBook(graph, feed, ctx)
    store:save(ctx.slug, graph)
    self._series_graph = graph
    self._series_graph_ctx = ctx
    return graph, ctx, store
end

function M:ensureSeriesGraphPerson(character)
    local graph, ctx, store = self:syncSeriesGraphFromBook()
    local resolved = self:resolvedCharacterForGraph(character)
    local person = store:findPersonForCharacter(graph, resolved or character)
    if not person and resolved then
        person = store:upsertCharacter(graph, resolved, ctx)
        store:save(ctx.slug, graph)
    end
    return person, graph, ctx, store
end

function M:characterGraphSummary(character)
    local ok, summary = pcall(function()
        local person, graph, ctx, store = self:ensureSeriesGraphPerson(character)
        if not person then return nil end
        local rels = store:listRelations(graph, person.id, ctx)
        local bits = {}
        if person.occupation and person.occupation ~= "" then table.insert(bits, person.occupation) end
        if person.gender and person.gender ~= "" then table.insert(bits, person.gender) end
        if person.role and person.role ~= "" then table.insert(bits, person.role) end
        local rel_label = t(self, "graph_relations_count", "%d relationship(s)")
        table.insert(bits, rel_label:format(#rels))
        return table.concat(bits, " | ")
    end)
    if ok then return summary end
    logger.warn("XRayPlugin: characterGraphSummary failed:", summary)
    return nil
end

function M:addCharacterGraphButtons(action_btns, character, opts)
    if not action_btns or not character then return end
    table.insert(action_btns, {
        text = t(self, "graph_relationships", "Relationships"),
        callback = function()
            if self.active_details_dialog then
                UIManager:close(self.active_details_dialog)
                self.active_details_dialog = nil
            end
            UIManager:nextTick(function()
                self:showCharacterRelationships(character, opts)
            end)
        end,
    })
    table.insert(action_btns, {
        text = t(self, "graph_analyze", "Analyze relationships"),
        callback = function()
            if self.active_details_dialog then
                UIManager:close(self.active_details_dialog)
                self.active_details_dialog = nil
            end
            UIManager:nextTick(function()
                if self.confirmGraphAnalyze then
                    self:confirmGraphAnalyze(character, opts)
                end
            end)
        end,
    })
    table.insert(action_btns, {
        text = t(self, "graph_character_map", "Character map"),
        callback = function()
            if self.active_details_dialog then
                UIManager:close(self.active_details_dialog)
                self.active_details_dialog = nil
            end
            UIManager:nextTick(function()
                self:exportAndOpenCharacterMap()
            end)
        end,
    })
end

local function role_label(self, row)
    if row.kind == "asso" then
        if row.outgoing then
            return (t(self, "graph_asso_out", "%s of")):format(row.role)
        end
        return (t(self, "graph_asso_in", "linked as %s")):format(row.role)
    end
    if row.role == "spouse" then return t(self, "graph_role_spouse", "Spouse") end
    if row.role == "parent" then return t(self, "graph_role_parent", "Parent") end
    if row.role == "child" then return t(self, "graph_role_child", "Child") end
    if row.role == "sibling" then return t(self, "graph_role_sibling", "Sibling") end
    return row.role or "?"
end

function M:showCharacterRelationships(character, opts)
    local person, graph, ctx, store = self:ensureSeriesGraphPerson(character)
    if not person then
        UIManager:show(InfoMessage:new{ text = t(self, "graph_no_person", "This character is not in the series graph yet."), timeout = 3 })
        return
    end

    local rels = store:listRelations(graph, person.id, ctx)
    local Menu = require("ui/widget/menu")
    local items = {}
    local header = (t(self, "graph_sheet_header", "%s — %s")):format(person.name or "?", ctx.series_name or "")
    table.insert(items, {
        text = t(self, "graph_add_relation", "Add relationship…"),
        callback = function()
            if self.active_graph_menu then UIManager:close(self.active_graph_menu) end
            self.active_graph_menu = nil
            self:showAddRelationshipDialog(character, person, graph, ctx, store, opts)
        end,
    })
    table.insert(items, {
        text = t(self, "graph_analyze", "Analyze relationships"),
        callback = function()
            if self.active_graph_menu then UIManager:close(self.active_graph_menu) end
            self.active_graph_menu = nil
            if self.confirmGraphAnalyze then
                self:confirmGraphAnalyze(character, opts)
            end
        end,
    })
    table.insert(items, {
        text = t(self, "graph_export_map", "Export / open character map"),
        callback = function()
            if self.active_graph_menu then UIManager:close(self.active_graph_menu) end
            self.active_graph_menu = nil
            self:exportAndOpenCharacterMap()
        end,
    })
    table.insert(items, {
        text = t(self, "graph_import_map", "Import character map / GEDCOM"),
        callback = function()
            if self.active_graph_menu then UIManager:close(self.active_graph_menu) end
            self.active_graph_menu = nil
            self:importCharacterMapGedcom()
        end,
    })

    if #rels == 0 then
        table.insert(items, {
            text = t(self, "graph_no_relations", "No relationships recorded at this point."),
            enabled = false,
        })
    else
        for _, row in ipairs(rels) do
            local other = graph.people[row.other_id]
            local other_name = other and other.name or row.other_id
            local label = role_label(self, row) .. ": " .. other_name
            table.insert(items, {
                text = label,
                callback = function()
                    local target_char = self:findBookCharacterForPerson(other)
                    if self.active_graph_menu then UIManager:close(self.active_graph_menu) end
                    self.active_graph_menu = nil
                    if target_char and self.showCharacterDetails then
                        self:showCharacterDetails(target_char, opts)
                    else
                        UIManager:show(InfoMessage:new{
                            text = t(self, "graph_person_not_in_book", "%s is in the series graph but not in this book's X-Ray list."):format(other_name),
                            timeout = 3,
                        })
                    end
                end,
                hold_callback = function()
                    if row.kind == "asso" and row.outgoing then
                        store:removeAssociation(graph, person.id, row.other_id, row.role)
                        store:save(ctx.slug, graph)
                        if self.active_graph_menu then UIManager:close(self.active_graph_menu) end
                        self.active_graph_menu = nil
                        self:showCharacterRelationships(character, opts)
                    end
                end,
            })
        end
    end

    self.active_graph_menu = Menu:new{
        title = header,
        item_table = items,
        is_borderless = true,
        is_popout = false,
        title_bar_fm_style = true,
        onMenuHold = function(_, item)
            if item and item.hold_callback then item.hold_callback() end
        end,
        close_callback = function()
            self.active_graph_menu = nil
        end,
    }
    UIManager:show(self.active_graph_menu)
end

function M:findBookCharacterForPerson(person)
    if not person then return nil end
    local lists = { self.characters, self.book_data and self.book_data.characters }
    local names = {}
    names[tostring(person.name or ""):lower()] = true
    for _, alias in ipairs(person.aliases or {}) do
        names[tostring(alias):lower()] = true
    end
    for _, list in ipairs(lists) do
        for _, character in ipairs(list or {}) do
            if character.graph_id and character.graph_id == person.id then return character end
            if names[tostring(character.name or ""):lower()] then return character end
            for _, alias in ipairs(character.aliases or {}) do
                if names[tostring(alias):lower()] then return character end
            end
        end
    end
    return nil
end

function M:showAddRelationshipDialog(character, person, graph, ctx, store, opts)
    local others = {}
    for _, other in ipairs(store:visiblePeople(graph, ctx)) do
        if other.id ~= person.id then table.insert(others, other) end
    end
    if #others == 0 then
        UIManager:show(InfoMessage:new{ text = t(self, "graph_need_other_person", "Add another visible character before creating a relationship."), timeout = 3 })
        return
    end

    local Menu = require("ui/widget/menu")
    local items = {}
    for _, other in ipairs(others) do
        table.insert(items, {
            text = other.name,
            callback = function()
                if self.active_graph_pick then UIManager:close(self.active_graph_pick) end
                self.active_graph_pick = nil
                self:showRelationshipTypeDialog(character, person, other, graph, ctx, store, opts)
            end,
        })
    end
    self.active_graph_pick = Menu:new{
        title = t(self, "graph_pick_person", "Related character"),
        item_table = items,
        is_borderless = true,
        title_bar_fm_style = true,
        close_callback = function() self.active_graph_pick = nil end,
    }
    UIManager:show(self.active_graph_pick)
end

function M:showRelationshipTypeDialog(character, person, other, graph, ctx, store, opts)
    local dialog
    dialog = ButtonDialog:new{
        title = (t(self, "graph_pick_type", "How is %s related to %s?")):format(person.name, other.name),
        buttons = {
            {{
                text = t(self, "graph_role_spouse", "Spouse"),
                callback = function()
                    UIManager:close(dialog)
                    store:addSpouse(graph, person.id, other.id, ctx)
                    store:save(ctx.slug, graph)
                    self:showCharacterRelationships(character, opts)
                end,
            }},
            {{
                text = t(self, "graph_add_as_parent", "Other is parent"),
                callback = function()
                    UIManager:close(dialog)
                    store:addParentChild(graph, other.id, person.id, ctx)
                    store:save(ctx.slug, graph)
                    self:showCharacterRelationships(character, opts)
                end,
            }},
            {{
                text = t(self, "graph_add_as_child", "Other is child"),
                callback = function()
                    UIManager:close(dialog)
                    store:addParentChild(graph, person.id, other.id, ctx)
                    store:save(ctx.slug, graph)
                    self:showCharacterRelationships(character, opts)
                end,
            }},
            {{
                text = t(self, "graph_add_asso", "Other link (ally, rival…)"),
                callback = function()
                    UIManager:close(dialog)
                    self:promptAssociationLabel(character, person, other, graph, ctx, store, opts)
                end,
            }},
            {{
                text = t(self, "cancel", "Cancel"),
                callback = function()
                    UIManager:close(dialog)
                    self:showCharacterRelationships(character, opts)
                end,
            }},
        },
    }
    UIManager:show(dialog)
end

function M:promptAssociationLabel(character, person, other, graph, ctx, store, opts)
    local InputDialog = require("ui/widget/inputdialog")
    local dialog
    dialog = InputDialog:new{
        title = (t(self, "graph_asso_prompt", "%s is … of %s")):format(person.name, other.name),
        input = "",
        input_hint = t(self, "graph_asso_hint", "Ally, Rival, Mentor…"),
        buttons = {{
            {
                text = t(self, "cancel", "Cancel"),
                callback = function()
                    UIManager:close(dialog)
                    self:showCharacterRelationships(character, opts)
                end,
            },
            {
                text = t(self, "save", "Save"),
                is_enter_default = true,
                callback = function()
                    local rela = dialog:getInputText()
                    UIManager:close(dialog)
                    if rela and rela ~= "" then
                        store:addAssociation(graph, person.id, other.id, rela, nil, ctx)
                        store:save(ctx.slug, graph)
                    end
                    self:showCharacterRelationships(character, opts)
                end,
            },
        }},
    }
    UIManager:show(dialog)
    if dialog.onShowKeyboard then dialog:onShowKeyboard() end
end

function M:sharePathHint(path)
    local extra = {}
    local candidates = {
        "/sdcard/Download",
        "/sdcard/downloads",
        "/storage/emulated/0/Download",
    }
    for _, dir in ipairs(candidates) do
        local attr_ok = false
        local f = io.open(dir .. "/.", "r")
        if f then f:close(); attr_ok = true end
        if not attr_ok then
            local probe = io.open(dir, "r")
            if probe then probe:close(); attr_ok = true end
        end
        -- Directory existence: try creating a file listing via opening a dummy write is too invasive.
        local listed = io.popen and io.popen('test -d "' .. dir .. '" && echo yes')
        if listed then
            local ans = listed:read("*l")
            listed:close()
            if ans == "yes" then
                local dest = dir .. "/" .. (path:match("([^/]+)$") or "xray-series.ged")
                local src = io.open(path, "r")
                if src then
                    local data = src:read("*a")
                    src:close()
                    local out = io.open(dest, "w")
                    if out then
                        out:write(data)
                        out:close()
                        table.insert(extra, dest)
                    end
                end
                break
            end
        end
    end
    return extra[1]
end

function M:exportSeriesGedcom()
    local graph, ctx, store = self:syncSeriesGraphFromBook()
    local snap = store:snapshotAt(graph, ctx)
    local path = store:getExportPath(ctx.slug)
    store:ensureDirectory(path)
    local lang = self.loc and self.loc.getLanguage and self.loc:getLanguage() or "en"
    local mention = (lang == "fr") and "Première mention" or "First mention"
    local note = string.format("X-Ray snapshot at book %s, chapter %s. Spoiler-gated facts after this point are omitted.",
        tostring(ctx.book_index or 1), tostring(ctx.chapter_index or 1))
    local ok, err = Gedcom.writeFile(path, snap, {
        source = ctx.series_name or ctx.slug,
        first_mention_type = mention,
        note = note,
    })
    if not ok then
        return nil, err or "write failed"
    end
    local shared = self:sharePathHint(path)
    return path, nil, shared, ctx
end

function M:canOpenCharacterMapSite()
    local ok, Device = pcall(require, "device")
    if ok and Device and Device.canOpenLink and Device:canOpenLink() then
        return true, Device
    end
    return false, ok and Device or nil
end

function M:exportAndOpenCharacterMap()
    local path, err, shared = self:exportSeriesGedcom()
    if not path then
        UIManager:show(InfoMessage:new{
            text = (t(self, "graph_export_failed", "Could not export the GEDCOM file: %s")):format(tostring(err)),
            timeout = 4,
        })
        return
    end

    local display_path = shared or path
    local can_open, Device = self:canOpenCharacterMapSite()
    local site = SeriesGraph.SITE_URL
    local instructions
    if can_open then
        instructions = t(self, "graph_open_instructions",
            "A GEDCOM snapshot of the series at your current reading position was saved to:\n%s\n\nThe character-map website cannot load a file from this e-reader automatically. After the site opens, use the file picker and choose that .ged file.")
        instructions = instructions:format(display_path)
    else
        instructions = t(self, "graph_share_instructions",
            "A GEDCOM snapshot of the series at your current reading position was saved to:\n%s\n\nThis device cannot open a browser from KOReader. Copy the file to a phone or computer, open:\n%s\nand load the .ged with the file picker.")
        instructions = instructions:format(display_path, site)
    end

    local dialog
    local buttons = {}
    if can_open then
        table.insert(buttons, {{
            text = t(self, "graph_open_site", "Open character map site"),
            callback = function()
                UIManager:close(dialog)
                pcall(function() Device:openLink(site) end)
                UIManager:show(InfoMessage:new{ text = instructions, timeout = 8 })
            end,
        }})
    end
    table.insert(buttons, {{
        text = t(self, "close", "Close"),
        callback = function() UIManager:close(dialog) end,
    }})

    dialog = ButtonDialog:new{
        title = instructions,
        buttons = buttons,
    }
    UIManager:show(dialog)
end

function M:gedcomSearchPaths()
    local DataStorage = require("datastorage")
    local settings = DataStorage:getSettingsDir()
    local slug = select(1, self:resolveSeriesGraphIdentity())
    local paths = {
        settings .. "/xray/series",
        settings .. "/xray/series/ged",
        settings .. "/xray",
        "/sdcard/Download",
        "/sdcard/downloads",
        "/storage/emulated/0/Download",
    }
    if slug and slug ~= "" then
        table.insert(paths, 1, settings .. "/xray/series/" .. slug)
    end
    return paths
end

function M:findDefaultGedcomFile()
    local preferred = {}
    for _, dir in ipairs(self:gedcomSearchPaths()) do
        local listed = io.popen and io.popen('ls -1 "' .. dir .. '" 2>/dev/null')
        if listed then
            for name in listed:lines() do
                if tostring(name):lower():match("%.ged$") then
                    table.insert(preferred, dir .. "/" .. name)
                end
            end
            listed:close()
        end
        local nested = io.popen and io.popen('ls -1 "' .. dir .. '/le-roi-de-fer" 2>/dev/null')
        if nested then
            for name in nested:lines() do
                if tostring(name):lower():match("%.ged$") then
                    table.insert(preferred, dir .. "/le-roi-de-fer/" .. name)
                end
            end
            nested:close()
        end
    end
    table.sort(preferred, function(a, b)
        local ca = Gedcom.chapterFromPath(a) or 0
        local cb = Gedcom.chapterFromPath(b) or 0
        if ca ~= cb then return ca > cb end
        return a > b
    end)
    return preferred[1], preferred
end

function M:applyImportedGraphToBookCache(graph, store)
    local changed = false
    local lists = { self.characters, self.book_data and self.book_data.characters }
    for _, list in ipairs(lists) do
        for _, character in ipairs(list or {}) do
            local person = store:findPersonForCharacter(graph, character)
            if person then
                if character.graph_id ~= person.id then
                    character.graph_id = person.id
                    changed = true
                end
                if (not character.occupation or character.occupation == "" or character.occupation == "---")
                    and person.occupation and person.occupation ~= "" then
                    character.occupation = person.occupation
                    changed = true
                end
                if (not character.gender or character.gender == "" or character.gender == "---")
                    and person.gender and person.gender ~= "" then
                    character.gender = person.gender
                    changed = true
                end
                if (not character.description or character.description == "" or character.description == "---")
                    and person.description and person.description ~= "" then
                    character.description = person.description
                    changed = true
                end
            end
        end
    end
    if changed and self.saveCurrentBookCache and self.book_data then
        self:saveCurrentBookCache(self.book_data)
    end
    return changed
end

function M:importGedcomFile(path, opts)
    opts = opts or {}
    if not path or path == "" then return nil, "missing path" end
    local snapshots = Gedcom.listChapterSnapshots(path)
    local parsed_list = {}
    local latest
    for _, snap_path in ipairs(snapshots) do
        local parsed, err = Gedcom.parseFile(snap_path)
        if not parsed then return nil, err or ("cannot parse " .. snap_path) end
        parsed.chapter_index = parsed.chapter_index or Gedcom.chapterFromPath(snap_path)
        table.insert(parsed_list, parsed)
        latest = parsed
    end
    if not latest then
        latest = select(1, Gedcom.parseFile(path))
        if not latest then return nil, "cannot parse GEDCOM" end
        parsed_list = { latest }
    end

    local graph, ctx, store = self:syncSeriesGraphFromBook()
    local book_index = tonumber(opts.book_index) or 1
    local first_seen = store:firstSeenFromSnapshots(parsed_list)
    local import_ctx = {
        slug = ctx.slug,
        series_name = ctx.series_name,
        book_index = book_index,
        import_chapter = latest.chapter_index or Gedcom.chapterFromPath(path) or 1,
        first_seen = first_seen,
    }
    local stats
    graph, stats = store:importParsedGedcom(graph, latest, import_ctx)
    graph.gedcom_coverage = {
        book_index = book_index,
        through_chapter = import_ctx.import_chapter,
        path = path,
    }
    store:save(ctx.slug, graph)
    self._series_graph = graph
    self._series_graph_ctx = ctx
    self:applyImportedGraphToBookCache(graph, store)
    stats = stats or {}
    stats.path = path
    stats.people = 0
    for _ in pairs(latest.people or {}) do stats.people = stats.people + 1 end
    stats.family_count = 0
    for _ in pairs(latest.families or {}) do stats.family_count = stats.family_count + 1 end
    stats.association_count = #(latest.associations or {})
    return stats
end

function M:finishGedcomImport(path)
    local book_index = 1
    local lower = tostring(path or ""):lower()
    if not (lower:find("le-roi-de-fer", 1, true) or lower:find("roi de fer", 1, true) or lower:find("roi_de_fer", 1, true)) then
        local _, _, current_index = self:resolveSeriesGraphIdentity()
        book_index = tonumber(current_index) or 1
    end
    local stats, err = self:importGedcomFile(path, { book_index = book_index })
    if not stats then
        UIManager:show(InfoMessage:new{
            text = (t(self, "graph_import_failed", "Could not import the GEDCOM file: %s")):format(tostring(err)),
            timeout = 4,
        })
        return
    end
    UIManager:show(InfoMessage:new{
        text = (t(self, "graph_import_done", "Imported %d people, %d families, %d associations.")):format(
            stats.people or 0, stats.family_count or 0, stats.association_count or 0),
        timeout = 5,
    })
end

function M:importCharacterMapGedcom()
    local default_path, found = self:findDefaultGedcomFile()
    local PathChooser = nil
    local ok_pc, pc = pcall(require, "ui/widget/pathchooser")
    if ok_pc then PathChooser = pc end

    local function choose_file()
        if not PathChooser then
            if default_path then
                self:finishGedcomImport(default_path)
            else
                UIManager:show(InfoMessage:new{
                    text = t(self, "graph_import_none", "No GEDCOM file found. Copy a .ged file to the device and try again."),
                    timeout = 4,
                })
            end
            return
        end
        local start_dir = default_path and default_path:match("^(.*)/[^/]+$") or (self:gedcomSearchPaths()[1])
        UIManager:show(PathChooser:new{
            title = t(self, "graph_import_pick", "Choose a GEDCOM file"),
            path = start_dir,
            select_directory = false,
            file_filter = function(filename)
                return tostring(filename or ""):lower():match("%.ged$") ~= nil
            end,
            onConfirm = function(chosen)
                self:finishGedcomImport(chosen)
            end,
        })
    end

    if default_path and found and #found > 0 then
        local dialog
        dialog = ButtonDialog:new{
            title = t(self, "graph_import_map", "Import character map / GEDCOM"),
            buttons = {
                {{
                    text = (t(self, "graph_import_found", "Import %s")):format(default_path:match("([^/]+)$") or default_path),
                    callback = function()
                        UIManager:close(dialog)
                        self:finishGedcomImport(default_path)
                    end,
                }},
                {{
                    text = t(self, "graph_import_pick", "Choose a GEDCOM file"),
                    callback = function()
                        UIManager:close(dialog)
                        choose_file()
                    end,
                }},
                {{
                    text = t(self, "cancel", "Cancel"),
                    callback = function() UIManager:close(dialog) end,
                }},
            },
        }
        UIManager:show(dialog)
        return
    end
    choose_file()
end

function M:clearSeriesGraphCache()
    self._series_graph = nil
    self._series_graph_ctx = nil
end

return M
