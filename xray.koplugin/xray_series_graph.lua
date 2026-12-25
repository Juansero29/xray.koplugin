--[[
    xray_series_graph.lua
    Series-level character graph inspired by GEDCOM (INDI / FAM / ASSO).
    Runtime store is a Lua table under settings/xray/series/<slug>.graph.lua.
    .ged files are import/export snapshots of that graph.
]]

local logger = require("logger")
local DataStorage = require("datastorage")

local plugin_path = ((...) or ""):match("(.-)[^%.]+$") or ""
local SeriesManager = require(plugin_path .. "xray_seriesmanager")
local utils = require(plugin_path .. "xray_utils")

local SeriesGraph = {}

SeriesGraph.VERSION = 1
SeriesGraph.SITE_URL = "https://juansero29.github.io/gedcom_character_map_graphs/public/index.html"

local function trim(s)
    if type(s) ~= "string" then return "" end
    return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

local ACCENT_FOLD = {
    ["à"] = "a", ["á"] = "a", ["â"] = "a", ["ã"] = "a", ["ä"] = "a", ["å"] = "a",
    ["À"] = "a", ["Á"] = "a", ["Â"] = "a", ["Ã"] = "a", ["Ä"] = "a", ["Å"] = "a",
    ["è"] = "e", ["é"] = "e", ["ê"] = "e", ["ë"] = "e",
    ["È"] = "e", ["É"] = "e", ["Ê"] = "e", ["Ë"] = "e",
    ["ì"] = "i", ["í"] = "i", ["î"] = "i", ["ï"] = "i",
    ["Ì"] = "i", ["Í"] = "i", ["Î"] = "i", ["Ï"] = "i",
    ["ò"] = "o", ["ó"] = "o", ["ô"] = "o", ["õ"] = "o", ["ö"] = "o",
    ["Ò"] = "o", ["Ó"] = "o", ["Ô"] = "o", ["Õ"] = "o", ["Ö"] = "o",
    ["ù"] = "u", ["ú"] = "u", ["û"] = "u", ["ü"] = "u",
    ["Ù"] = "u", ["Ú"] = "u", ["Û"] = "u", ["Ü"] = "u",
    ["ý"] = "y", ["ÿ"] = "y", ["Ý"] = "y",
    ["ç"] = "c", ["Ç"] = "c", ["ñ"] = "n", ["Ñ"] = "n",
    ["œ"] = "oe", ["Œ"] = "oe", ["æ"] = "ae", ["Æ"] = "ae",
}

local function norm(s)
    s = trim(s)
    s = s:gsub("’", "'"):gsub("‘", "'"):gsub("`", "'"):gsub("´", "'"):gsub("ʼ", "'")
    for accent, plain in pairs(ACCENT_FOLD) do
        s = s:gsub(accent, plain)
    end
    s = s:lower()
    s = s:gsub("%s+", " ")
    return s
end

local function present(val)
    if type(val) ~= "string" then return false end
    local t = trim(val)
    return t ~= "" and t ~= "---" and t:lower() ~= "unknown" and t:lower() ~= "inconnu"
end

local function copy_list(src)
    local out = {}
    if type(src) ~= "table" then return out end
    for _, v in ipairs(src) do
        if type(v) == "string" and trim(v) ~= "" then
            table.insert(out, v)
        end
    end
    return out
end

local function add_unique(list, value)
    if not present(value) then return end
    local key = norm(value)
    for _, existing in ipairs(list) do
        if norm(existing) == key then return end
    end
    table.insert(list, value)
end

local function copy_gate(gate)
    if type(gate) ~= "table" then return nil end
    local out = {}
    for _, k in ipairs({ "book_index", "chapter_index", "page", "page_hint", "chapter_pct", "ch_start_page", "ch_end_page" }) do
        if gate[k] ~= nil then out[k] = gate[k] end
    end
    if next(out) == nil then return nil end
    return out
end

local function earlier_gate(a, b)
    if not a then return copy_gate(b) end
    if not b then return copy_gate(a) end
    local ab = tonumber(a.book_index) or 0
    local bb = tonumber(b.book_index) or 0
    if ab ~= bb then
        if ab < bb then return copy_gate(a) else return copy_gate(b) end
    end
    local ac = tonumber(a.chapter_index) or 0
    local bc = tonumber(b.chapter_index) or 0
    if ac ~= bc then
        if ac < bc then return copy_gate(a) else return copy_gate(b) end
    end
    local ap = tonumber(a.page_hint or a.page) or 0
    local bp = tonumber(b.page_hint or b.page) or 0
    if ap <= bp then return copy_gate(a) else return copy_gate(b) end
end

function SeriesGraph:new(o)
    o = o or {}
    setmetatable(o, self)
    self.__index = self
    return o
end

function SeriesGraph:getGraphPath(slug)
    if not slug or slug == "" then return nil end
    return DataStorage:getSettingsDir() .. "/xray/series/" .. slug .. ".graph.lua"
end

function SeriesGraph:getExportPath(slug)
    if not slug or slug == "" then return nil end
    return DataStorage:getSettingsDir() .. "/xray/series/" .. slug .. ".ged"
end

function SeriesGraph:ensureDirectory(path)
    if SeriesManager.ensureDirectory then
        return SeriesManager:ensureDirectory(path)
    end
    return true
end

function SeriesGraph:emptyGraph(slug, series_name)
    return {
        graph_version = self.VERSION,
        series_slug = slug or "",
        series_name = series_name or slug or "",
        next_indi = 1,
        next_fam = 1,
        people = {},
        families = {},
        associations = {},
        updated_at = os.time(),
    }
end

