--[[
    xray_gedcom.lua
    GEDCOM 5.5 writer for the character-map website dialect
    (QUOT, FAM vs ASSO, Première mention / First mention).
]]

local plugin_path = ((...) or ""):match("(.-)[^%.]+$") or ""
local SeriesGraph = require(plugin_path .. "xray_series_graph")
local utils = require(plugin_path .. "xray_utils")

local Gedcom = {}

local function trim(s)
    if type(s) ~= "string" then return "" end
    return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function present(val)
    if type(val) ~= "string" then return false end
    local t = trim(val)
    return t ~= "" and t ~= "---"
end

local function ged_escape(s)
    s = tostring(s or "")
    s = s:gsub("\r\n", "\n"):gsub("\r", "\n")
    return s
end

local function quote_text(s)
    s = ged_escape(trim(s)):gsub('"', "'")
    s = s:gsub("\n", " ")
    return '"' .. s .. '"'
end

local function split_lines(s)
    local lines = {}
    s = ged_escape(s or "")
    for line in (s .. "\n"):gmatch("(.-)\n") do
        table.insert(lines, line)
    end
    if #lines == 0 then table.insert(lines, "") end
    return lines
end

local function write_headed_text(lines, level, tag, text)
    local parts = split_lines(text)
    table.insert(lines, string.format("%d %s %s", level, tag, parts[1] or ""))
    for i = 2, #parts do
        table.insert(lines, string.format("%d CONT %s", level + 1, parts[i]))
    end
end

function Gedcom.formatName(name)
    name = trim(name)
    if name == "" then return "Unknown //" end
    if name:find("/", 1, true) then return name end
    local first, last = name:match("^(.-)%s+([^%s]+)$")
    if first and last then
        return first .. " /" .. last .. "/"
    end
    return name .. " //"
end

function Gedcom.pointer(id)
    if not id then return nil end
    id = tostring(id):gsub("@", "")
    return "@" .. id .. "@"
end

local function child_id(child)
    if type(child) == "table" then return child.id end
    return child
end

