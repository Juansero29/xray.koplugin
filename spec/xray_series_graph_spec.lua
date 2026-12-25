require("spec/spec_helper")

local SeriesGraph = require("xray_series_graph")
local Gedcom = require("xray_gedcom")

describe("xray_series_graph", function()
    local store
    local slug = "les_rois_maudits"

    before_each(function()
        os.execute("rm -rf /tmp/koreader")
        os.execute("mkdir -p /tmp/koreader/settings/xray/series")
        store = SeriesGraph:new()
    end)

    after_each(function()
        os.execute("rm -rf /tmp/koreader")
    end)

    it("stores one graph per series under settings/xray/series", function()
        local path = store:getGraphPath(slug)
        assert.truthy(path:find("/xray/series/" .. slug .. ".graph.lua", 1, true))
        local ged = store:getExportPath(slug)
        assert.truthy(ged:find("/xray/series/" .. slug .. ".ged", 1, true))
    end)

    it("feeds characters, aliases, gender and occupation from the book cache", function()
        local graph = store:emptyGraph(slug, "Les Rois maudits")
        local added
        graph, added = store:feedFromBook(graph, {
            characters = {
                {
                    name = "Philippe IV",
                    aliases = { "Philippe le Bel" },
                    role = "King",
                    gender = "Masculin",
                    occupation = "Roi de France",
                    description = "King of France.",
                    visible_from = { chapter_index = 1, page_hint = 3 },
                },
                {
                    name = "Jeanne de Champagne",
                    gender = "Féminin",
                    occupation = "Reine",
                    description = "Queen of France.",
                },
            },
        }, { book_index = 1, chapter_index = 1, slug = slug })

        assert.are.equal(2, added)
        local philippe = store:findPersonByName(graph, "Philippe le Bel")
        assert.is_not_nil(philippe)
        assert.are.equal("M", philippe.sex)
        assert.are.equal("Roi de France", philippe.occupation)
        assert.are.equal("King of France.", philippe.description)
        assert.are.equal(1, philippe.visible_from.book_index)

        assert.is_true(store:save(slug, graph))
        local loaded = store:load(slug)
        assert.is_not_nil(loaded)
        assert.is_not_nil(store:findPersonByName(loaded, "Jeanne de Champagne"))
        assert.are.equal("F", store:findPersonByName(loaded, "Jeanne de Champagne").sex)
    end)

    it("hides people and relations that are not yet visible at time T", function()
        local graph = store:emptyGraph(slug, "Les Rois maudits")
        store:feedFromBook(graph, {
            characters = {
                { name = "Philippe IV", gender = "Male", visible_from = { book_index = 1, chapter_index = 1 } },
                { name = "Louis", gender = "Male", visible_from = { book_index = 1, chapter_index = 4 } },
            },
        }, { book_index = 1 })

        local philippe = store:findPersonByName(graph, "Philippe IV")
        local louis = store:findPersonByName(graph, "Louis")
        store:addParentChild(graph, philippe.id, louis.id, { book_index = 1, chapter_index = 4 })

        local early = { book_index = 1, chapter_index = 2, page = 20 }
        assert.is_true(store:isPersonVisible(philippe, early))
        assert.is_false(store:isPersonVisible(louis, early))
        assert.are.equal(0, #store:listRelations(graph, philippe.id, early))

        local later = { book_index = 1, chapter_index = 4, page = 80 }
        assert.is_true(store:isPersonVisible(louis, later))
        local rels = store:listRelations(graph, philippe.id, later)
        assert.are.equal(1, #rels)
        assert.are.equal("child", rels[1].role)

        local snap = store:snapshotAt(graph, early)
        assert.is_not_nil(snap.people[philippe.id])
        assert.is_nil(snap.people[louis.id])
    end)

    it("keeps later-book facts hidden while reading an earlier volume", function()
        local graph = store:emptyGraph(slug, "Les Rois maudits")
        store:upsertCharacter(graph, {
            name = "Robert d'Artois",
            description = "A baron.",
        }, { book_index = 2, chapter_index = 1 })
        local robert = store:findPersonByName(graph, "Robert d'Artois")
        assert.is_false(store:isPersonVisible(robert, { book_index = 1, chapter_index = 20 }))
        assert.is_true(store:isPersonVisible(robert, { book_index = 2, chapter_index = 1 }))
    end)

    it("records blood FAM links separately from ASSO relations", function()
        local graph = store:emptyGraph(slug, "Les Rois maudits")
        store:feedFromBook(graph, {
            characters = {
                { name = "Philippe IV", gender = "Male" },
                { name = "Jeanne", gender = "Female" },
                { name = "Marigny", gender = "Male" },
            },
        }, { book_index = 1 })
        local p = store:findPersonByName(graph, "Philippe IV")
        local j = store:findPersonByName(graph, "Jeanne")
        local m = store:findPersonByName(graph, "Marigny")
        store:addSpouse(graph, p.id, j.id, { book_index = 1, chapter_index = 1 })
        store:addAssociation(graph, p.id, m.id, "Sovereign", "Marigny serves the king.", { book_index = 1 })

        local ctx = { full_book = true }
        local rels = store:listRelations(graph, p.id, ctx)
        local kinds = {}
        for _, row in ipairs(rels) do kinds[row.kind .. ":" .. row.role] = true end
        assert.is_true(kinds["blood:spouse"])
        assert.is_true(kinds["asso:Sovereign"])
    end)

    it("merges analyzed FAM and ASSO links without inventing people or duplicating", function()
        local graph = store:emptyGraph(slug, "Les Rois maudits")
        store:feedFromBook(graph, {
            characters = {
                { name = "Clémence de Hongrie", gender = "Female" },
                { name = "Louis X de France", gender = "Male" },
                { name = "Hugues de Bouville", gender = "Male" },
            },
        }, { book_index = 4 })
        local stats = store:mergeAnalyzedRelations(graph, {
            relations = {
                {
                    kind = "FAM", type = "spouse",
                    from = "Clémence de Hongrie", to = "Louis X de France",
                    quote = "Seconde épouse de Louis X.",
                    visible_from = { book_index = 3, chapter_index = 1 },
                },
                {
                    kind = "ASSO", type = "asso",
                    from = "Hugues de Bouville", to = "Clémence de Hongrie",
                    rela = "Protector",
                    note = "Curateur de son ventre.",
                    visible_from = { book_index = 4, chapter_index = 1 },
                },
                {
                    kind = "FAM", type = "spouse",
                    from = "Unknown Queen", to = "Louis X de France",
                },
            },
        }, { book_index = 4, chapter_index = 1 })

        assert.are.equal(2, stats.added)
        assert.are.equal(1, stats.skipped)

        local again = store:mergeAnalyzedRelations(graph, {
            relations = {
                { kind = "FAM", type = "spouse", from = "Louis X de France", to = "Clémence de Hongrie" },
            },
        }, { book_index = 4 })
        assert.are.equal(1, again.duplicates)

        local clemence = store:findPersonByName(graph, "Clémence de Hongrie")
        local rels = store:listRelations(graph, clemence.id, { full_book = true })
        local roles = {}
        for _, row in ipairs(rels) do roles[row.role] = graph.people[row.other_id].name end
        assert.are.equal("Louis X de France", roles.spouse)
        assert.are.equal("Hugues de Bouville", roles.Protector)
    end)
end)

describe("xray_gedcom", function()
    it("writes website-dialect GEDCOM with QUOT, FAM and ASSO", function()
        local store = SeriesGraph:new()
        local graph = store:emptyGraph("demo", "Demo Series")
        store:feedFromBook(graph, {
            characters = {
                { name = "Philippe IV le Bel", aliases = { "Philippe le Bel" }, gender = "Male", occupation = "King", description = "King of France." },
                { name = "Jeanne de Champagne", gender = "Female", occupation = "Queen", description = "Queen of France." },
                { name = "Louis de Navarre", gender = "Male", description = "Heir." },
                { name = "Enguerrand de Marigny", gender = "Male", description = "Counsellor." },
            },
        }, { book_index = 1, full_book = true })

        local philippe = store:findPersonByName(graph, "Philippe IV le Bel")
        local jeanne = store:findPersonByName(graph, "Jeanne de Champagne")
        local louis = store:findPersonByName(graph, "Louis de Navarre")
        local marigny = store:findPersonByName(graph, "Enguerrand de Marigny")
        store:addSpouse(graph, philippe.id, jeanne.id)
        store:addParentChild(graph, philippe.id, louis.id)
        store:addParentChild(graph, jeanne.id, louis.id)
        store:addAssociation(graph, philippe.id, marigny.id, "Sovereign", "The king relies on Marigny.")

        local snap = store:snapshotAt(graph, { full_book = true })
        local ged = Gedcom.write(snap, { source = "Demo Series", first_mention_type = "First mention" })

        assert.truthy(ged:find("0 HEAD", 1, true))
        assert.truthy(ged:find("2 VERS 5.5", 1, true))
        assert.truthy(ged:find("1 CHAR UTF-8", 1, true))
        assert.truthy(ged:find(" INDI", 1, true))
        assert.truthy(ged:find("1 NAME Philippe IV le /Bel/", 1, true))
        assert.truthy(ged:find("2 NICK Philippe le Bel", 1, true))
        assert.truthy(ged:find("1 SEX M", 1, true))
        assert.truthy(ged:find("1 OCCU King", 1, true))
        assert.truthy(ged:find("2 TYPE First mention", 1, true))
        assert.truthy(ged:find("1 ASSO @", 1, true))
        assert.truthy(ged:find("2 RELA Sovereign", 1, true))
        assert.truthy(ged:find(" FAM", 1, true))
        assert.truthy(ged:find("1 HUSB @", 1, true))
        assert.truthy(ged:find("1 WIFE @", 1, true))
        assert.truthy(ged:find("1 CHIL @", 1, true))
        assert.truthy(ged:find("1 FAMS @", 1, true))
        assert.truthy(ged:find("1 FAMC @", 1, true))
        assert.truthy(ged:find("0 TRLR", 1, true))
        assert.is_nil(ged:find("ASSO @" .. marigny.id .. "@\n2 RELA Spouse"))
    end)

    it("omits future people from the exported snapshot", function()
        local store = SeriesGraph:new()
        local graph = store:emptyGraph("demo", "Demo")
        store:upsertCharacter(graph, { name = "Visible", description = "Here." }, { book_index = 1, chapter_index = 1 })
        store:upsertCharacter(graph, { name = "Future", description = "Later." }, { book_index = 1, chapter_index = 9 })
        local snap = store:snapshotAt(graph, { book_index = 1, chapter_index = 2 })
        local ged = Gedcom.write(snap, { source = "Demo" })
        assert.truthy(ged:find("Visible", 1, true))
        assert.is_nil(ged:find("Future", 1, true))
    end)
end)