function SeriesGraph:load(slug)
    local path = self:getGraphPath(slug)
    if not path then return nil end
    local f = io.open(path, "r")
    if not f then return nil end
    f:close()
    local ok, data = pcall(dofile, path)
    if ok and type(data) == "table" and type(data.people) == "table" then
        data.families = data.families or {}
        data.associations = data.associations or {}
        data.next_indi = tonumber(data.next_indi) or 1
        data.next_fam = tonumber(data.next_fam) or 1
        data.graph_version = data.graph_version or self.VERSION
        return data
    end
    logger.warn("SeriesGraph: failed to load graph:", path)
    return nil
end

function SeriesGraph:save(slug, graph)
    if not slug or type(graph) ~= "table" then return false end
    local path = self:getGraphPath(slug)
    if not path then return false end
    if not self:ensureDirectory(path) then return false end

    graph.graph_version = self.VERSION
    graph.series_slug = slug
    graph.updated_at = os.time()

    local chunks = { "-- X-Ray Series Character Graph v" .. tostring(self.VERSION) .. "\nreturn " }
    local function serialize(obj, indent, seen)
        seen = seen or {}
        local t = type(obj)
        if t == "table" then
            if seen[obj] then
                table.insert(chunks, "{}")
                return
            end
            seen[obj] = true
            table.insert(chunks, "{\n")
            local child = indent .. "  "
            for k, v in pairs(obj) do
                if type(v) ~= "function" and type(v) ~= "userdata" and (type(k) ~= "string" or k:sub(1, 1) ~= "_") then
                    table.insert(chunks, child)
                    if type(k) == "string" and k:match("^[%a_][%w_]*$") then
                        table.insert(chunks, k)
                        table.insert(chunks, " = ")
                    elseif type(k) == "string" then
                        table.insert(chunks, "[")
                        table.insert(chunks, string.format("%q", k))
                        table.insert(chunks, "] = ")
                    else
                        table.insert(chunks, "[")
                        table.insert(chunks, tostring(k))
                        table.insert(chunks, "] = ")
                    end
                    serialize(v, child, seen)
                    table.insert(chunks, ",\n")
                end
            end
            table.insert(chunks, indent)
            table.insert(chunks, "}")
        elseif t == "string" then
            table.insert(chunks, string.format("%q", obj))
        elseif t == "number" or t == "boolean" then
            table.insert(chunks, tostring(obj))
        else
            table.insert(chunks, "nil")
        end
    end
    serialize(graph, "", {})
    table.insert(chunks, "\n")
    local content = table.concat(chunks)

    if utils and utils.atomicWriteFile then
        local ok = utils:atomicWriteFile(path, content)
        return ok and true or false
    end

    local tmp = path .. ".tmp"
    local f = io.open(tmp, "w")
    if not f then return false end
    f:write(content)
    f:close()
    pcall(os.remove, path)
    local ok = os.rename(tmp, path)
    if not ok then pcall(os.remove, tmp) end
    return ok and true or false
end

function SeriesGraph:nextIndiId(graph)
    local n = tonumber(graph.next_indi) or 1
    local id = string.format("I%04d", n)
    while graph.people[id] do
        n = n + 1
        id = string.format("I%04d", n)
    end
    graph.next_indi = n + 1
    return id
end

function SeriesGraph:nextFamId(graph)
    local n = tonumber(graph.next_fam) or 1
    local id = string.format("F%04d", n)
    while graph.families[id] do
        n = n + 1
        id = string.format("F%04d", n)
    end
    graph.next_fam = n + 1
    return id
end

function SeriesGraph:personNames(person)
    local names = {}
    if not person then return names end
    add_unique(names, person.name)
    for _, alias in ipairs(person.aliases or {}) do
        add_unique(names, alias)
    end
    return names
end

function SeriesGraph:findPersonByName(graph, name)
    if not graph or not present(name) then return nil end
    local key = norm(name)
    for _, person in pairs(graph.people or {}) do
        for _, n in ipairs(self:personNames(person)) do
            if norm(n) == key then return person end
        end
    end
    return nil
end

function SeriesGraph:resolvePersonRef(graph, ref)
    if not graph or ref == nil then return nil end
    if type(ref) == "table" then
        if ref.id and graph.people[ref.id] then return graph.people[ref.id] end
        return self:findPersonForCharacter(graph, ref)
    end
    ref = trim(tostring(ref))
    if ref == "" then return nil end
    if graph.people[ref] then return graph.people[ref] end
    return self:findPersonByName(graph, ref)
end

function SeriesGraph:findPersonForCharacter(graph, character)
    if not graph or not character then return nil end
    if character.graph_id and graph.people[character.graph_id] then
        return graph.people[character.graph_id]
    end
    local found = self:findPersonByName(graph, character.name)
    if found then return found end
    for _, alias in ipairs(character.aliases or {}) do
        found = self:findPersonByName(graph, alias)
        if found then return found end
    end
    return nil
end

local function mapSex(gender)
    if not present(gender) then return nil end
    local g = norm(gender)
    -- Check female first: "female" contains "male".
    if g == "f" or g == "female" or g == "woman" or g == "femme" or g == "féminin"
        or g == "feminin" or g == "femenino" or g:find("female", 1, true)
        or g:find("femme", 1, true) or g:find("fém", 1, true) or g:find("femin", 1, true) then
        return "F"
    end
    if g == "m" or g == "male" or g == "man" or g == "homme" or g == "masculin"
        or g == "masculino" or g:find("male", 1, true) or g:find("homme", 1, true)
        or g:find("mascul", 1, true) then
        return "M"
    end
    return nil
end

SeriesGraph.mapSex = mapSex

local function mergeField(person, field, value)
    if present(value) and (not present(person[field]) or person[field] == "---") then
        person[field] = trim(value)
        return true
    end
    if present(value) and person[field] ~= trim(value) and field == "description" then
        -- Keep the longer spoiler-safe description already stored; callers pass T-resolved text.
        if #trim(value) > #(person[field] or "") then
            person[field] = trim(value)
            return true
        end
    end
    return false