function Gedcom.write(snapshot, opts)
    opts = opts or {}
    snapshot = snapshot or {}
    local lines = {}
    local source = opts.source or snapshot.series_name or "X-Ray"
    table.insert(lines, "0 HEAD")
    table.insert(lines, "1 SOUR " .. ged_escape(source))
    table.insert(lines, "1 GEDC")
    table.insert(lines, "2 VERS 5.5")
    table.insert(lines, "1 CHAR UTF-8")
    if opts.note then
        write_headed_text(lines, 1, "NOTE", opts.note)
    end
    table.insert(lines, "")

    local people_ids = {}
    for id in pairs(snapshot.people or {}) do
        table.insert(people_ids, id)
    end
    table.sort(people_ids)

    local fam_ids = {}
    for id in pairs(snapshot.families or {}) do
        table.insert(fam_ids, id)
    end
    table.sort(fam_ids)

    local fams_of = {}
    local famc_of = {}
    for _, fid in ipairs(fam_ids) do
        local fam = snapshot.families[fid]
        if fam.husb then
            fams_of[fam.husb] = fams_of[fam.husb] or {}
            table.insert(fams_of[fam.husb], fid)
        end
        if fam.wife then
            fams_of[fam.wife] = fams_of[fam.wife] or {}
            table.insert(fams_of[fam.wife], fid)
        end
        for _, child in ipairs(fam.children or {}) do
            local cid = child_id(child)
            if cid then
                famc_of[cid] = famc_of[cid] or {}
                table.insert(famc_of[cid], fid)
            end
        end
    end

    local asso_of = {}
    for _, asso in ipairs(snapshot.associations or {}) do
        if asso.from and asso.to then
            asso_of[asso.from] = asso_of[asso.from] or {}
            table.insert(asso_of[asso.from], asso)
        end
    end

    local mention_type = opts.first_mention_type or "First mention"

    for _, id in ipairs(people_ids) do
        local p = snapshot.people[id]
        table.insert(lines, "0 " .. Gedcom.pointer(id) .. " INDI")
        table.insert(lines, "1 NAME " .. Gedcom.formatName(p.name))
        for _, alias in ipairs(p.aliases or {}) do
            if present(alias) and trim(alias):lower() ~= trim(p.name or ""):lower() then
                table.insert(lines, "2 NICK " .. ged_escape(alias))
            end
        end
        local sex = p.sex or SeriesGraph.mapSex(p.gender)
        if sex == "M" or sex == "F" then
            table.insert(lines, "1 SEX " .. sex)
        end
        if present(p.occupation) then
            table.insert(lines, "1 OCCU " .. ged_escape(p.occupation))
        elseif present(p.role) then
            table.insert(lines, "1 OCCU " .. ged_escape(p.role))
        end
        if present(p.description) then
            table.insert(lines, "1 QUOT " .. quote_text(p.description:sub(1, 240)))
            table.insert(lines, "2 TYPE " .. mention_type)
            write_headed_text(lines, 1, "NOTE", p.description)
            if present(p.role) then
                table.insert(lines, "2 CONT Role: " .. ged_escape(p.role))
            end
            if present(p.status) and p.status ~= "alive" then
                table.insert(lines, "2 CONT Status: " .. ged_escape(p.status))
            end
        elseif present(p.role) then
            write_headed_text(lines, 1, "NOTE", "Role: " .. p.role)
        end
        for _, asso in ipairs(asso_of[id] or {}) do
            table.insert(lines, "1 ASSO " .. Gedcom.pointer(asso.to))
            table.insert(lines, "2 RELA " .. ged_escape(asso.rela or "Associated"))
            if present(asso.note) then
                write_headed_text(lines, 2, "NOTE", asso.note)
            end
            if present(asso.quote) then
                table.insert(lines, "2 QUOT " .. quote_text(asso.quote))
            end
        end
        for _, fid in ipairs(fams_of[id] or {}) do
            table.insert(lines, "1 FAMS " .. Gedcom.pointer(fid))
        end
        for _, fid in ipairs(famc_of[id] or {}) do
            table.insert(lines, "1 FAMC " .. Gedcom.pointer(fid))
        end
        table.insert(lines, "")
    end

    for _, fid in ipairs(fam_ids) do
        local fam = snapshot.families[fid]
        table.insert(lines, "0 " .. Gedcom.pointer(fid) .. " FAM")
        if fam.husb and snapshot.people[fam.husb] then
            table.insert(lines, "1 HUSB " .. Gedcom.pointer(fam.husb))
        end
        if fam.wife and snapshot.people[fam.wife] then
            table.insert(lines, "1 WIFE " .. Gedcom.pointer(fam.wife))
        end
        if present(fam.note) then
            write_headed_text(lines, 1, "NOTE", fam.note)
        end
        if present(fam.quote) then
            table.insert(lines, "1 QUOT " .. quote_text(fam.quote))
        end
        for _, child in ipairs(fam.children or {}) do
            local cid = child_id(child)
            if cid and snapshot.people[cid] then
                table.insert(lines, "1 CHIL " .. Gedcom.pointer(cid))
                if type(child) == "table" then
                    if present(child.note) then
                        write_headed_text(lines, 2, "NOTE", child.note)
                    end
                    if present(child.quote) then
                        table.insert(lines, "2 QUOT " .. quote_text(child.quote))
                    end
                end
            end
        end
        table.insert(lines, "")
    end

    table.insert(lines, "0 TRLR")
    table.insert(lines, "")
    return table.concat(lines, "\n")
end

function Gedcom.writeFile(path, snapshot, opts)
    if not path then return false, "missing path" end
    local content = Gedcom.write(snapshot, opts)
    if utils and utils.atomicWriteFile then
        local ok, err = utils:atomicWriteFile(path, content)
        return ok, err
    end
    local f, open_err = io.open(path, "w")
    if not f then return false, open_err end
    f:write(content)
    f:close()
    return true
end

return Gedcom
