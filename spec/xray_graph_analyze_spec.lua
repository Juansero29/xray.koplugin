require("spec/spec_helper")

local SeriesGraph = require("xray_series_graph")
local Analyze = require("xray_graph_analyze")

describe("xray_graph_analyze", function()
    local store
    local plugin

    before_each(function()
        os.execute("rm -rf /tmp/koreader")
        os.execute("mkdir -p /tmp/koreader/settings/xray/series")
        store = SeriesGraph:new()
        plugin = {
            loc = { t = function(_, key) return key end },
            ai_helper = {
                getTargetLanguageMandate = function() return "LANG" end,
            },
        }
        for k, v in pairs(Analyze) do plugin[k] = v end
    end)

    after_each(function()
        os.execute("rm -rf /tmp/koreader")
    end)

    it("builds a compact manifest of known people only", function()
        local manifest = plugin:buildGraphAnalyzeManifest({
            { id = "I0014", name = "Clémence de Hongrie", role = "Reine", description = "Seconde épouse de Louis X." },
            { id = "I0002", name = "Louis X de France", aliases = { "Louis X" } },
        })
        assert.truthy(manifest:find("Clémence de Hongrie", 1, true))
        assert.truthy(manifest:find("Louis X de France", 1, true))
        assert.truthy(manifest:find("Seconde épouse de Louis X.", 1, true))
    end)

    it("asks only for relations among known characters and marks spoiler bounds", function()
        local prompt = plugin:buildGraphAnalyzePrompt({
            { id = "I0014", name = "Clémence de Hongrie", description = "Veuve de Louis X." },
            { id = "I0002", name = "Louis X de France" },
        }, {
            series_name = "Les Rois maudits",
            book_index = 4,
            chapter_index = 1,
            page = 9,
            full_book = false,
        }, "Clémence pleure Louis.", "- Clémence de Hongrie: Veuve de Louis X.")

        assert.truthy(prompt:find("do NOT invent new people", 1, true))
        assert.truthy(prompt:find("kind=FAM", 1, true))
        assert.truthy(prompt:find("kind=ASSO", 1, true))
        assert.truthy(prompt:find("Spoiler-free mode", 1, true))
        assert.truthy(prompt:find("Clémence pleure Louis.", 1, true))
        assert.truthy(prompt:find("LANG", 1, true))
        assert.is_nil(prompt:find("full book", 1, true))
    end)

    it("accepts a relations payload and rejects unrelated AI data", function()
        assert.is_not_nil(plugin:parseGraphAnalyzePayload({ relations = {} }))
        assert.is_not_nil(plugin:parseGraphAnalyzePayload({ families = {}, associations = {} }))
        assert.is_nil(plugin:parseGraphAnalyzePayload({ characters = {} }))
        assert.is_nil(plugin:parseGraphAnalyzePayload("nope"))
    end)

    it("collects only visible people from the series graph", function()
        local graph = store:emptyGraph("les_rois_maudits", "Les Rois maudits")
        store:upsertCharacter(graph, { name = "Clémence de Hongrie" }, { book_index = 4, chapter_index = 1 })
        store:upsertCharacter(graph, { name = "Future Heir" }, { book_index = 4, chapter_index = 20 })
        local people = plugin:collectGraphAnalyzePeople(graph, { book_index = 4, chapter_index = 2 }, store)
        local names = {}
        for _, person in ipairs(people) do names[person.name] = true end
        assert.is_true(names["Clémence de Hongrie"])
        assert.is_nil(names["Future Heir"])
    end)
end)