end

function SeriesGraph:upsertCharacter(graph, character, ctx)
    ctx = ctx or {}
    if not graph or not character or not present(character.name) then return nil, false end

    local person = self:findPersonForCharacter(graph, character)
    local created = false
    if not person then
        local id = self:nextIndiId(graph)
        person = {
            id = id,
            name = trim(character.name),
            aliases = {},
            books = {},
        }
        graph.people[id] = person
        created = true
    end

    if present(character.name) and #trim(character.name) > #(person.name or "") then
        add_unique(person.aliases, person.name)
        person.name = trim(character.name)
    elseif present(character.name) and norm(character.name) ~= norm(person.name) then
        add_unique(person.aliases, character.name)
    end

    for _, alias in ipairs(character.aliases or {}) do
        if present(alias) and norm(alias) ~= norm(person.name) then
            add_unique(person.aliases, alias)
        end
    end

    mergeField(person, "role", character.role)
    mergeField(person, "status", character.status)
    mergeField(person, "gender", character.gender)
    mergeField(person, "occupation", character.occupation)
    mergeField(person, "description", character.description or character.biography)
    local sex = mapSex(character.gender or person.gender)
    if sex then person.sex = sex end

    if type(character.states) == "table" and #character.states > 0 then
        person.states = person.states or {}
        -- Keep a compact copy of chapter-gated states for later T resolution.
        if #person.states == 0 then
            for _, st in ipairs(character.states) do
                if type(st) == "table" then
                    table.insert(person.states, {
                        chapter_index = st.chapter_index,
                        page_hint = st.page_hint or st.page,
                        chapter_pct = st.chapter_pct,
                        role = st.role,
                        status = st.status,
                        description = st.description or st.biography,
                        book_index = ctx.book_index,
                    })
                end
            end
        end
    end

    local gate = copy_gate(character.visible_from) or {}
    if ctx.book_index then gate.book_index = gate.book_index or ctx.book_index end
    if ctx.chapter_index and not gate.chapter_index then gate.chapter_index = ctx.chapter_index end
    if next(gate) ~= nil then
        person.visible_from = earlier_gate(person.visible_from, gate)
    elseif ctx.book_index and not person.visible_from then
        person.visible_from = { book_index = ctx.book_index }
    end

    if ctx.book_index then
        person.books = person.books or {}
        local seen = false
        for _, b in ipairs(person.books) do
            if tonumber(b) == tonumber(ctx.book_index) then seen = true; break end
        end
        if not seen then table.insert(person.books, ctx.book_index) end
    end

    character.graph_id = person.id
    return person, created
end

function SeriesGraph:feedFromBook(graph, book_data, ctx)
    ctx = ctx or {}
    graph = graph or self:emptyGraph(ctx.slug, ctx.series_name)
    if type(book_data) ~= "table" then return graph, 0 end
    local added = 0
    for _, character in ipairs(book_data.characters or {}) do
        local _, created = self:upsertCharacter(graph, character, ctx)
        if created then added = added + 1 end
    end
    return graph, added
end

function SeriesGraph:isGateVisible(gate, ctx)
    ctx = ctx or {}
    if ctx.full_book then return true end
    if type(gate) ~= "table" then return true end

    local g_book = tonumber(gate.book_index)
    local c_book = tonumber(ctx.book_index)
    if g_book and c_book then
        if c_book < g_book then return false end
        if c_book > g_book then return true end
    end

    if ctx.is_gate_unlocked then
        return ctx.is_gate_unlocked(gate) and true or false
    end

    local g_chap = tonumber(gate.chapter_index)
    local c_chap = tonumber(ctx.chapter_index)
    if g_chap and c_chap then
        if c_chap < g_chap then return false end
        if c_chap > g_chap then return true end
    end

    local p_hint = tonumber(gate.page_hint or gate.page)
    local c_page = tonumber(ctx.page)
    if p_hint and c_page then
        return c_page >= p_hint
    end
    return true
end

function SeriesGraph:isPersonVisible(person, ctx)
    if not person then return false end
    return self:isGateVisible(person.visible_from, ctx)
end

function SeriesGraph:resolvePersonAt(person, ctx)
    if not person then return nil end
    local view = {
        id = person.id,
        name = person.name,
        aliases = copy_list(person.aliases),
        sex = person.sex,
        gender = person.gender,
        occupation = person.occupation,
        role = person.role,
        status = person.status,
        description = person.description,
        visible_from = person.visible_from,
    }
    if type(person.states) == "table" then
        for _, st in ipairs(person.states) do
            local gate = {
                book_index = st.book_index or (person.visible_from and person.visible_from.book_index),
                chapter_index = st.chapter_index,
                page_hint = st.page_hint,
                chapter_pct = st.chapter_pct,
            }
            if self:isGateVisible(gate, ctx) then
                if present(st.role) then view.role = st.role end
                if present(st.status) then view.status = st.status end
                if present(st.description) then view.description = st.description end
            end
        end
    end
    return view
end

local function familyHasSpouse(fam, id)
    return fam and (fam.husb == id or fam.wife == id)
end

local function familyHasChild(fam, id)
    if not fam or type(fam.children) ~= "table" then return false end
    for _, child in ipairs(fam.children) do
        local cid = type(child) == "table" and child.id or child
        if cid == id then return true end
    end
    return false
end

function SeriesGraph:childId(child)
    if type(child) == "table" then return child.id end
    return child
end

function SeriesGraph:findFamilyForCouple(graph, a, b)
    for id, fam in pairs(graph.families or {}) do
        if (fam.husb == a and fam.wife == b) or (fam.husb == b and fam.wife == a) then
            return fam, id
        end
        if (fam.husb == a and not fam.wife and (b == nil)) or (fam.wife == a and not fam.husb and (b == nil)) then
            return fam, id
        end
    end
    return nil
