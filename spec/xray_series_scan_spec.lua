require("spec/spec_helper")

local Scan = require("xray_series_scan")
local SeriesGraph = require("xray_series_graph")

describe("xray_series_scan", function()
    local plugin
    local toc

    before_each(function()
        os.execute("rm -rf /tmp/koreader")
        os.execute("mkdir -p /tmp/koreader/settings/xray/series")
        toc = {
            { title = "PROLOGUE", page = 1, xpointer = "xp1" },
            { title = "PREMIÈRE PARTIE LA MALÉDICTION", page = 3, xpointer = "xp2" },
            { title = "I LA REINE SANS AMOUR", page = 5, xpointer = "xp3" },
            { title = "II LES PRISONNIERS DU TEMPLE", page = 12, xpointer = "xp4" },
            { title = "III LES BRUS DU ROI", page = 20, xpointer = "xp5" },
            { title = "IV NOTRE-DAME ÉTAIT BLANCHE", page = 28, xpointer = "xp6" },
            { title = "V MARGUERITE DE BOURGOGNE, REINE DE NAVARRE", page = 36, xpointer = "xp7" },
            { title = "VI LE CONSEIL DU ROI", page = 44, xpointer = "xp8" },
            { title = "VII LA TOUR DES AMOURS", page = 52, xpointer = "xp9" },
            { title = "VIII « JE CITE AU TRIBUNAL DE DIEU…»", page = 60, xpointer = "xp10" },
            { title = "IX LES TIRE-LAINE", page = 70, xpointer = "xp11" },
            { title = "RÉPERTOIRE BIOGRAPHIQUE", page = 200, xpointer = "xp12" },
        }
        plugin = {
            loc = { t = function(_, key) return key end },
            ui = { document = { file = "/books/tome4.epub" } },
            book_data = { characters = { { name = "Current Reader" } } },
            characters = { { name = "Current Reader" } },
            locations = {},
            terms = {},
            timeline = {},
            chapters_fetched = {},
            cache_manager = {
                loadCache = function(_, path)
                    if path == "/books/tome1.epub" then
                        return {
                            last_fetch_page = 10,
                            characters = { { name = "Philippe IV", gedcom_id = "I0001" } },
                            locations = {},
                            terms = {},
                            timeline = {},
                            chapters_fetched = {},
                        }
                    end
                    return nil
                end,
                saveCache = function() return true end,
            },
            log = function() end,
        }
        for k, v in pairs(Scan) do plugin[k] = v end
    end)

    after_each(function()
        os.execute("rm -rf /tmp/koreader")
    end)

    it("builds narrative chapters and numbers roman-titled chapters across the book", function()
        local chapters = plugin:buildSeriesScanChapters(toc)
        local titles = {}
        for _, ch in ipairs(chapters) do table.insert(titles, ch.title) end
        assert.are.equal("PROLOGUE", titles[1])
        assert.are.equal("I LA REINE SANS AMOUR", titles[2])
        assert.are.equal("IX LES TIRE-LAINE", titles[10])
        assert.are.equal(8, chapters[9].numbered_index)
        assert.are.equal(9, chapters[10].numbered_index)
        for _, title in ipairs(titles) do
            assert.is_nil(title:find("PARTIE", 1, true))
            assert.is_nil(title:find("RÉPERTOIRE", 1, true))
        end
    end)

    it("defaults tome 1 to the first chapter after GEDCOM coverage", function()
        local chapters = plugin:buildSeriesScanChapters(toc)
        local graph = {
            imported_gedcom = "/ged/le-roi-de-fer/up-to-chapter-8.ged",
            gedcom_coverage = { book_index = 1, through_chapter = 8 },
        }
        local start_index = plugin:defaultSeriesScanStart({ index = 1 }, chapters, {
            last_fetch_page = 527,
        }, graph)
        assert.are.equal("IX LES TIRE-LAINE", chapters[start_index].title)
        assert.are.equal(9, chapters[start_index].numbered_index)
    end)

    it("does not skip post-GEDCOM chapters just because last_fetch_page covers the book", function()
        local chapter = { title = "IX LES TIRE-LAINE", page = 70, numbered_index = 9 }
        assert.is_false(plugin:isSeriesScanChapterComplete(chapter, {
            last_fetch_page = 527,
            chapters_fetched = {},
        }, { gedcom_coverage = 8 }))
        assert.is_true(plugin:isSeriesScanChapterComplete(
            { title = "VIII « JE CITE AU TRIBUNAL DE DIEU…»", page = 60, numbered_index = 8 },
            { last_fetch_page = 10, chapters_fetched = {} },
            { gedcom_coverage = 8 }
        ))
    end)

    it("defaults other books to the first incomplete chapter", function()
        local chapters = plugin:buildSeriesScanChapters({
            { title = "PROLOGUE", page = 1 },
            { title = "I CHÂTEAU-GAILLARD", page = 8 },
            { title = "II MONSEIGNEUR ROBERT D'ARTOIS", page = 20 },
            { title = "III LA DERNIÈRE CHANCE D'ÊTRE REINE", page = 40 },
        })
        local cache = {
            last_fetch_page = 25,
            chapters_fetched = {},
            timeline = {},
        }
        local start_index = plugin:defaultSeriesScanStart({ index = 2 }, chapters, cache, {})
        assert.are.equal("III LA DERNIÈRE CHANCE D'ÊTRE REINE", chapters[start_index].title)
    end)

    it("skips chapters already complete in cache", function()
        local chapter = { title = "I CHÂTEAU-GAILLARD", page = 8, toc_index = 3 }
        assert.is_true(plugin:isSeriesScanChapterComplete(chapter, {
            chapters_fetched = { ["I CHÂTEAU-GAILLARD_8"] = true },
        }))
        assert.is_true(plugin:isSeriesScanChapterComplete(chapter, {
            last_fetch_page = 184,
            chapters_fetched = {},
            timeline = {},
        }))
        assert.is_false(plugin:isSeriesScanChapterComplete(chapter, {
            last_fetch_page = 4,
            chapters_fetched = {},
            timeline = { { chapter = "[Book 1: Le Roi de fer]" } },
        }))
    end)

    it("does not treat prior-book timeline labels as this book's completed chapters", function()
        local chapter = { title = "IV LA CRÉANCE", page = 90 }
        local cache = {
            last_fetch_page = 10,
            chapters_fetched = {},
            timeline = { { chapter = "IV LA CRÉANCE" } },
            _scan_toc_titles = { ["i château-gaillard"] = true },
        }
        assert.is_false(plugin:isSeriesScanChapterComplete(chapter, cache))
    end)

    it("fills missing TOC pages from this book's cached timeline", function()
        local chapters = plugin:buildSeriesScanChapters({
            { title = "I CHÂTEAU-GAILLARD", xpointer = "xp1" },
            { title = "II MONSEIGNEUR ROBERT D'ARTOIS", xpointer = "xp2" },
        })
        plugin:fillSeriesScanChapterPages(chapters, {
            timeline = {
                { chapter = "[Book 1: Le Roi de fer]", page = 3 },
                { chapter = "I CHÂTEAU-GAILLARD", page = 10 },
                { chapter = "II MONSEIGNEUR ROBERT D'ARTOIS", page = 25 },
            },
        })
        assert.are.equal(10, chapters[1].page)
        assert.are.equal(25, chapters[2].page)
    end)

    it("infers GEDCOM coverage from the imported snapshot path", function()
        local n = plugin:gedcomCoverageForBook({
            imported_gedcom = "/Users/juansero29/Projects/gedcom_character_map_graphs/public/ged/les-rois-maudits/le-roi-de-fer/up-to-chapter-8.ged",
        }, 1)
        assert.are.equal(8, n)
        assert.is_nil(plugin:gedcomCoverageForBook({
            imported_gedcom = "/ged/le-roi-de-fer/up-to-chapter-8.ged",
        }, 2))
    end)

    it("keeps the currently open book data while merging another book's cache", function()
        local other = {
            characters = { { name = "Philippe IV" } },
            locations = {},
            terms = {},
            timeline = {},
            chapters_fetched = {},
        }
        plugin.mergeSequentialChapterDelta = function(self_plugin)
            table.insert(self_plugin.characters, { name = "Jacques de Molay" })
        end
        plugin:withSeriesScanBookState(
            { path = "/books/tome1.epub", index = 1 },
            other,
            { ui = { document = { file = "/books/tome1.epub" } } },
            function()
                plugin:mergeSequentialChapterDelta({}, { title = "IX LES TIRE-LAINE" }, 11, true)
            end
        )
        assert.are.equal("Current Reader", plugin.characters[1].name)
        assert.are.equal(1, #plugin.characters)
        assert.are.equal("Jacques de Molay", other.characters[2].name)
        assert.are.equal("/books/tome4.epub", plugin.ui.document.file)
    end)

    it("feeds scanned characters into the series graph without dropping GEDCOM ids", function()
        local store = SeriesGraph:new()
        local graph = store:emptyGraph("les_rois_maudits", "Les Rois maudits")
        store:upsertCharacter(graph, { name = "Philippe IV le Bel", gedcom_id = "I0001" }, { book_index = 1 })
        local person = store:findPersonForCharacter(graph, { name = "Philippe IV le Bel" })
        person.gedcom_id = "I0001"
        store:save("les_rois_maudits", graph)

        plugin.loadOrCreateSeriesGraph = function()
            return store:load("les_rois_maudits"), { slug = "les_rois_maudits", book_index = 4 }, store
        end
        plugin:feedSeriesGraphFromScan(
            { index = 1, path = "/books/tome1.epub" },
            { characters = { { name = "Philippe IV le Bel", description = "Roi de fer" } } }
        )
        local saved = store:load("les_rois_maudits")
        local fed = store:findPersonForCharacter(saved, { name = "Philippe IV le Bel" })
        assert.are.equal("I0001", fed.gedcom_id)
        assert.are.equal("Roi de fer", fed.description)
    end)

    it("persists and reloads a paused scan job", function()
        local job = {
            slug = "les_rois_maudits",
            paused = true,
            books = { { index = 1, path = "/books/tome1.epub", start_index = 10 } },
            book_i = 1,
            chapter_i = 10,
        }
        assert.is_true(plugin:saveSeriesScanJob(job))
        local loaded = plugin:loadSeriesScanJob("les_rois_maudits")
        assert.is_not_nil(loaded)
        assert.is_not_nil(loaded.books)
        assert.are.equal(1, loaded.books[1].index)
        assert.are.equal(10, loaded.chapter_i)
        assert.is_true(loaded.paused)
    end)

    it("extracts background chapter text from XPointers without calling getPageText", function()
        local called_page_text = false
        local document = {
            getPageText = function()
                called_page_text = true
                error("getPageText should not run for a background book")
            end,
            getTextFromXPointers = function(_, start_xp, end_xp)
                return "IX LES TIRE-LAINE texte du chapitre assez long pour le scan " .. tostring(start_xp) .. tostring(end_xp)
            end,
            getEndXPointer = function() return "xp-end" end,
        }
        local text = plugin:extractSeriesScanChapterText(
            { owned = true, document = document, ui = { document = document } },
            { title = "IX LES TIRE-LAINE", xpointer = "xp11", page = 70, end_page = 80 },
            { xpointer = "xp12" }
        )
        assert.is_false(called_page_text)
        assert.truthy(text:find("texte du chapitre", 1, true))
    end)

    it("opens the current book without creating a second document", function()
        plugin.ui.document.file = "/books/tome4.epub"
        local handle = plugin:openSeriesScanDocument("/books/tome4.epub")
        assert.is_false(handle.owned)
        assert.are.equal(plugin.ui.document, handle.document)
    end)

    it("shows a multi-select book list from the series scan action", function()
        plugin.listSeriesScanBooks = function()
            return {
                { index = 1, title = "Le Roi de fer", path = "/books/tome1.epub" },
                { index = 2, title = "La Reine étranglée", path = "/books/tome2.epub" },
            }, { slug = "les_rois_maudits", name = "Les Rois maudits" }
        end
        plugin.getCurrentSeriesInfo = function()
            return { slug = "les_rois_maudits", name = "Les Rois maudits", index = 4 }
        end
        plugin:showSeriesScanDialog()
        local last = _G.ui_tracker.last_shown
        assert.are.equal("Menu", last.type)
        assert.truthy(last.args.item_table[1].text:find("Le Roi de fer", 1, true))
        assert.truthy(last.args.item_table[2].text:find("La Reine", 1, true))
    end)
end)
