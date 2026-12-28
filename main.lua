--[[--
Underlines every occurrence of the words that have been looked up in the dictionary,
and shows the dictionary again when one of them is tapped.

@module koplugin.LookupUnderline
--]]--

local Blitbuffer = require("ffi/blitbuffer")
local ConfirmBox = require("ui/widget/confirmbox")
local DataStorage = require("datastorage")
local DictQuickLookup = require("ui/widget/dictquicklookup")
local Dispatcher = require("dispatcher")
local Geom = require("ui/geometry")
local LuaSettings = require("luasettings")
local Matcher = require("lookupunderline_matcher")
local Menu = require("ui/widget/menu")
local Notification = require("ui/widget/notification")
local Size = require("ui/size")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local logger = require("logger")
local time = require("ui/time")
local _ = require("gettext")
local T = require("ffi/util").template

local MAX_WORD_LENGTH = 100 -- bytes; longer selections are not words
local MAX_NODES = 1500      -- safety net when walking the text of a page

local LookupUnderline = WidgetContainer:extend{
    name = "lookupunderline",
    is_doc_only = true,
}

local STYLES = {
    { "solid", _("Solid") },
    { "dashed", _("Dashed") },
    { "dotted", _("Dotted") },
}

function LookupUnderline:init()
    self.store = LuaSettings:open(DataStorage:getSettingsDir() .. "/lookupunderline.lua")
    self.settings = self.store:readSetting("settings", {
        enabled = true,
        tap = true,
        all_books = false,
        style = "solid",
    })
    self.all_words = self.store:readSetting("words", {}) -- normalized word => time
    self.book_words = {}
    self.screen_boxes = {}
    self:onDispatcherRegisterActions()
    self.ui.menu:registerToMainMenu(self)
    self.ui.view:registerViewModule("lookupunderline", self)
    self:registerDictButton()
    self:setupTouchZones()
end

function LookupUnderline:onDispatcherRegisterActions()
    Dispatcher:registerAction("lookupunderline_toggle", {
        category = "none", event = "ToggleLookupUnderline",
        title = _("Toggle lookup underline"), reader = true,
    })
end

function LookupUnderline:onReadSettings(config)
    self.book_words = config:readSetting("lookupunderline_words", {})
    self:invalidate()
end

function LookupUnderline:onFlushSettings()
    if self.store_modified then
        self.store:flush()
        self.store_modified = nil
    end
end

function LookupUnderline:saveSettings()
    self.store_modified = true
    self:invalidate()
    self:refresh()
end

-- Words ---------------------------------------------------------------------

function LookupUnderline:getWords()
    return self.settings.all_books and self.all_words or self.book_words
end

function LookupUnderline:hasWord(word)
    return word ~= nil and self:getWords()[Matcher.normalize(word)] ~= nil
end

-- Sent by ReaderDictionary. Don't return true: other plugins want this event too.
function LookupUnderline:onWordLookedUp(word)
    if not self.settings.enabled or not word or #word > MAX_WORD_LENGTH then return end
    -- Ignore words looked up from inside a definition
    if #DictQuickLookup.window_list > 0 then return end
    word = Matcher.normalize(word)
    if word == "" then return end
    local is_new = not self:getWords()[word]
    local now = os.time()
    self.book_words[word] = self.book_words[word] or now
    if not self.all_words[word] then
        self.all_words[word] = now
        self.store_modified = true
    end
    if is_new then
        self:invalidate()
        self:refresh()
    end
end

function LookupUnderline:removeWord(word)
    word = Matcher.normalize(word)
    self.book_words[word] = nil
    self.all_words[word] = nil
    self:saveSettings()
end

-- Finding the words on screen -------------------------------------------------

function LookupUnderline:invalidate()
    self.compiled = nil
    self:resetBoxes()
end

function LookupUnderline:resetBoxes()
    self.cre_boxes = nil
    self.page_boxes = {}
end

LookupUnderline.onReflowUpdated = LookupUnderline.resetBoxes
LookupUnderline.onDocumentRerendered = LookupUnderline.resetBoxes
LookupUnderline.onDocumentPartiallyRerendered = LookupUnderline.resetBoxes
LookupUnderline.onSetDimensions = LookupUnderline.resetBoxes