end

function SeriesGraph:addSpouse(graph, a_id, b_id, ctx)
    if not graph or not a_id or not b_id or a_id == b_id then return nil end
    if not graph.people[a_id] or not graph.people[b_id] then return nil end
    local existing = self:findFamilyForCouple(graph, a_id, b_id)
    if existing then
        if ctx and present(ctx.quote) and not present(existing.quote) then existing.quote = trim(ctx.quote) end
        if ctx and present(ctx.note) and not present(existing.note) then existing.note = trim(ctx.note) end
        return existing
    end

    local a, b = graph.people[a_id], graph.people[b_id]
    local husb, wife = a_id, b_id
    if a.sex == "F" and b.sex ~= "F" then
        husb, wife = b_id, a_id
    elseif b.sex == "M" and a.sex ~= "M" then
        husb, wife = b_id, a_id
    end

    local id = self:nextFamId(graph)
    local fam = {
        id = id,
        husb = husb,
        wife = wife,
        children = {},
        visible_from = ctx and copy_gate(ctx.visible_from) or (ctx and ctx.book_index and { book_index = ctx.book_index, chapter_index = ctx.chapter_index }) or nil,
        quote = ctx and present(ctx.quote) and trim(ctx.quote) or nil,
        note = ctx and present(ctx.note) and trim(ctx.note) or nil,
    }
    graph.families[id] = fam
    return fam
end

function SeriesGraph:addParentChild(graph, parent_id, child_id, ctx)
    if not graph or not parent_id or not child_id or parent_id == child_id then return nil end
    local parent = graph.people[parent_id]
    local child = graph.people[child_id]
    if not parent or not child then return nil end

    local fam
    for _, candidate in pairs(graph.families or {}) do
        if familyHasSpouse(candidate, parent_id) then
            fam = candidate
            break
        end
    end
    if not fam then
        for _, candidate in pairs(graph.families or {}) do
            if familyHasChild(candidate, child_id) and (not candidate.husb or not candidate.wife or familyHasSpouse(candidate, parent_id)) then
                fam = candidate
                break
            end
        end
    end
    if not fam then
        local id = self:nextFamId(graph)
        fam = {
            id = id,
            children = {},
            visible_from = ctx and (copy_gate(ctx.visible_from) or (ctx.book_index and { book_index = ctx.book_index, chapter_index = ctx.chapter_index })) or nil,
        }
        graph.families[id] = fam
    end

    if parent.sex == "F" then
        fam.wife = fam.wife or parent_id
        if fam.wife ~= parent_id and not fam.husb then fam.husb = parent_id end
    else
        fam.husb = fam.husb or parent_id
        if fam.husb ~= parent_id and not fam.wife then fam.wife = parent_id end
    end

    if not familyHasChild(fam, child_id) then
        table.insert(fam.children, {
            id = child_id,
            visible_from = ctx and (copy_gate(ctx.visible_from) or (ctx.book_index and { book_index = ctx.book_index, chapter_index = ctx.chapter_index })) or nil,
            quote = ctx and present(ctx.quote) and trim(ctx.quote) or nil,
            note = ctx and present(ctx.note) and trim(ctx.note) or nil,
        })
    end
    if ctx and present(ctx.quote) and not present(fam.quote) then fam.quote = trim(ctx.quote) end
    return fam
end

function SeriesGraph:addSibling(graph, a_id, b_id, ctx)
    if not graph or not a_id or not b_id or a_id == b_id then return nil end
    if not graph.people[a_id] or not graph.people[b_id] then return nil end

    local fam
    for _, candidate in pairs(graph.families or {}) do
        if familyHasChild(candidate, a_id) or familyHasChild(candidate, b_id) then
            fam = candidate
            break
        end
    end
    if not fam then
        local id = self:nextFamId(graph)
        fam = {
            id = id,
            children = {},
            visible_from = ctx and (copy_gate(ctx.visible_from) or (ctx.book_index and { book_index = ctx.book_index, chapter_index = ctx.chapter_index })) or nil,
            quote = ctx and present(ctx.quote) and trim(ctx.quote) or nil,
        }
        graph.families[id] = fam
    end
    local gate = ctx and (copy_gate(ctx.visible_from) or (ctx.book_index and { book_index = ctx.book_index, chapter_index = ctx.chapter_index })) or nil
    if not familyHasChild(fam, a_id) then
        table.insert(fam.children, { id = a_id, visible_from = gate, quote = ctx and present(ctx.quote) and trim(ctx.quote) or nil })
    end
    if not familyHasChild(fam, b_id) then
        table.insert(fam.children, { id = b_id, visible_from = gate, quote = ctx and present(ctx.quote) and trim(ctx.quote) or nil })
    end
    return fam
end

function SeriesGraph:addAssociation(graph, from_id, to_id, rela, note, ctx)
    if not graph or not from_id or not to_id or from_id == to_id then return nil end
    if not graph.people[from_id] or not graph.people[to_id] then return nil end
    rela = present(rela) and trim(rela) or "Associated"
    graph.associations = graph.associations or {}
    for _, asso in ipairs(graph.associations) do
        if asso.from == from_id and asso.to == to_id and norm(asso.rela) == norm(rela) then
            if present(note) then asso.note = trim(note) end
            return asso
        end
    end
    local asso = {
        from = from_id,
        to = to_id,
        rela = rela,
        note = present(note) and trim(note) or nil,
        visible_from = ctx and (copy_gate(ctx.visible_from) or (ctx.book_index and { book_index = ctx.book_index, chapter_index = ctx.chapter_index })) or nil,
        quote = ctx and present(ctx.quote) and trim(ctx.quote) or nil,
    }
    table.insert(graph.associations, asso)
    return asso
end

