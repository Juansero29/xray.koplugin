require("spec/spec_helper")

local MenuBuilder = require("xray_menu_builder")

describe("xray_menu_builder", function()
    local plugin

    before_each(function()
        plugin = {
            loc = { t = function(_, key) return key end },
            ai_helper = { settings = { series_context_enabled = true } },
            hasXRayData = function() return true end,
            updateFromAI = function() end,
            fetchFromAI = function() end,
            startFullBookPreGeneration = function() end,
            showCharacters = function() end,
            showTimeline = function() end,
            showHistoricalFigures = function() end,
            showLocations = function() end,
            showTerms = function() end,
            showImages = function() end,
            showAuthorInfo = function() end,
            showAbout = function() end,
        }
        for k, v in pairs(MenuBuilder) do plugin[k] = v end
        _G.ui_tracker.last_shown = nil
        _G.ui_tracker.shown = {}
    end)

    local function texts(items)
        local out = {}
        for _, item in ipairs(items) do
            local text = item.text
            if item.text_func then text = item.text_func() end
            table.insert(out, text)
        end
        return out
    end

    local function contains(list, value)
        for _, item in ipairs(list) do
            if item == value then return true end
        end
        return false
    end

    it("puts book scans, series scans, and help on the main X-Ray menu", function()
        local items = plugin:getSubMenuItems()
        local labels = texts(items)
        assert.is_true(contains(labels, "menu_this_book"))
        assert.is_true(contains(labels, "menu_series"))
        assert.is_true(contains(labels, "menu_scan_help"))
        assert.is_false(contains(labels, "menu_update_xray"))
        assert.is_false(contains(labels, "menu_pregenerate_book"))
        assert.is_false(contains(labels, "series_scan_menu"))
        assert.is_false(contains(labels, "graph_analyze"))
    end)

    it("keeps this-book actions separate from series actions", function()
        local book = texts(plugin:getThisBookMenuItems())
        assert.are.equal("menu_update_xray", book[1])
        assert.are.equal("menu_pregenerate_book", book[2])

        plugin.hasXRayData = function() return false end
        book = texts(plugin:getThisBookMenuItems())
        assert.are.equal("menu_fetch_xray", book[1])

        local series = texts(plugin:getSeriesMenuItems())
        assert.are.equal("series_scan_menu", series[1])
        assert.are.equal("graph_analyze", series[2])
        assert.is_true(contains(series, "graph_export_map"))
        assert.is_true(contains(series, "companion_settings"))
        assert.is_true(contains(series, "series_context_enabled_toggle"))
        assert.is_false(contains(series, "menu_update_xray"))
        assert.is_false(contains(series, "menu_rebuild_xray"))
    end)

    it("no longer hides series scans under Content & Fetch Settings", function()
        local items = plugin:getSubMenuItems()
        local settings
        for _, item in ipairs(items) do
            if item.text == "menu_settings" then settings = item end
        end
        assert.is_not_nil(settings)
        local content
        for _, item in ipairs(settings.sub_item_table) do
            if item.text == "menu_content_fetch_settings" then content = item end
        end
        assert.is_not_nil(content)
        for _, item in ipairs(content.sub_item_table) do
            assert.are_not.equal("menu_series_context", item.text)
            assert.are_not.equal("series_scan_menu", item.text)
            assert.are_not.equal("graph_analyze", item.text)
        end
    end)

    it("explains when to use each scan action", function()
        plugin:showScanActionsHelp()
        local last = _G.ui_tracker.last_shown
        assert.are.equal("InfoMessage", last.type)
        local text = last.args and last.args.text or ""
        assert.truthy(text:find("Fetch characters of this book", 1, true))
        assert.truthy(text:find("Catch up missing relationships", 1, true))
        assert.truthy(text:find("Scan the other books of the series", 1, true))
        assert.truthy(text:find("Erase and rescan this book from scratch", 1, true))
    end)
end)