function LookupUnderline:refresh()
    UIManager:setDirty(self.ui.dialog or self.ui, "ui")
end

function LookupUnderline:getCompiled()
    if not self.compiled then
        self.compiled = Matcher.compile(self:getWords())
    end
    return self.compiled
end

-- EPUB, FB2, HTML...: walk the text nodes, from the top to the bottom of the view.
-- This reads the text without touching crengine's current selection.
function LookupUnderline:findCreBoxes()
    local document = self.ui.document
    local compiled = self:getCompiled()
    local boxes = {}
    local bottom = document:getCurrentPos() + self.ui.dimen.h * document:getVisiblePageCount()
    local xp = document:getXPointer()
    if not xp then return boxes end
    local node = xp:match("^(.*text%(%)[^/]*)%.%d+$")
    if not node then
        xp = document:getNextVisibleWordStart(xp)
        node = xp and xp:match("^(.*text%(%)[^/]*)%.%d+$")
    end
    for _ = 1, MAX_NODES do
        if not node then break end
        local text = document:getTextFromXPointer(node .. ".0") or ""
        for _, match in ipairs(Matcher.find(text, compiled)) do
            -- Only returns boxes that are in the current view
            for _, box in ipairs(document:getScreenBoxesFromPositions(
                    node .. "." .. match[1], node .. "." .. match[2], true)) do
                if box.w > 0 and box.h > 0 then
                    table.insert(boxes, { rect = box, word = match[3] })
                end
            end
        end
        local _, length = text:gsub("[^\128-\191]", "")
        local next_xp = document:getNextVisibleWordStart(node .. "." .. length)
        local next_node = next_xp and next_xp:match("^(.*text%(%)[^/]*)%.%d+$")
        if not next_node or next_node == node
                or (document:getPosFromXPointer(next_xp) or 0) >= bottom then
            break
        end
        node = next_node
    end
    return boxes
end

function LookupUnderline:getCreBoxes()
    local document = self.ui.document
    local key = table.concat({
        document:getCurrentPos(), self.ui.view.view_mode, document:getVisiblePageCount(),
        self.ui.dimen.w, self.ui.dimen.h, document:getPartialRerenderingsCount(),
    }, "|")
    if not self.cre_boxes or self.cre_boxes.key ~= key then
        self.cre_boxes = self:findCreBoxes()
        self.cre_boxes.key = key
    end
    return self.cre_boxes
end

-- PDF, DjVu: use the text layer. Returns boxes in page coordinates.
function LookupUnderline:findPageBoxes(page)
    local boxes = {}
    local document = self.ui.document
    if not document.getPageTextBoxes then return boxes end
    local compiled = self:getCompiled()
    for _, line in ipairs(document:getPageTextBoxes(page) or {}) do
        -- Join the words of the line, so that phrases can be found too
        local texts, word_at, offset = {}, {}, 0
        for i, word_box in ipairs(line) do
            local text = word_box.word or ""
            table.insert(texts, text)
            local _, length = text:gsub("[^\128-\191]", "")
            for o = offset, offset + length do
                word_at[o] = i
            end
            offset = offset + length + 1
        end
        for _, match in ipairs(Matcher.find(table.concat(texts, " "), compiled)) do
            local first, last = line[word_at[match[1]]], line[word_at[match[2] - 1]]
            if first and last then
                local x0, x1 = math.min(first.x0, last.x0), math.max(first.x1, last.x1)
                local y0, y1 = math.min(first.y0, last.y0), math.max(first.y1, last.y1)
                table.insert(boxes, {
                    rect = Geom:new{ x = x0, y = y0, w = x1 - x0, h = y1 - y0 },
                    word = match[3],
                })
            end
        end
    end
    return boxes
end

function LookupUnderline:getScreenBoxes()
    if self.ui.rolling then
        return self:getCreBoxes()
    end
    local screen_boxes = {}
    if self.ui.document.configurable.text_wrap == 1 then
        return screen_boxes -- words positions are not known in reflow mode
    end
    for _, page in ipairs(self.ui.view:getCurrentPageList()) do
        if not self.page_boxes[page] then
            self.page_boxes[page] = self:findPageBoxes(page)
        end
        for _, box in ipairs(self.page_boxes[page]) do
            local rect = self.ui.view:pageToScreenTransform(page, box.rect)
            if rect then
                table.insert(screen_boxes, { rect = rect, word = box.word })
            end
        end
    end
    return screen_boxes