local function relation_ctx(base_ctx, item)
    local ctx = {}
    if type(base_ctx) == "table" then
        for k, v in pairs(base_ctx) do ctx[k] = v end
    end
    if type(item) == "table" then
        if type(item.visible_from) == "table" then
            ctx.visible_from = copy_gate(item.visible_from)
        elseif item.book_index or item.chapter_index then
            ctx.visible_from = copy_gate({
                book_index = item.book_index,
                chapter_index = item.chapter_index,
                page_hint = item.page_hint or item.page,
            })
        end
        if present(item.quote) then ctx.quote = trim(item.quote) end
        if present(item.note) then ctx.note = trim(item.note) end
    end
    return ctx
end

local function fam_type(raw)
    raw = norm(raw or "")
    if raw == "spouse" or raw == "marriage" or raw == "married" or raw == "wife" or raw == "husband"
        or raw == "epoux" or raw == "épouse" or raw == "epouse" or raw == "conjoint" then
        return "spouse"
    end
    if raw == "parent" or raw == "father" or raw == "mother" or raw == "père" or raw == "pere"
        or raw == "mère" or raw == "mere" then
        return "parent"
    end
    if raw == "child" or raw == "son" or raw == "daughter" or raw == "fils" or raw == "fille" then
        return "child"
    end
    if raw == "sibling" or raw == "brother" or raw == "sister" or raw == "frère" or raw == "frere"
        or raw == "soeur" or raw == "sœur" then
        return "sibling"
    end
    return nil
end

-- Merge AI- or user-supplied relations among people already in the graph.
-- Unknown names are skipped; existing FAM/ASSO links are left unchanged.
function SeriesGraph:mergeAnalyzedRelations(graph, payload, ctx)
    local stats = { added = 0, skipped = 0, duplicates = 0 }
    if not graph or type(payload) ~= "table" then return stats end
    ctx = ctx or {}

    local items = payload.relations or payload
    if payload.families or payload.associations then
        items = {}
        for _, fam in ipairs(payload.families or {}) do
            if type(fam) == "table" then
                if fam.husb and fam.wife then
                    table.insert(items, {
                        kind = "FAM", type = "spouse", from = fam.husb, to = fam.wife,
                        quote = fam.quote, note = fam.note, visible_from = fam.visible_from,
                    })
                end
                local parent = fam.husb or fam.wife
                for _, child in ipairs(fam.children or {}) do
                    local cid = type(child) == "table" and (child.id or child.name) or child
                    if parent and cid then
                        table.insert(items, {
                            kind = "FAM", type = "parent", from = parent, to = cid,
                            quote = (type(child) == "table" and child.quote) or fam.quote,
                            visible_from = (type(child) == "table" and child.visible_from) or fam.visible_from,
                        })
                    end
                    if fam.husb and fam.wife and fam.wife ~= parent and cid then
                        table.insert(items, {
                            kind = "FAM", type = "parent", from = fam.wife, to = cid,
                            quote = (type(child) == "table" and child.quote) or fam.quote,
                            visible_from = (type(child) == "table" and child.visible_from) or fam.visible_from,
                        })
                    end
                end
            end
        end
        for _, asso in ipairs(payload.associations or {}) do
            if type(asso) == "table" then
                table.insert(items, {
                    kind = "ASSO", type = "asso", from = asso.from, to = asso.to,
                    rela = asso.rela, note = asso.note, quote = asso.quote,
                    visible_from = asso.visible_from,
                })
            end
        end
    end
    if type(items) ~= "table" then return stats end

    local before_fam = 0
    for _ in pairs(graph.families or {}) do before_fam = before_fam + 1 end
    local before_asso = #(graph.associations or {})

    for _, item in ipairs(items) do
        if type(item) ~= "table" then
            stats.skipped = stats.skipped + 1
        else
            local from_p = self:resolvePersonRef(graph, item.from or item.a or item.husb or item.source)
            local to_p = self:resolvePersonRef(graph, item.to or item.b or item.wife or item.target)
            if not from_p or not to_p or from_p.id == to_p.id then
                stats.skipped = stats.skipped + 1
            else
                local kind = tostring(item.kind or item.rel_kind or ""):upper()
                local blood = fam_type(item.type or item.role or item.rela)
                if kind == "FAM" or kind == "BLOOD" or blood then
                    local rel = blood or fam_type(item.rela) or "spouse"
                    local rel_ctx = relation_ctx(ctx, item)
                    local existed = false
                    if rel == "spouse" then
                        existed = self:findFamilyForCouple(graph, from_p.id, to_p.id) ~= nil
                        self:addSpouse(graph, from_p.id, to_p.id, rel_ctx)
                    elseif rel == "parent" then
                        for _, fam in pairs(graph.families or {}) do
                            if familyHasSpouse(fam, from_p.id) and familyHasChild(fam, to_p.id) then
                                existed = true
                                break
                            end
                        end
                        self:addParentChild(graph, from_p.id, to_p.id, rel_ctx)
                    elseif rel == "child" then
                        for _, fam in pairs(graph.families or {}) do
                            if familyHasSpouse(fam, to_p.id) and familyHasChild(fam, from_p.id) then
                                existed = true
                                break
                            end
                        end
                        self:addParentChild(graph, to_p.id, from_p.id, rel_ctx)
                    elseif rel == "sibling" then
                        for _, fam in pairs(graph.families or {}) do
                            if familyHasChild(fam, from_p.id) and familyHasChild(fam, to_p.id) then
                                existed = true
                                break
                            end
                        end
                        self:addSibling(graph, from_p.id, to_p.id, rel_ctx)
                    else
                        stats.skipped = stats.skipped + 1
                    end
                    if rel == "spouse" or rel == "parent" or rel == "child" or rel == "sibling" then
                        if existed then
                            stats.duplicates = stats.duplicates + 1
                        else
                            stats.added = stats.added + 1
                        end
                    end
                else
                    local rela = present(item.rela) and trim(item.rela) or (present(item.type) and trim(item.type) or "Associated")
                    local already = false
                    for _, asso in ipairs(graph.associations or {}) do
                        if ((asso.from == from_p.id and asso.to == to_p.id) or (asso.from == to_p.id and asso.to == from_p.id))
                            and norm(asso.rela) == norm(rela) then
                            already = true
                            break
                        end
                    end
                    self:addAssociation(graph, from_p.id, to_p.id, rela, item.note, relation_ctx(ctx, item))
                    if already then
                        stats.duplicates = stats.duplicates + 1
                    else
                        stats.added = stats.added + 1
                    end
                end
            end
        end
    end

    local after_fam = 0
    for _ in pairs(graph.families or {}) do after_fam = after_fam + 1 end
    stats.families = after_fam - before_fam
    stats.associations = #(graph.associations or {}) - before_asso
    return stats
