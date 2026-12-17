-- Confirm tapped EPUB internal links, but preserve native footnote popups.
local ReaderLink = require("apps/reader/modules/readerlink")
local UIManager = require("ui/uimanager")
local ConfirmBox = require("ui/widget/confirmbox")

local original_tap = ReaderLink.onTap
local original_goto = ReaderLink.onGotoLink
local inside_tap = setmetatable({}, { __mode = "k" })

function ReaderLink:onTap(...)
    local previous = inside_tap[self]
    inside_tap[self] = true
    local ok, result = pcall(original_tap, self, ...)
    inside_tap[self] = previous
    if not ok then error(result, 0) end
    return result
end

function ReaderLink:onGotoLink(link, neglect_current_location, allow_footnote_popup)
    if not inside_tap[self] or not self.ui.rolling
        or not link or not link.xpointer
        or not self.document:isXPointerInDocument(link.xpointer) then
        return original_goto(self, link, neglect_current_location, allow_footnote_popup)
    end

    -- Let KOReader's own detection and rendering handle footnotes first.
    if allow_footnote_popup and self:showAsFootnotePopup(link, neglect_current_location) then
        return true
    end

    -- Consume the tap, and navigate only if the reader confirms.
    UIManager:show(ConfirmBox:new{
        text = "Follow this link to another location in the book?",
        ok_text = "Follow link",
        ok_callback = function()
            original_goto(self, link, neglect_current_location, false)
        end,
    })
    return true
end