end

-- Painting --------------------------------------------------------------------

-- Called by ReaderView, after the page has been drawn
function LookupUnderline:paintTo(bb, x, y)
    self.screen_boxes = {}
    if not self.settings.enabled or self:getCompiled().empty then return end
    local start = time.now()
    local ok, boxes = pcall(self.getScreenBoxes, self)
    if not ok then
        logger.warn("LookupUnderline: could not find words:", boxes)
        return
    end
    logger.dbg("LookupUnderline:", #boxes, "words found in", time.to_ms(time.now() - start), "ms")
    local view = self.ui.view
    local bottom = self.ui.dimen.h
    if view.footer_visible then
        bottom = bottom - view.footer:getHeight()
    end
    local thickness = Size.line.medium
    for _, box in ipairs(boxes) do
        local rect = box.rect
        local line_y = rect.y + rect.h - thickness
        if line_y >= 0 and line_y + thickness <= bottom then
            table.insert(self.screen_boxes, box)
            self:paintLine(bb, x + rect.x, y + line_y, rect.w, thickness)
        end
    end
end

function LookupUnderline:paintLine(bb, x, y, w, thickness)
    local dash, gap
    if self.settings.style == "dashed" then
        dash, gap = thickness * 5, thickness * 3
    elseif self.settings.style == "dotted" then
        dash, gap = thickness, thickness * 2
    else
        dash, gap = w, 0
    end
    local pos = 0
    while pos < w do
        bb:paintRect(x + pos, y, math.min(dash, w - pos), thickness, Blitbuffer.COLOR_GRAY_4)
        pos = pos + dash + gap
    end
end

-- Tapping ---------------------------------------------------------------------

function LookupUnderline:setupTouchZones()
    -- Links in the book keep priority over us
    self.ui:registerTouchZones({
        {
            id = "lookupunderline_tap",
            ges = "tap",
            screen_zone = { ratio_x = 0, ratio_y = 0, ratio_w = 1, ratio_h = 1 },
            overrides = {
                "readerhighlight_tap",
                "tap_top_left_corner",
                "tap_top_right_corner",
                "tap_left_bottom_corner",
                "tap_right_bottom_corner",
                "readerfooter_tap",
                "readerconfigmenu_ext_tap",
                "readerconfigmenu_tap",
                "readermenu_ext_tap",
                "readermenu_tap",
                "tap_forward",
                "tap_backward",
            },
            handler = function(ges) return self:onTapWord(ges) end,
        },
    })
    if self.ui.touch_zone_dg then
        self.ui.touch_zone_dg:addNodeDep("lookupunderline_tap", "tap_link")
        self.ui:registerTouchZones({}) -- reorder
    end
end

local function contains(rect, pos)
    return pos.x >= rect.x and pos.x < rect.x + rect.w
       and pos.y >= rect.y and pos.y < rect.y + rect.h
end

function LookupUnderline:onTapWord(ges)
    if not self.settings.enabled or not self.settings.tap then return end
    local highlight = self.ui.highlight
    if highlight.select_mode or highlight.hold_pos then return end
    for _, box in ipairs(self.screen_boxes) do
        if contains(box.rect, ges.pos) then
            -- Let user highlights be tapped as usual
            local pos = self.ui.view:screenToPageTransform(ges.pos)
            for _, hl_box in ipairs(self.ui.view.highlight.visible_boxes or {}) do
                if pos and contains(hl_box.rect, pos) then return end
            end
            self.ui.dictionary:onLookupWord(box.word, true, { box.rect })
            return true
        end
    end
end

-- Dictionary window button ----------------------------------------------------

function LookupUnderline:canRemoveFromPopup(popup)
    return self.settings.enabled and not popup.is_wiki and self:hasWord(popup.word)
end

function LookupUnderline:registerDictButton()
    if not self.ui.dictionary.addToDictButtons then return end -- see onDictButtonsReady()
    self.ui.dictionary:addToDictButtons({
        id = "lookupunderline_remove",
        text = _("Stop underlining this word"),
        conditional = true,
        show_func = function(popup) return self:canRemoveFromPopup(popup) end,
        callback = function(popup)
            self:removeWord(popup.word)
            popup:onClose()
        end,
    })
end

-- Used by KOReader versions that don't have addToDictButtons()
function LookupUnderline:onDictButtonsReady(popup, buttons)
    if not self:canRemoveFromPopup(popup) then return end
    table.insert(buttons, 1, {{
        id = "lookupunderline_remove",
        text = _("Stop underlining this word"),
        font_bold = false,
        callback = function()
            self:removeWord(popup.word)
            popup:onClose()
        end,
    }})
end

-- Menu ------------------------------------------------------------------------

function LookupUnderline:onToggleLookupUnderline()
    self.settings.enabled = not self.settings.enabled
    self:saveSettings()
    Notification:notify(self.settings.enabled and _("Lookup underline: on") or _("Lookup underline: off"))
    return true
end

function LookupUnderline:addToMainMenu(menu_items)
    local function toggle(key, text, help_text, separator)
        return {
            text = text,
            help_text = help_text,
            separator = separator,
            checked_func = function() return self.settings[key] end,
            enabled_func = key ~= "enabled" and function() return self.settings.enabled end or nil,
            callback = function()
                self.settings[key] = not self.settings[key]
                self:saveSettings()
            end,
        }
    end
    local styles = {}
    for _, style in ipairs(STYLES) do
        table.insert(styles, {
            text = style[2],
            radio = true,
            checked_func = function() return self.settings.style == style[1] end,
            callback = function()
                self.settings.style = style[1]
                self:saveSettings()
            end,
        })
    end
    menu_items.lookupunderline = {
        text = _("Lookup underline"),
        sorting_hint = "more_tools",
        sub_item_table = {
            toggle("enabled", _("Underline looked up words")),
            toggle("tap", _("Tap underlined word to open dictionary")),
            toggle("all_books", _("Use words from all books"),
                _("When enabled, words looked up in any book are underlined. Otherwise, only those looked up in the current book are."), true),
            { text = _("Line style"), sub_item_table = styles },
            {
                text_func = function()
                    local count = 0
                    for _ in pairs(self:getWords()) do count = count + 1 end
                    return T(_("Underlined words: %1"), count)
                end,
                keep_menu_open = true,
                callback = function(touchmenu_instance) self:showWordList(touchmenu_instance) end,
            },
            {
                text = _("Remove all underlined words"),
                keep_menu_open = true,
                enabled_func = function() return next(self:getWords()) ~= nil end,
                callback = function(touchmenu_instance) self:confirmClear(touchmenu_instance) end,
            },
        },
    }
end

function LookupUnderline:confirmClear(touchmenu_instance)
    UIManager:show(ConfirmBox:new{
        text = self.settings.all_books and _("Remove all underlined words, from all books?")
            or _("Remove all underlined words from this book?"),
        ok_text = _("Remove"),
        ok_callback = function()
            -- Keep the tables, as they are referenced by the settings files
            local words = self:getWords()
            for word in pairs(words) do
                words[word] = nil
                self.book_words[word] = nil
            end
            self:saveSettings()
            if touchmenu_instance then touchmenu_instance:updateItems() end
        end,
    })
end

function LookupUnderline:showWordList(touchmenu_instance)
    local menu
    local function buildItems()
        local items = {}
        for word in pairs(self:getWords()) do
            table.insert(items, {
                text = word,
                callback = function()
                    UIManager:show(ConfirmBox:new{
                        text = T(_("Stop underlining \"%1\"?"), word),
                        ok_text = _("Remove"),
                        ok_callback = function()
                            self:removeWord(word)
                            menu:switchItemTable(nil, buildItems(), -1)
                        end,
                    })
                end,
            })
        end
        table.sort(items, function(a, b) return a.text < b.text end)
        return items
    end
    menu = Menu:new{
        title = _("Underlined words"),
        subtitle = _("Tap a word to remove it"),
        item_table = buildItems(),
        covers_fullscreen = true,
        is_borderless = true,
        is_popout = false,
        close_callback = function()
            UIManager:close(menu)
            if touchmenu_instance then touchmenu_instance:updateItems() end
        end,
    }
    UIManager:show(menu)
end

return LookupUnderline