end

function SeriesGraph:removeAssociation(graph, from_id, to_id, rela)
    if not graph or type(graph.associations) ~= "table" then return false end
    for i = #graph.associations, 1, -1 do
        local asso = graph.associations[i]
        if asso.from == from_id and asso.to == to_id and (not rela or norm(asso.rela) == norm(rela)) then
            table.remove(graph.associations, i)
            return true
        end
    end
    return false
end

function SeriesGraph:listRelations(graph, person_id, ctx)
    local rows = {}
    if not graph or not person_id or not graph.people[person_id] then return rows end
    ctx = ctx or {}

    local function visible_person(id)
        local p = graph.people[id]
        return p and self:isPersonVisible(p, ctx)
    end

    for _, fam in pairs(graph.families or {}) do
        if self:isGateVisible(fam.visible_from, ctx) then
            local husb, wife = fam.husb, fam.wife
            if husb == person_id and wife and visible_person(wife) then
                table.insert(rows, { kind = "blood", role = "spouse", other_id = wife, fam_id = fam.id })
            elseif wife == person_id and husb and visible_person(husb) then
                table.insert(rows, { kind = "blood", role = "spouse", other_id = husb, fam_id = fam.id })
            end

            local is_parent = familyHasSpouse(fam, person_id)
            local is_child = familyHasChild(fam, person_id)
            if is_parent then
                for _, child in ipairs(fam.children or {}) do
                    local cid = self:childId(child)
                    local child_gate = type(child) == "table" and child.visible_from or fam.visible_from
                    if cid and visible_person(cid) and self:isGateVisible(child_gate, ctx) then
                        table.insert(rows, { kind = "blood", role = "child", other_id = cid, fam_id = fam.id })
                    end
                end
            end
            if is_child then
                if husb and husb ~= person_id and visible_person(husb) then
                    table.insert(rows, { kind = "blood", role = "parent", other_id = husb, fam_id = fam.id })
                end
                if wife and wife ~= person_id and visible_person(wife) then
                    table.insert(rows, { kind = "blood", role = "parent", other_id = wife, fam_id = fam.id })
                end
                for _, child in ipairs(fam.children or {}) do
                    local cid = self:childId(child)
                    if cid and cid ~= person_id and visible_person(cid) then
                        table.insert(rows, { kind = "blood", role = "sibling", other_id = cid, fam_id = fam.id })
                    end
                end
            end
        end
    end

    for _, asso in ipairs(graph.associations or {}) do
        if self:isGateVisible(asso.visible_from, ctx) then
            if asso.from == person_id and visible_person(asso.to) then
                table.insert(rows, {
                    kind = "asso",
                    role = asso.rela or "Associated",
                    other_id = asso.to,
                    note = asso.note,
                    outgoing = true,
                })
            elseif asso.to == person_id and visible_person(asso.from) then
                table.insert(rows, {
                    kind = "asso",
                    role = asso.rela or "Associated",
                    other_id = asso.from,
                    note = asso.note,
                    outgoing = false,
                })
            end
        end
    end

    table.sort(rows, function(a, b)
        if a.kind ~= b.kind then return a.kind < b.kind end
        if a.role ~= b.role then return tostring(a.role) < tostring(b.role) end
        return tostring(a.other_id) < tostring(b.other_id)
    end)
    return rows
end

function SeriesGraph:snapshotAt(graph, ctx)
    ctx = ctx or {}
    local snap = self:emptyGraph(graph.series_slug, graph.series_name)
    snap.next_indi = graph.next_indi
    snap.next_fam = graph.next_fam

    for id, person in pairs(graph.people or {}) do
        if self:isPersonVisible(person, ctx) then
            snap.people[id] = self:resolvePersonAt(person, ctx)
        end
    end

    for id, fam in pairs(graph.families or {}) do
        if self:isGateVisible(fam.visible_from, ctx) then
            local copy = {
                id = fam.id or id,
                husb = (fam.husb and snap.people[fam.husb]) and fam.husb or nil,
                wife = (fam.wife and snap.people[fam.wife]) and fam.wife or nil,
                children = {},
                note = fam.note,
                quote = fam.quote,
                visible_from = fam.visible_from,
            }
            for _, child in ipairs(fam.children or {}) do
                local cid = self:childId(child)
                local child_gate = type(child) == "table" and child.visible_from or fam.visible_from
                if cid and snap.people[cid] and self:isGateVisible(child_gate, ctx) then
                    table.insert(copy.children, type(child) == "table" and {
                        id = cid,
                        note = child.note,
                        quote = child.quote,
                    } or cid)
                end
            end
            if copy.husb or copy.wife or #copy.children > 0 then
                snap.families[id] = copy
            end
        end
    end

    for _, asso in ipairs(graph.associations or {}) do
        if self:isGateVisible(asso.visible_from, ctx) and snap.people[asso.from] and snap.people[asso.to] then
            table.insert(snap.associations, {
                from = asso.from,
                to = asso.to,
                rela = asso.rela,
                note = asso.note,
                quote = asso.quote,
            })
        end
    end
    return snap
end

function SeriesGraph:visiblePeople(graph, ctx)
    local list = {}
    for _, person in pairs(graph.people or {}) do
        if self:isPersonVisible(person, ctx) then
            table.insert(list, self:resolvePersonAt(person, ctx))
        end
    end
    table.sort(list, function(a, b) return norm(a.name) < norm(b.name) end)
    return list
end

local function token_count(s)
    local n = 0
    for _ in tostring(s or ""):gmatch("%S+") do n = n + 1 end
    return n
end

local function last_token(s)
    return tostring(s or ""):match("(%S+)$")
end

local DISTINGUISHING_EXTRA = {
    pere = true, ["père"] = true, mere = true, ["mère"] = true,
    vieux = true, jeune = true, fils = true, fille = true,
}

local function extra_tokens_distinguish(longer, shorter)
    if longer:sub(1, #shorter + 1) ~= (shorter .. " ") then return true end
    local extra = longer:sub(#shorter + 2)
    for token in extra:gmatch("%S+") do
        if DISTINGUISHING_EXTRA[token] then return true end
    end
    return false
end

local function names_match_loose(a, b)
    a, b = norm(a), norm(b)
    if a == "" or b == "" then return false end
    if a == b then return true end
    -- Require two tokens on the shorter name so aliases like "Jeanne" or "Jean"
    -- cannot absorb a different person who merely shares a given name.
    local shorter, longer = a, b
    if #b < #a then shorter, longer = b, a end
    if token_count(shorter) >= 2 and #shorter >= 6 then
        if longer:sub(1, #shorter + 1) == (shorter .. " ") and not extra_tokens_distinguish(longer, shorter) then
            return true
        end
    end
    return false
end

local function person_claimed(person, claimed, gedcom_id)
    if not person then return true end
    if claimed and claimed[person.id] and claimed[person.id] ~= gedcom_id then return true end
    if person.gedcom_id and gedcom_id and person.gedcom_id ~= gedcom_id then return true end
    return false
end

function SeriesGraph:findPersonForGedcom(graph, ged_person, claimed)
    if not graph or not ged_person then return nil end
    if ged_person.id then
        for _, person in pairs(graph.people or {}) do
            if person.gedcom_id and person.gedcom_id == ged_person.id then
                return person
            end
        end
    end

    local names = {}
    if present(ged_person.name) then table.insert(names, ged_person.name) end
    for _, alias in ipairs(ged_person.aliases or {}) do
        if present(alias) then table.insert(names, alias) end
    end

    for _, name in ipairs(names) do
        local exact = self:findPersonByName(graph, name)
        if exact and not person_claimed(exact, claimed, ged_person.id) then
            return exact
        end
    end

    local candidates = {}
    for _, name in ipairs(names) do
        for _, person in pairs(graph.people or {}) do
            if not person_claimed(person, claimed, ged_person.id) then
                for _, existing in ipairs(self:personNames(person)) do
                    if names_match_loose(existing, name) then
                        candidates[person.id] = person
                    end
                end
            end
        end
    end
    local only, count = nil, 0
    for _, person in pairs(candidates) do
        count = count + 1
        only = person
    end
    if count == 1 then return only end

    -- Unique surname / single-token match, e.g. GEDCOM "Fiennes" → "Jean de Fiennes".
    if present(ged_person.name) and token_count(norm(ged_person.name)) == 1 and #norm(ged_person.name) >= 6 then
        local needle = norm(ged_person.name)
        local hits, hit = 0, nil
        for _, person in pairs(graph.people or {}) do
            if not person_claimed(person, claimed, ged_person.id) then
                local matched = false
                for _, existing in ipairs(self:personNames(person)) do
                    local folded = norm(existing)
                    if folded == needle or last_token(folded) == needle then
                        matched = true
                        break
                    end
                end
                if matched then
                    hits = hits + 1
                    hit = person
                end
            end
        end
        if hits == 1 then return hit end
    end
    return nil
end

local function gate_from_ctx(ctx, chapter_index)
    ctx = ctx or {}
    local gate = copy_gate(ctx.visible_from) or {}
    if ctx.book_index then gate.book_index = gate.book_index or ctx.book_index end
    if chapter_index then
        gate.chapter_index = chapter_index
    elseif ctx.chapter_index and not gate.chapter_index then
        gate.chapter_index = ctx.chapter_index
    end
    if next(gate) == nil then return nil end
    return gate
end

function SeriesGraph:importParsedGedcom(graph, parsed, ctx)
    ctx = ctx or {}
    graph = graph or self:emptyGraph(ctx.slug, ctx.series_name)
    local stats = {
        people_created = 0,
        people_matched = 0,
        people_enriched = 0,
        families = 0,
        associations = 0,
        skipped = 0,
    }
    if type(parsed) ~= "table" or type(parsed.people) ~= "table" then
        return graph, stats, "invalid GEDCOM data"
    end

    local id_map = {}
    local default_chapter = ctx.import_chapter or parsed.chapter_index or ctx.chapter_index
    local first_seen = ctx.first_seen or {}

    local indi_ids = {}
    for id in pairs(parsed.people) do table.insert(indi_ids, id) end
    table.sort(indi_ids)

    -- Exact matches first so a later namesake cannot steal an already identified person.
    local claimed = {}
    local pending = {}
    for _, gid in ipairs(indi_ids) do
        local src = parsed.people[gid]
        if present(src.name) then
            local names = { src.name }
            for _, alias in ipairs(src.aliases or {}) do table.insert(names, alias) end
            local exact
            for _, name in ipairs(names) do
                exact = self:findPersonByName(graph, name)
                if exact and not person_claimed(exact, claimed, gid) then break end
                exact = nil
            end
            if exact then
                claimed[exact.id] = gid
                pending[gid] = exact
            end
        end
    end

    for _, gid in ipairs(indi_ids) do
        local src = parsed.people[gid]
        if present(src.name) then
            local chapter = (first_seen.people and first_seen.people[gid]) or default_chapter
            local gate = gate_from_ctx(ctx, chapter)
            local person = pending[gid] or self:findPersonForGedcom(graph, src, claimed)
            local created = false
            if not person then
                person = select(1, self:upsertCharacter(graph, {
                    name = src.name,
                    aliases = src.aliases,
                    gender = src.gender,
                    occupation = src.occupation,
                    role = src.role,
                    description = src.description,
                    visible_from = gate,
                }, { book_index = ctx.book_index, chapter_index = chapter }))
                created = person ~= nil
                if created then stats.people_created = stats.people_created + 1 end
            else
                stats.people_matched = stats.people_matched + 1
                local enriched = false
                if present(src.name) and norm(src.name) ~= norm(person.name) then
                    add_unique(person.aliases, src.name)
                end
                for _, alias in ipairs(src.aliases or {}) do
                    if present(alias) and norm(alias) ~= norm(person.name) then
                        add_unique(person.aliases, alias)
                    end
                end
                if mergeField(person, "occupation", src.occupation) then enriched = true end
                if mergeField(person, "role", src.role) then enriched = true end
                if mergeField(person, "gender", src.gender) then enriched = true end
                if mergeField(person, "description", src.description) then enriched = true end
                local sex = mapSex(src.gender or src.sex or person.gender)
                if sex and person.sex ~= sex then person.sex = sex; enriched = true end
                if gate then
                    person.visible_from = earlier_gate(person.visible_from, gate)
                end
                if ctx.book_index then
                    person.books = person.books or {}
                    local seen = false
                    for _, b in ipairs(person.books) do
                        if tonumber(b) == tonumber(ctx.book_index) then seen = true; break end
                    end
                    if not seen then table.insert(person.books, ctx.book_index) end
                end
                if enriched then stats.people_enriched = stats.people_enriched + 1 end
            end
            if person then
                person.gedcom_id = gid
                claimed[person.id] = gid
                id_map[gid] = person.id
            end
        else
            stats.skipped = stats.skipped + 1
        end
    end

    local fam_ids = {}
    for id in pairs(parsed.families or {}) do table.insert(fam_ids, id) end
    table.sort(fam_ids)
    for _, fid in ipairs(fam_ids) do
        local src = parsed.families[fid]
        local husb = src.husb and id_map[src.husb] or nil
        local wife = src.wife and id_map[src.wife] or nil
        local children = {}
        for _, child in ipairs(src.children or {}) do
            local cid = child.id and id_map[child.id]
            if cid then
                table.insert(children, {
                    id = cid,
                    note = child.note,
                    quote = child.quote,
                    visible_from = gate_from_ctx(ctx, (first_seen.families and first_seen.families[fid]) or default_chapter),
                })
            end
        end
        if husb or wife or #children > 0 then
            local chapter = (first_seen.families and first_seen.families[fid]) or default_chapter
            local gate = gate_from_ctx(ctx, chapter)
            local existing
            for _, fam in pairs(graph.families or {}) do
                if fam.gedcom_id == fid then existing = fam; break end
                if husb and wife and ((fam.husb == husb and fam.wife == wife) or (fam.husb == wife and fam.wife == husb)) then
                    existing = fam
                    break
                end
            end
            if not existing then
                local id = self:nextFamId(graph)
                existing = { id = id, children = {} }
                graph.families[id] = existing
            end
            existing.gedcom_id = fid
            existing.husb = husb or existing.husb
            existing.wife = wife or existing.wife
            existing.note = present(src.note) and trim(src.note) or existing.note
            existing.quote = present(src.quote) and trim(src.quote) or existing.quote
            existing.visible_from = earlier_gate(existing.visible_from, gate)
            for _, child in ipairs(children) do
                if not familyHasChild(existing, child.id) then
                    table.insert(existing.children, child)
                end
            end
            stats.families = stats.families + 1
        else
            stats.skipped = stats.skipped + 1
        end
    end

    for _, asso in ipairs(parsed.associations or {}) do
        local from_id = asso.from and id_map[asso.from]
        local to_id = asso.to and id_map[asso.to]
        if from_id and to_id then
            local key = asso.from .. ">" .. asso.to .. ">" .. tostring(asso.rela or "")
            local chapter = (first_seen.associations and first_seen.associations[key]) or default_chapter
            local before = #(graph.associations or {})
            self:addAssociation(graph, from_id, to_id, asso.rela, asso.note, {
                book_index = ctx.book_index,
                chapter_index = chapter,
                visible_from = gate_from_ctx(ctx, chapter),
                quote = asso.quote,
                note = asso.note,
            })
            if #(graph.associations or {}) > before then
                stats.associations = stats.associations + 1
            end
        else
            stats.skipped = stats.skipped + 1
        end
    end

    graph.imported_gedcom = parsed.path or graph.imported_gedcom
    return graph, stats
end

function SeriesGraph:firstSeenFromSnapshots(parsed_list)
    local first = { people = {}, families = {}, associations = {} }
    for _, parsed in ipairs(parsed_list or {}) do
        local chapter = parsed.chapter_index or 1
        for id in pairs(parsed.people or {}) do
            if not first.people[id] then first.people[id] = chapter end
        end
        for id in pairs(parsed.families or {}) do
            if not first.families[id] then first.families[id] = chapter end
        end
        for _, asso in ipairs(parsed.associations or {}) do
            local key = tostring(asso.from) .. ">" .. tostring(asso.to) .. ">" .. tostring(asso.rela or "")
            if not first.associations[key] then first.associations[key] = chapter end
        end
    end
    return first
end

return SeriesGraph
