local ADDON, AF = ...
local R = AF.Ref

local ROW_H = 22
local MAX_ROWS = 40
local HEADER_Y = -82   -- column headers (inside the Deals view)
local ROWS_Y = -98     -- first row (inside the Deals view)
local FOOTER_H = 24
local GetInfo = (C_Item and C_Item.GetItemInfo) or GetItemInfo

-- Columns are laid out from the right edge so the panel works at any width;
-- the Item column takes whatever space is left.
local COLS = {
    { key = "seen",   label = "Seen",     w = 44 },
    { key = "sold",   label = "Sold/day", w = 52 },
    { key = "roi",    label = "Return",   w = 46 },
    { key = "profit", label = "Profit",   w = 86 },
    { key = "dep",    label = "Deposit",  w = 70 },
    { key = "sell",   label = "Sell at",  w = 86 },
    { key = "ref",    label = "Usual",    w = 86 },
    { key = "buy",    label = "Buy at",   w = 86 },
}
local GAP = 6
do
    local off = 8
    for _, c in ipairs(COLS) do
        c.off = off
        off = off + c.w + GAP
    end
    COLS.itemRightOff = off
end

local RARITIES = {
    { q = 0, name = "Poor",      hex = "9d9d9d" },
    { q = 1, name = "Common",    hex = "ffffff" },
    { q = 2, name = "Uncommon",  hex = "1eff00" },
    { q = 3, name = "Rare",      hex = "0070dd" },
    { q = 4, name = "Epic",      hex = "a335ee" },
    { q = 5, name = "Legendary", hex = "ff8000" },
}

-- Searching the native auction house ---------------------------------------

function AF:SearchAH(name)
    local ah = _G.AuctionHouseFrame
    if not (ah and ah:IsShown()) then
        self:Print("Open the auction house first.")
        return
    end
    -- leave our tab so the real search results are visible
    self:HideTab()
    local ok = pcall(function()
        if _G.AuctionHouseFrameDisplayMode and ah.SetDisplayMode then
            ah:SetDisplayMode(AuctionHouseFrameDisplayMode.Buy)
        end
        ah.SearchBar.SearchBox:SetText(name)
        ah.SearchBar:StartSearch()
    end)
    if not ok then
        self:Print("Couldn't drive the search box. Search for: " .. name)
    end
end

function AF:SetStatus(text)
    self.statusText = text
    for _, p in ipairs(self.panels or {}) do
        p.status:SetText(text or "")
    end
end

local function ItemName(itemID)
    local name, link, quality, _, _, _, _, _, _, icon = GetInfo(itemID)
    if not name then
        if C_Item and C_Item.RequestLoadItemDataByID then C_Item.RequestLoadItemDataByID(itemID) end
        return "item:" .. itemID, nil, nil, nil
    end
    return name, link, icon, quality
end

local function Ago(t)
    local d = time() - (t or 0)
    if d < 45 then return "now" end
    if d < 3600 then return math.floor(d / 60 + 0.5) .. "m" end
    return math.floor(d / 3600) .. "h"
end

local DEPOSIT_KIND = {
    exact = "quoted by the game for this item",
    measured = "vendor price x the rate measured in game",
    guess = "estimate: the game hasn't quoted a deposit yet",
    unknown = "not known yet (item still loading)",
}

-- The panel (used both inside the auction house tab and standalone) ------------
-- Top bar switches between the views.

local VIEWS = {
    { key = "deals",     label = "Deals",     w = 60 },
    { key = "bulk",      label = "Bulk",      w = 54 },
    { key = "crafts",    label = "Crafts",    w = 62 },
    { key = "scorecard", label = "Scorecard", w = 82 },
    { key = "buy",       label = "Buy",       w = 50 },
    { key = "sell",      label = "Sell",      w = 50 },
    { key = "auctions",  label = "Auctions",  w = 98 }, -- room for the undercut count
}

function AF:BuildPanel(parent)
    local p = CreateFrame("Frame", nil, parent)
    p.views, p.viewButtons = {}, {}

    p.bg = p:CreateTexture(nil, "BACKGROUND")
    p.bg:SetAllPoints()
    p.bg:SetColorTexture(0.06, 0.05, 0.04, 1)

    -- Top bar: view buttons on the left, scan buttons on the right
    local prev
    for i, v in ipairs(VIEWS) do
        local b = CreateFrame("Button", nil, p, "UIPanelButtonTemplate")
        b:SetSize(v.w, 24)
        if prev then b:SetPoint("LEFT", prev, "RIGHT", 4, 0) else b:SetPoint("TOPLEFT", 8, -8) end
        b:SetText(v.label)
        b:SetScript("OnClick", function() p:ShowView(v.key) end)
        p.viewButtons[v.key] = b
        prev = b
    end

    local scan = CreateFrame("Button", nil, p, "UIPanelButtonTemplate")
    scan:SetSize(80, 24)
    scan:SetPoint("TOPRIGHT", -8, -8)
    scan:SetText("Scan AH")
    scan:SetScript("OnClick", function() AF:StartScan() end)
    scan:SetScript("OnEnter", function(self)
        GameTooltip:SetOwner(self, "ANCHOR_BOTTOM")
        GameTooltip:AddLine("Full scan", 1, 1, 1)
        GameTooltip:AddLine("Reads every listing in one go and runs the same rule on all of them. The game allows it about once every 15 minutes.", 0.8, 0.8, 0.8, true)
        GameTooltip:Show()
    end)
    scan:SetScript("OnLeave", function() GameTooltip:Hide() end)
    p.scanButton = scan

    local live = CreateFrame("Button", nil, p, "UIPanelButtonTemplate")
    live:SetSize(124, 24)
    live:SetPoint("RIGHT", scan, "LEFT", -4, 0)
    live:SetText("Start live scan")
    live:SetScript("OnClick", function() AF:ToggleLive("single") end)
    live:SetScript("OnEnter", function(self)
        GameTooltip:SetOwner(self, "ANCHOR_BOTTOM")
        GameTooltip:AddLine("Live scan", 1, 1, 1)
        GameTooltip:AddLine("Checks the watched items one after another, over and over, and tells you the moment one is listed far under its usual price. Runs while this tab is open. It never buys: you click.", 0.8, 0.8, 0.8, true)
        GameTooltip:Show()
    end)
    live:SetScript("OnLeave", function() GameTooltip:Hide() end)
    p.liveButton = live

    -- Window size: makes the whole auction house bigger or smaller (saved).
    local bigger = CreateFrame("Button", nil, p, "UIPanelButtonTemplate")
    bigger:SetSize(24, 20)
    bigger:SetPoint("TOPRIGHT", p, "TOPRIGHT", -8, -34) -- status line row, right end
    bigger:SetText("+")
    bigger:SetScript("OnClick", function() AF:SetAHScale((AF.settings.ahScale or 1) + 0.05, true) end)
    local smaller = CreateFrame("Button", nil, p, "UIPanelButtonTemplate")
    smaller:SetSize(24, 20)
    smaller:SetPoint("RIGHT", bigger, "LEFT", -2, 0)
    smaller:SetText("-")
    smaller:SetScript("OnClick", function() AF:SetAHScale((AF.settings.ahScale or 1) - 0.05, true) end)
    local sizeLabel = p:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    sizeLabel:SetPoint("RIGHT", smaller, "LEFT", -4, 0)
    sizeLabel:SetText("Size")
    for _, b in ipairs({ bigger, smaller }) do
        b:SetScript("OnEnter", function(self)
            GameTooltip:SetOwner(self, "ANCHOR_BOTTOM")
            GameTooltip:AddLine("Auction house size", 1, 1, 1)
            GameTooltip:AddLine("Makes the whole auction house window bigger or smaller. Also /flip scale 1.2", 0.8, 0.8, 0.8, true)
            GameTooltip:Show()
        end)
        b:SetScript("OnLeave", function() GameTooltip:Hide() end)
    end

    p.status = p:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    p.status:SetPoint("TOPLEFT", 10, -38)
    p.status:SetPoint("TOPRIGHT", -96, -38) -- leaves room for the size buttons
    p.status:SetJustifyH("LEFT")
    p.status:SetWordWrap(false)
    p.status:SetText(self.statusText or "")

    -- Views all fill the area under the status line.
    local function newView()
        local f = CreateFrame("Frame", nil, p)
        f:SetPoint("TOPLEFT", p, "TOPLEFT", 0, -58)
        f:SetPoint("BOTTOMRIGHT", p, "BOTTOMRIGHT", 0, 0)
        f:Hide()
        return f
    end

    for _, v in ipairs(VIEWS) do p.views[v.key] = newView() end
    p.dealsView = p.views.deals
    AF:BuildDealsView(p, p.views.deals)
    AF:BuildBulkView(p, p.views.bulk)
    if AF.BuildCraftsView then AF:BuildCraftsView(p, p.views.crafts) end
    if AF.BuildScorecardView then AF:BuildScorecardView(p, p.views.scorecard) end
    if AF.BuildBuyView then AF:BuildBuyView(p, p.views.buy) end
    if AF.BuildSellView then AF:BuildSellView(p, p.views.sell) end
    if AF.BuildAuctionsView then AF:BuildAuctionsView(p, p.views.auctions) end

    function p:ShowView(name)
        if not self.views[name] then name = "deals" end
        self.currentView = name
        for key, view in pairs(self.views) do
            if key == name then view:Show() else view:Hide() end
            self.viewButtons[key]:SetEnabled(key ~= name)
        end
        AF:RefreshUI()
    end

    p:SetScript("OnShow", function(self)
        self:ShowView(self.currentView or "deals")
        if AF.UpdateStatus then AF:UpdateStatus() end
    end)

    self.panels = self.panels or {}
    table.insert(self.panels, p)
    return p
end

-- Deals view: filters, column headers and the list of current finds -----------------

local function MakeCheck(parent, text, tip, onClick)
    local cb = CreateFrame("CheckButton", nil, parent, "UICheckButtonTemplate")
    cb:SetSize(22, 22)
    local label = cb:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    label:SetPoint("LEFT", cb, "RIGHT", 0, 1)
    label:SetText(text)
    cb.label = label
    cb:SetScript("OnClick", function(self) onClick(self:GetChecked() and true or false) end)
    if tip then
        cb:SetScript("OnEnter", function(self)
            GameTooltip:SetOwner(self, "ANCHOR_BOTTOM")
            GameTooltip:AddLine(tip, 0.9, 0.9, 0.9, true)
            GameTooltip:Show()
        end)
        cb:SetScript("OnLeave", function() GameTooltip:Hide() end)
    end
    -- the next control starts after this label
    local spacer = CreateFrame("Frame", nil, parent)
    spacer:SetSize((label:GetStringWidth() or 40) + 8, 1)
    spacer:SetPoint("LEFT", cb, "RIGHT", 0, 0)
    cb.spacer = spacer
    return cb
end

function AF:BuildDealsView(p, v)
    v.offset = 0
    v.rows = {}

    -- Filters. Changing one re-runs the list instantly on what has been found.
    local priceLabel = v:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    priceLabel:SetPoint("TOPLEFT", 10, -8)
    priceLabel:SetText("Max price (gold):")

    local box = CreateFrame("EditBox", nil, v, "InputBoxTemplate")
    box:SetSize(64, 20)
    box:SetPoint("LEFT", priceLabel, "RIGHT", 10, 0)
    box:SetAutoFocus(false)
    box:SetMaxLetters(9)
    local function applyPrice()
        local text = (box:GetText() or ""):gsub("%s", "")
        local g = tonumber(text)
        local new = AF.settings.maxPrice or 0
        if text == "" or (g and g <= 0) then
            new = 0
        elseif g then
            new = math.floor(g * 10000 + 0.5)
        end
        if new == (AF.settings.maxPrice or 0) then return end -- nothing changed (or not a number yet)
        AF.settings.maxPrice = new
        AF:Reanalyze()
    end
    -- The limit applies as you type: no Enter needed, so clicking a scan button straight
    -- after typing can't leave the old saved value in force (and put it back in the box).
    box:SetScript("OnTextChanged", function(self, userInput) if userInput then applyPrice() end end)
    box:SetScript("OnEditFocusLost", function() applyPrice() end)
    box:SetScript("OnEnterPressed", function(self) applyPrice() self:ClearFocus() end)
    box:SetScript("OnEscapePressed", function(self) self:ClearFocus() end)
    v.priceBox = box

    v.checks = {}
    local prev = box
    for i, r in ipairs(RARITIES) do
        local cb = MakeCheck(v, "|cff" .. r.hex .. r.name .. "|r", nil, function(on)
            AF.settings.rarity[r.q] = on
            AF:Reanalyze()
        end)
        cb:SetPoint("LEFT", prev, "RIGHT", i == 1 and 18 or 4, 0)
        prev = cb.spacer
        v.checks[r.q] = cb
    end

    -- Second row: item types, gear, and your gold limit
    v.typeChecks = {}
    prev = nil
    for _, t in ipairs(R.TYPES) do
        if t.key ~= "weapon" and t.key ~= "armor" then
            local cb = MakeCheck(v, t.label, nil, function(on)
                AF.settings.itemTypes[t.key] = on
                AF:Reanalyze()
            end)
            if prev then cb:SetPoint("LEFT", prev, "RIGHT", 4, 0) else cb:SetPoint("TOPLEFT", 6, -30) end
            prev = cb.spacer
            v.typeChecks[t.key] = cb
        end
    end
    v.gearCheck = MakeCheck(v, "Gear",
        "Weapons and armor. Off by default: versions with different stats share one price in the price file, and only about 1 in 10 listed sells.",
        function(on)
            AF.settings.includeGear = on
            AF:Reanalyze()
        end)
    v.gearCheck:SetPoint("LEFT", prev, "RIGHT", 4, 0)
    v.affordCheck = MakeCheck(v, "Only what I can afford",
        "Hides deals that cost more than your gold or more than your per-buy limit (25% of your gold; /flip set maxItemShare).",
        function(on)
            AF.settings.affordOnly = on
            AF:Reanalyze()
        end)
    v.affordCheck:SetPoint("LEFT", v.gearCheck.spacer, "RIGHT", 14, 0)

    -- Third row: the deal popup (Popup.lua)
    v.popupCheck = MakeCheck(v, "Pop up deals with a Buy button when the profit is at least (gold):",
        "While a scan runs, a deal that would make you this much after the cut and deposit appears in its own small window. Single items are bought with one click. Stackables take two, because the game has to quote a price first. The scan waits while your mouse is on the popup. Drag it wherever you like.",
        function(on)
            AF.settings.popup = on
            AF.Popup.skipped = {}
            AF.Popup.Refresh()
        end)
    v.popupCheck:SetPoint("TOPLEFT", 6, -54)
    local least = CreateFrame("EditBox", nil, v, "InputBoxTemplate")
    least:SetSize(64, 20)
    least:SetPoint("LEFT", v.popupCheck.spacer, "RIGHT", 6, 0)
    least:SetAutoFocus(false)
    least:SetMaxLetters(9)
    local function applyLeast()
        local text = (least:GetText() or ""):gsub("%s", "")
        local g = text == "" and 0 or tonumber(text)
        if not g or g < 0 then return end -- not a number (yet)
        AF.settings.popupProfit = math.floor(g * 10000 + 0.5)
        AF.Popup.Refresh()
    end
    -- unlike the max price this waits until you are done typing: "1" on the way to "10"
    -- would pop up things you didn't ask for
    least:SetScript("OnEditFocusLost", applyLeast)
    least:SetScript("OnEnterPressed", function(self) self:ClearFocus() end)
    least:SetScript("OnEscapePressed", function(self) self:ClearFocus() end)
    v.popupBox = least

    function v:SyncControls()
        local s = AF.settings
        if not s then return end
        if not self.priceBox:HasFocus() then
            local mp = s.maxPrice or 0
            self.priceBox:SetText(mp > 0 and tostring(mp / 10000) or "")
            self.priceBox:SetCursorPosition(0)
        end
        for q, cb in pairs(self.checks) do
            cb:SetChecked(s.rarity[q] ~= false)
        end
        for key, cb in pairs(self.typeChecks) do
            cb:SetChecked(s.itemTypes[key] ~= false)
        end
        self.gearCheck:SetChecked(s.includeGear and true or false)
        self.affordCheck:SetChecked(s.affordOnly and true or false)
        self.popupCheck:SetChecked(s.popup and true or false)
        if not self.popupBox:HasFocus() then
            self.popupBox:SetText(tostring((s.popupProfit or 0) / 10000))
            self.popupBox:SetCursorPosition(0)
        end
    end

    for _, col in ipairs(COLS) do
        local h = v:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
        h:SetPoint("TOPRIGHT", v, "TOPRIGHT", -col.off, HEADER_Y)
        h:SetWidth(col.w)
        h:SetJustifyH("RIGHT")
        h:SetText(col.label)
    end
    local ih = v:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    ih:SetPoint("TOPLEFT", v, "TOPLEFT", 28, HEADER_Y)
    ih:SetText("Item")

    v.footer = v:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    v.footer:SetPoint("BOTTOMLEFT", 10, 8)
    v.footer:SetPoint("BOTTOMRIGHT", -10, 8)
    v.footer:SetJustifyH("LEFT")
    v.footer:SetWordWrap(false)

    -- Shown in the middle while the list is empty
    v.empty = v:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
    v.empty:SetPoint("TOPLEFT", 40, ROWS_Y - 30)
    v.empty:SetPoint("TOPRIGHT", -40, ROWS_Y - 30)
    v.empty:SetJustifyH("CENTER")
    v.empty:SetWordWrap(true)
    v.empty:SetSpacing(4)

    -- Rows are created on demand to fit however tall the view is.
    function v:EnsureRows()
        local avail = self:GetHeight() + ROWS_Y - FOOTER_H
        local n = math.max(1, math.min(MAX_ROWS, math.floor(avail / ROW_H)))
        self.numRows = n
        for i = #self.rows + 1, n do
            self.rows[i] = AF:BuildRow(self, i)
        end
    end

    v:EnableMouseWheel(true)
    v:SetScript("OnMouseWheel", function(self, delta)
        local max = math.max(0, #(AF.deals or {}) - (self.numRows or 1))
        self.offset = math.min(max, math.max(0, self.offset - delta * 3))
        self:Refresh()
    end)
    v:SetScript("OnSizeChanged", function(self) if self:IsVisible() then self:Refresh() end end)

    function v:EmptyText()
        if not R.HasData() then
            return "|cffff4040No price file.|r\nRun tools\\update_prices.py on your PC (or set up the hourly task from the README), then type /reload."
        end
        if not R.Fresh() then
            return "|cffff4040The price file is " .. R.AgeText() .. ".|r\nNothing is called a deal on old prices. Run tools\\update_prices.py, then type /reload."
        end
        if AF.live and AF.live.running then
            return "Watching. Nothing is listed far enough under its usual price right now.\n|cffc0c0c0That is normal: in testing a real one turned up a few times an hour across the whole house. You'll hear a sound and see it here.|r"
        end
        if not AF.ahOpen then return "Open the auction house, then press Start live scan." end
        return "Press |cffffd100Start live scan|r and leave this tab open.\n|cffc0c0c0It watches items with steady prices and daily sales, and flags a listing that is 25% or more under the usual price (20% on fast sellers) while the next listing is still at the old price.|r"
    end

    function v:Refresh()
        self:EnsureRows()
        local deals = AF.deals or {}
        local max = math.max(0, #deals - self.numRows)
        if self.offset > max then self.offset = max end

        for i, row in ipairs(self.rows) do
            local deal = i <= self.numRows and deals[self.offset + i] or nil
            row.deal = deal
            if deal then
                local name, _, icon, quality = ItemName(deal.itemID)
                if quality and ITEM_QUALITY_COLORS and ITEM_QUALITY_COLORS[quality] then
                    name = ITEM_QUALITY_COLORS[quality].hex .. name .. "|r"
                end
                if deal.thin then name = "|cffff9a33thin|r " .. name end
                if deal.overBudget then name = "|cffff9a33!|r " .. name end
                row.icon:SetTexture(icon or 134400)
                row.cells.item:SetText(name)
                row.cells.buy:SetText(AF.FormatMoney(deal.cost))
                row.cells.ref:SetText(AF.FormatMoney(deal.ref))
                row.cells.sell:SetText(AF.FormatMoney(deal.exit))
                local depText = AF.FormatMoney(deal.deposit)
                if deal.depositKind == "guess" or deal.depositKind == "unknown" then depText = "~" .. depText end
                row.cells.dep:SetText(depText)
                row.cells.profit:SetText(AF.FormatMoney(deal.profit))
                row.cells.roi:SetText(string.format("%d%%", deal.roi * 100))
                row.cells.sold:SetText(tostring(deal.sold or "?"))
                row.cells.seen:SetText(Ago(deal.seen))
                row:Show()
            else
                row:Hide()
            end
        end

        local cut = math.floor((AF.settings.cut or 0) * 100 + 0.5)
        local fails = AF.settings.failPosts or 1
        if #deals > 0 then
            self.empty:SetText("")
            self.footer:SetText(string.format(
                "%d-%d of %d%s  -  Profit = sale price less the %d%% cut, the buy price and %d lost deposit%s  -  click a row to check it live and buy  -  %s",
                self.offset + 1, math.min(#deals, self.offset + self.numRows), #deals,
                AF:HiddenText() ~= "" and ("  -  " .. AF:HiddenText()) or "", cut, fails,
                fails == 1 and "" or "s", R.SourceText()))
        else
            local hidden = AF:HiddenText()
            self.empty:SetText(hidden ~= "" and (hidden .. "\n|cffc0c0c0Change the max price, the boxes above or \"Only what I can afford\" to see them.|r")
                or self:EmptyText())
            self.footer:SetText(R.SourceText())
        end
    end

    v:SetScript("OnShow", function(self)
        self:SyncControls()
        self:Refresh()
    end)
end

function AF:BuildRow(view, i)
    local row = CreateFrame("Button", nil, view)
    row:SetHeight(ROW_H)
    row:SetPoint("TOPLEFT", view, "TOPLEFT", 6, ROWS_Y - (i - 1) * ROW_H)
    row:SetPoint("TOPRIGHT", view, "TOPRIGHT", -6, ROWS_Y - (i - 1) * ROW_H)
    row:RegisterForClicks("LeftButtonUp")

    local hl = row:CreateTexture(nil, "HIGHLIGHT")
    hl:SetAllPoints()
    hl:SetColorTexture(1, 1, 1, 0.12)

    row.icon = row:CreateTexture(nil, "ARTWORK")
    row.icon:SetSize(18, 18)
    row.icon:SetPoint("LEFT", 2, 0)

    row.cells = {}
    for _, col in ipairs(COLS) do
        local fs = row:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
        fs:SetPoint("RIGHT", row, "RIGHT", -(col.off - 6), 0)
        fs:SetWidth(col.w)
        fs:SetJustifyH("RIGHT")
        fs:SetWordWrap(false)
        row.cells[col.key] = fs
    end
    local item = row:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    item:SetPoint("LEFT", row, "LEFT", 26, 0)
    item:SetPoint("RIGHT", row, "RIGHT", -(COLS.itemRightOff - 6), 0)
    item:SetJustifyH("LEFT")
    item:SetWordWrap(false)
    row.cells.item = item

    row:SetScript("OnClick", function(btn)
        local deal = btn.deal
        if not deal then return end
        local name, link = ItemName(deal.itemID)
        if IsShiftKeyDown() and link and HandleModifiedItemClick then
            HandleModifiedItemClick(link)
        elseif IsControlKeyDown() then
            AF:SearchAH(name) -- the normal auction house search
        else
            AF:OpenBuy(deal.itemID)
        end
    end)
    row:SetScript("OnEnter", function(btn)
        local d = btn.deal
        if not d then return end
        local s = AF.settings
        local cut = s.cut or 0.05
        GameTooltip:SetOwner(btn, "ANCHOR_RIGHT")
        GameTooltip:SetItemByID(d.itemID)
        GameTooltip:AddLine(" ")
        GameTooltip:AddDoubleLine("Buy at", AF.FormatMoney(d.cost), 1, 1, 1, 1, 1, 1)
        GameTooltip:AddDoubleLine("Usual price (steady for 8h)", AF.FormatMoney(d.ref), 1, 1, 1, 1, 1, 1)
        GameTooltip:AddDoubleLine("Next listing", AF.FormatMoney(d.next), 1, 1, 1, 1, 1, 1)
        if (d.paid or 0) > 0 then
            GameTooltip:AddDoubleLine("Buyers paid (24h average)", AF.FormatMoney(d.paid), 1, 1, 1, 1, 1, 1)
        end
        if d.week then
            GameTooltip:AddDoubleLine("Buyers paid (" .. R.WeekText() .. ")", AF.FormatMoney(d.week), 1, 1, 1, 1, 1, 1)
        end
        GameTooltip:AddDoubleLine("Relist at", AF.FormatMoney(d.exit), 1, 1, 1, 1, 1, 1)
        GameTooltip:AddDoubleLine(string.format("AH cut (%d%%)", cut * 100 + 0.5), "-" .. AF.FormatMoney(d.exit * cut), 1, 1, 1, 1, 0.6, 0.6)
        GameTooltip:AddDoubleLine(string.format("Deposit x %d failed posting%s", s.failPosts or 1, (s.failPosts or 1) == 1 and "" or "s"),
            "-" .. AF.FormatMoney(d.depositCost), 1, 1, 1, 1, 0.6, 0.6)
        GameTooltip:AddLine("  " .. (DEPOSIT_KIND[d.depositKind or "guess"] or ""), 0.6, 0.6, 0.6, true)
        GameTooltip:AddDoubleLine("Profit", AF.FormatMoney(d.profit), 1, 1, 1, 0.2, 1, 0.2)
        local mark = R.MarkText(d)
        if mark then GameTooltip:AddLine(mark, 1, 1, 1, true) end
        if d.overBudget then
            for _, b in ipairs(d.budget) do GameTooltip:AddLine("Over your limit: " .. b.text, 1, 0.6, 0.2, true) end
        end
        GameTooltip:AddLine(" ")
        GameTooltip:AddLine("Click: check the live listings and buy", 0.6, 0.8, 1)
        GameTooltip:AddLine("Ctrl-click: normal auction house search", 0.6, 0.8, 1)
        GameTooltip:AddLine("Shift-click: link in chat", 0.6, 0.8, 1)
        GameTooltip:Show()
    end)
    row:SetScript("OnLeave", function() GameTooltip:Hide() end)
    return row
end

-- Bulk view: cheap groups of stackable trade goods ------------------------------------
-- A group of units listed well under the usual price, with the old price still standing
-- right behind it. The buy is the WHOLE group (anything left would sit in front of your
-- own listing), relisted just under the next price.

local BULK_COLS = {
    { key = "seen",   label = "Seen",        w = 40 },
    { key = "sold",   label = "Sold/day",    w = 56 },
    { key = "roi",    label = "Return",      w = 44 },
    { key = "profit", label = "Profit",      w = 80 },
    { key = "dep",    label = "Deposit",     w = 66 },
    { key = "sell",   label = "Sell each",   w = 72 },
    { key = "avg",    label = "Avg each",    w = 72 },
    { key = "cost",   label = "Buy all for", w = 80 },
    { key = "units",  label = "Units",       w = 44 },
}
do
    local off = 8
    for _, c in ipairs(BULK_COLS) do
        c.off = off
        off = off + c.w + GAP
    end
    BULK_COLS.itemRightOff = off
end
local BULK_HEADER_Y, BULK_ROWS_Y = -58, -74

function AF:BuildBulkView(p, v)
    v.offset = 0
    v.rows = {}

    local scan = CreateFrame("Button", nil, v, "UIPanelButtonTemplate")
    scan:SetSize(150, 22)
    scan:SetPoint("TOPLEFT", 8, -6)
    scan:SetText("Scan trade goods")
    scan:SetScript("OnClick", function() AF:ToggleLive("bulk") end)
    scan:SetScript("OnEnter", function(self)
        GameTooltip:SetOwner(self, "ANCHOR_BOTTOM")
        GameTooltip:AddLine("Scan trade goods", 1, 1, 1)
        GameTooltip:AddLine("Looks up ore, herbs, cloth, leather and other stackable trade goods one after another, over and over, and lists any with a cheap group sitting under the usual price. Runs while this tab is open (the Deals live scan pauses meanwhile). It never buys: you click.", 0.8, 0.8, 0.8, true)
        GameTooltip:Show()
    end)
    scan:SetScript("OnLeave", function() GameTooltip:Hide() end)
    v.scanButton = scan

    v.allCheck = MakeCheck(v, "Other stackables too",
        "Also watch stackable consumables and anything else that stacks (potions, food, ...), not only trade goods.",
        function(on)
            AF.settings.bulkAll = on
            if AF.live.running and AF.live.kind == "bulk" then
                AF:StopLive(true)
                AF:StartLive("bulk")
            end
        end)
    v.allCheck:SetPoint("LEFT", scan, "RIGHT", 12, 0)
    v.affordCheck = MakeCheck(v, "Only what I can afford",
        "Hides groups that cost more than your gold or more than your per-buy limit (25% of your gold; /flip set maxItemShare). A group has to be bought whole, so there is no cheaper half-measure.",
        function(on)
            AF.settings.affordOnly = on
            AF:Reanalyze()
        end)
    v.resetCheck = MakeCheck(v, "Resets",
        "Also look for a thin floor you could buy out and relist above the usual price. Nothing here is cheap: it is a bet that the price stays up long enough to sell. In this house's history a raised price held for three hours about half the time, and things sold at a fifth of the usual rate while it did, so only small groups qualify (3% of a day's sales; /flip set resetShare) and every row shows what it costs if the stock has to go back at the usual price.",
        function(on)
            AF.settings.resets = on
            if on and not R.HasDepth() then
                AF:Print("Resets need a newer price file. Run tools\\update_prices.py --force on your PC, then /reload.")
            end
            if AF.live.running and AF.live.kind == "bulk" then
                AF:StopLive(true)
                AF:StartLive("bulk")
            end
            AF:Reanalyze()
        end)
    v.resetCheck:SetPoint("LEFT", v.allCheck.spacer, "RIGHT", 12, 0)
    v.affordCheck:ClearAllPoints()
    v.affordCheck:SetPoint("LEFT", v.resetCheck.spacer, "RIGHT", 12, 0)

    v.hint = v:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    v.hint:SetPoint("TOPLEFT", 10, -34)
    v.hint:SetPoint("TOPRIGHT", -10, -34)
    v.hint:SetJustifyH("LEFT")
    v.hint:SetWordWrap(false)

    for _, col in ipairs(BULK_COLS) do
        local h = v:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
        h:SetPoint("TOPRIGHT", v, "TOPRIGHT", -col.off, BULK_HEADER_Y)
        h:SetWidth(col.w)
        h:SetJustifyH("RIGHT")
        h:SetText(col.label)
    end
    local ih = v:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    ih:SetPoint("TOPLEFT", v, "TOPLEFT", 28, BULK_HEADER_Y)
    ih:SetText("Item")

    v.footer = v:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    v.footer:SetPoint("BOTTOMLEFT", 10, 8)
    v.footer:SetPoint("BOTTOMRIGHT", -10, 8)
    v.footer:SetJustifyH("LEFT")
    v.footer:SetWordWrap(false)

    v.empty = v:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
    v.empty:SetPoint("TOPLEFT", 40, BULK_ROWS_Y - 30)
    v.empty:SetPoint("TOPRIGHT", -40, BULK_ROWS_Y - 30)
    v.empty:SetJustifyH("CENTER")
    v.empty:SetWordWrap(true)
    v.empty:SetSpacing(4)

    local function makeRow(i)
        local row = CreateFrame("Button", nil, v)
        row:SetHeight(ROW_H)
        row:SetPoint("TOPLEFT", v, "TOPLEFT", 6, BULK_ROWS_Y - (i - 1) * ROW_H)
        row:SetPoint("TOPRIGHT", v, "TOPRIGHT", -6, BULK_ROWS_Y - (i - 1) * ROW_H)
        row:RegisterForClicks("LeftButtonUp")
        local hl = row:CreateTexture(nil, "HIGHLIGHT")
        hl:SetAllPoints()
        hl:SetColorTexture(1, 1, 1, 0.12)
        row.icon = row:CreateTexture(nil, "ARTWORK")
        row.icon:SetSize(18, 18)
        row.icon:SetPoint("LEFT", 2, 0)
        row.cells = {}
        for _, col in ipairs(BULK_COLS) do
            local fs = row:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
            fs:SetPoint("RIGHT", row, "RIGHT", -(col.off - 6), 0)
            fs:SetWidth(col.w)
            fs:SetJustifyH("RIGHT")
            fs:SetWordWrap(false)
            row.cells[col.key] = fs
        end
        local item = row:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
        item:SetPoint("LEFT", row, "LEFT", 26, 0)
        item:SetPoint("RIGHT", row, "RIGHT", -(BULK_COLS.itemRightOff - 6), 0)
        item:SetJustifyH("LEFT")
        item:SetWordWrap(false)
        row.cells.item = item

        row:SetScript("OnClick", function(btn)
            local d = btn.deal
            if not d then return end
            local name, link = ItemName(d.itemID)
            if IsShiftKeyDown() and link and HandleModifiedItemClick then
                HandleModifiedItemClick(link)
            elseif IsControlKeyDown() then
                AF:SearchAH(name)
            else
                AF:OpenBuy(d.itemID)
            end
        end)
        row:SetScript("OnEnter", function(btn)
            local d = btn.deal
            if not d then return end
            local s = AF.settings
            local cut = s.cut or 0.05
            local fails = s.failPosts or 1
            GameTooltip:SetOwner(btn, "ANCHOR_RIGHT")
            GameTooltip:SetItemByID(d.itemID)
            GameTooltip:AddLine(" ")
            GameTooltip:AddDoubleLine(string.format("Buy all %d under the usual price", d.qty), AF.FormatMoney(d.cost), 1, 1, 1, 1, 1, 1)
            GameTooltip:AddDoubleLine("  average each / dearest each", AF.FormatMoney(d.buy) .. " / " .. AF.FormatMoney(d.top or d.buy), 0.8, 0.8, 0.8, 0.8, 0.8, 0.8)
            GameTooltip:AddDoubleLine("Usual price (steady for 8h)", AF.FormatMoney(d.ref), 1, 1, 1, 1, 1, 1)
            GameTooltip:AddDoubleLine("Next listing", AF.FormatMoney(d.next), 1, 1, 1, 1, 1, 1)
            if (d.paid or 0) > 0 then
                GameTooltip:AddDoubleLine("Buyers paid (24h average)", AF.FormatMoney(d.paid), 1, 1, 1, 1, 1, 1)
            end
            GameTooltip:AddDoubleLine(string.format("Relist %d at", d.qty), AF.FormatMoney(d.exit) .. " each", 1, 1, 1, 1, 1, 1)
            GameTooltip:AddDoubleLine(string.format("AH cut (%d%%)", cut * 100 + 0.5), "-" .. AF.FormatMoney(d.exit * cut * d.qty), 1, 1, 1, 1, 0.6, 0.6)
            GameTooltip:AddDoubleLine(string.format("Deposit x %d failed posting%s", fails, fails == 1 and "" or "s"),
                "-" .. AF.FormatMoney(d.depositCost * d.qty), 1, 1, 1, 1, 0.6, 0.6)
            GameTooltip:AddLine("  " .. (DEPOSIT_KIND[d.depositKind or "guess"] or ""), 0.6, 0.6, 0.6, true)
            GameTooltip:AddDoubleLine(d.reset and "Profit if it all sells there" or "Profit", AF.FormatMoney(d.profit), 1, 1, 1, 0.2, 1, 0.2)
            if d.reset then
                GameTooltip:AddDoubleLine("If it goes back at the usual price", AF.FormatMoney(d.worst or 0), 1, 1, 1, 1, 0.4, 0.4)
                GameTooltip:AddLine(string.format("A reset: nothing here is cheap. You buy the floor and relist %d%% above the usual price, betting it holds until this sells.",
                    math.floor((d.raise or 0) * 100 + 0.5)), 1, 0.82, 0, true)
            end
            GameTooltip:AddLine(string.format("%d units is %d%% of the %d sold in the last day.", d.qty,
                math.floor(d.qty / math.max(1, d.sold or 1) * 100 + 0.5), d.sold or 0), 0.8, 0.8, 0.8, true)
            if d.overBudget then
                for _, b in ipairs(d.budget) do GameTooltip:AddLine("Over your limit: " .. b.text, 1, 0.6, 0.2, true) end
            end
            GameTooltip:AddLine(" ")
            GameTooltip:AddLine("Click: check the live listings and buy the group", 0.6, 0.8, 1)
            GameTooltip:Show()
        end)
        row:SetScript("OnLeave", function() GameTooltip:Hide() end)
        return row
    end

    v:EnableMouseWheel(true)
    v:SetScript("OnMouseWheel", function(self, delta)
        local max = math.max(0, #(AF.bulkDeals or {}) - (self.numRows or 1))
        self.offset = math.min(max, math.max(0, self.offset - delta * 3))
        self:Refresh()
    end)
    v:SetScript("OnSizeChanged", function(self) if self:IsVisible() then self:Refresh() end end)

    function v:EmptyText()
        if not R.HasData() then
            return "|cffff4040No price file.|r\nRun tools\\update_prices.py on your PC, then type /reload."
        end
        if not R.Fresh() then
            return "|cffff4040The price file is " .. R.AgeText() .. ".|r\nNothing is called a deal on old prices. Run tools\\update_prices.py, then type /reload."
        end
        if AF.live.running and AF.live.kind == "bulk" then
            return "Watching. No trade good has a cheap group under its usual price right now.\n|cffc0c0c0Cheap lots of trade goods are usually small and go fast, so they come and go. You'll hear a sound when one shows up.|r"
        end
        if not AF.ahOpen then return "Open the auction house, then press Scan trade goods." end
        return "Press |cffffd100Scan trade goods|r and leave this tab open.\n|cffc0c0c0It lists ore, herbs, cloth and the like where a group of units is listed 20% or more under the usual price while the next listing is still at the old price, and the group is small enough to resell (at most 10% of a day's sales).|r"
    end

    function v:Refresh()
        local s = AF.settings
        local running = AF.live.running and AF.live.kind == "bulk"
        self.scanButton:SetText(running and "Stop trade goods scan" or "Scan trade goods")
        self.allCheck:SetChecked(s.bulkAll and true or false)
        self.resetCheck:SetChecked(s.resets and true or false)
        self.affordCheck:SetChecked(s.affordOnly and true or false)
        self.hint:SetText((s.resets and not R.HasDepth())
            and "|cffff4040Resets need a newer price file: run tools\\update_prices.py --force on your PC, then /reload.|r"
            or string.format(
            "|cffc0c0c0Buy the whole group under the usual price, relist just under the next listing. Profit is after the %d%% cut and %d lost deposit%s on every unit.|r",
            (s.cut or 0.05) * 100 + 0.5, s.failPosts or 1, (s.failPosts or 1) == 1 and "" or "s"))

        local avail = self:GetHeight() + BULK_ROWS_Y - FOOTER_H
        local n = math.max(1, math.min(MAX_ROWS, math.floor(avail / ROW_H)))
        self.numRows = n
        for i = #self.rows + 1, n do self.rows[i] = makeRow(i) end

        local deals = AF.bulkDeals or {}
        local max = math.max(0, #deals - n)
        if self.offset > max then self.offset = max end
        for i, row in ipairs(self.rows) do
            local d = i <= n and deals[self.offset + i] or nil
            row.deal = d
            if d then
                local name, _, icon, quality = ItemName(d.itemID)
                if quality and ITEM_QUALITY_COLORS and ITEM_QUALITY_COLORS[quality] then
                    name = ITEM_QUALITY_COLORS[quality].hex .. name .. "|r"
                end
                if d.overBudget then name = "|cffff9a33!|r " .. name end
                if d.reset then name = "|cffffd100Reset|r " .. name end
                row.icon:SetTexture(icon or 134400)
                row.cells.item:SetText(name)
                row.cells.units:SetText(tostring(d.qty))
                row.cells.cost:SetText(AF.FormatMoney(d.cost))
                row.cells.avg:SetText(AF.FormatMoney(d.buy))
                row.cells.sell:SetText(AF.FormatMoney(d.exit))
                local depText = AF.FormatMoney(d.depositCost * d.qty)
                if d.depositKind == "guess" or d.depositKind == "unknown" then depText = "~" .. depText end
                row.cells.dep:SetText(depText)
                row.cells.profit:SetText(AF.FormatMoney(d.profit))
                row.cells.roi:SetText(string.format("%d%%", d.roi * 100))
                row.cells.sold:SetText(tostring(d.sold or "?"))
                row.cells.seen:SetText(Ago(d.seen))
                row:Show()
            else
                row:Hide()
            end
        end

        if #deals > 0 then
            self.empty:SetText("")
            local hidden = (AF.hiddenBulk or 0) > 0 and ("  -  " .. AF.hiddenBulk .. " over your limit hidden") or ""
            self.footer:SetText(string.format("%d-%d of %d%s  -  click a row to check it live and buy  -  %s",
                self.offset + 1, math.min(#deals, self.offset + n), #deals, hidden, R.SourceText()))
        else
            self.empty:SetText(self:EmptyText())
            self.footer:SetText(((AF.hiddenBulk or 0) > 0 and (AF.hiddenBulk .. " over your limit hidden  -  ") or "") .. R.SourceText())
        end
    end

    v:SetScript("OnShow", function(self) self:Refresh() end)
end

function AF:RefreshUI()
    for _, p in ipairs(self.panels or {}) do
        p.liveButton:SetText(self.live and self.live.running and self.live.kind ~= "bulk"
            and "Stop live scan" or "Start live scan")
        if p:IsVisible() then
            local v = p.currentView and p.views[p.currentView]
            if v and v.SyncControls then v:SyncControls() end
            if v and v.Refresh then v:Refresh() end
        end
    end
end

-- Jump to the Buy view for an item (from a deal row).
function AF:OpenBuy(itemID, qty)
    local panel = self.tabPanel
    if not (self.ahOpen and panel and panel:IsShown()) then
        self:Print("Open the auction house (Flipper tab) to buy.")
        return
    end
    -- remember which list we came from so the Buy view's Back button returns there
    if panel.currentView and panel.currentView ~= "buy" then self.buyReturn = panel.currentView end
    panel:ShowView("buy")
    if self.BuyTarget then self:BuyTarget(itemID, qty) end
end

-- Tab badge: number of your auctions that are currently undercut.
function AF:OnUndercutBadge(n)
    if self.tab then
        self.tab:SetText(n > 0 and ("Flipper |cffff4040(" .. n .. ")|r") or "Flipper")
        if PanelTemplates_TabResize then pcall(PanelTemplates_TabResize, self.tab, 20, nil, 70) end
    end
    for _, p in ipairs(self.panels or {}) do
        p.viewButtons.auctions:SetText(n > 0 and ("Auctions |cffff4040(" .. n .. ")|r") or "Auctions")
    end
end

-- Standalone window (for use away from the auction house) ----------------------

function AF:CreateWindow()
    if self.window then return self.window end

    local f = CreateFrame("Frame", "AuctionFlipperFrame", UIParent, "BasicFrameTemplateWithInset")
    f:SetSize(860, 500)
    f:SetPoint("CENTER")
    f:SetMovable(true)
    f:EnableMouse(true)
    f:RegisterForDrag("LeftButton")
    f:SetScript("OnDragStart", f.StartMoving)
    f:SetScript("OnDragStop", f.StopMovingOrSizing)
    f:SetFrameStrata("HIGH")
    f:Hide()
    tinsert(UISpecialFrames, "AuctionFlipperFrame")

    local title = "Auction Flipper"
    if f.SetTitle then f:SetTitle(title)
    elseif f.TitleText then f.TitleText:SetText(title) end

    local panel = self:BuildPanel(f)
    panel:SetPoint("TOPLEFT", f, "TOPLEFT", 8, -26)
    panel:SetPoint("BOTTOMRIGHT", f, "BOTTOMRIGHT", -8, 8)

    self.window = f
    self.windowPanel = panel
    return f
end

-- Opens a view by name (in the auction house tab, or the standalone window).
function AF:OpenView(name)
    local ah = _G.AuctionHouseFrame
    local panel
    if ah and ah:IsShown() and self:CreateTab() then
        if not self.tabPanel:IsShown() then self:ShowTab() end
        panel = self.tabPanel
    else
        local f = self:CreateWindow()
        f:Show()
        panel = self.windowPanel
    end
    panel:ShowView(name)
end

-- Auction house tab --------------------------------------------------------------

local TAB_ID = "AuctionFlipper"

function AF:CreateTab()
    if self.tabPanel then return true end
    local ah = _G.AuctionHouseFrame
    if not ah then return false end

    -- Content panel. While our tab is selected the auction house's own content
    -- is hidden (see ShowTab), so this can use the whole area under the title.
    local panel = self:BuildPanel(ah)
    panel:SetPoint("TOPLEFT", ah, "TOPLEFT", 6, -62)
    panel:SetPoint("BOTTOMRIGHT", ah, "BOTTOMRIGHT", -8, 22)
    panel:SetFrameLevel(ah:GetFrameLevel() + 50)
    panel:EnableMouse(true) -- don't let clicks fall through
    panel:Hide()
    self.tabPanel = panel

    -- Preferred: LibAHTab, the shared library other auction house addons (e.g.
    -- Auctionator) use for their tabs. Using it keeps all the extra tabs in one
    -- evenly spaced row and handles selecting/deselecting for us.
    local lib = LibStub and LibStub("LibAHTab-1-0", true)
    if lib and type(ah.Tabs) == "table" then
        local ok = pcall(lib.CreateTab, lib, TAB_ID, panel, "Flipper", "Auction Flipper")
        if ok then
            self.tabLib = lib
            self.tab = lib:GetButton(TAB_ID)
            return true
        end
    end

    -- Fallback when LibAHTab isn't loaded: same mechanism, our own tab button.
    local ok, tab = pcall(CreateFrame, "Button", "AuctionFlipperTab", ah,
        "AuctionHouseFrameDisplayModeTabTemplate")
    if not (ok and tab) then
        tab = CreateFrame("Button", "AuctionFlipperTab", ah, "UIPanelButtonTemplate")
        tab:SetSize(90, 24)
    end
    tab:SetText("Flipper")
    if PanelTemplates_TabResize then pcall(PanelTemplates_TabResize, tab, 20, nil, 70) end
    tab:SetPoint("TOPRIGHT", ah, "BOTTOMRIGHT", -14, 2)
    tab:SetScript("OnClick", function() AF:ShowTab() end)
    self.tab = tab
    if PanelTemplates_DeselectTab then pcall(PanelTemplates_DeselectTab, tab) end

    -- Any other tab (or mode change) closes our panel.
    if ah.SetDisplayMode then
        hooksecurefunc(ah, "SetDisplayMode", function(_, mode)
            if mode ~= nil and #mode > 0 and AF.tabPanel:IsShown() then
                AF.tabPanel:Hide()
                if PanelTemplates_DeselectTab then pcall(PanelTemplates_DeselectTab, AF.tab) end
            end
        end)
    end
    return true
end

-- Selects our tab. "SetDisplayMode({})" is the auction house's way of switching
-- every one of its own panels off; our panel then fills the space.
function AF:ShowTab()
    local ah = _G.AuctionHouseFrame
    if not (ah and ah:IsShown()) then return end
    if not self:CreateTab() then return end
    if self.tabLib then
        local ok, err = pcall(self.tabLib.SetSelected, self.tabLib, TAB_ID)
        if not ok then self:Print("Couldn't open the tab: " .. tostring(err)) end
        return
    end
    pcall(ah.SetDisplayMode, ah, {})
    ah.displayMode = nil
    if type(ah.Tabs) == "table" and PanelTemplates_DeselectTab then
        for _, t in ipairs(ah.Tabs) do pcall(PanelTemplates_DeselectTab, t) end
    end
    if PanelTemplates_SelectTab then pcall(PanelTemplates_SelectTab, self.tab) end
    if ah.SetTitle then ah:SetTitle("Auction Flipper") end
    self.tabPanel:Show()
end

-- Leaves our tab. silent = just hide (used when the auction house closes);
-- otherwise go back to the normal Buy tab.
function AF:HideTab(silent)
    if not self.tabPanel then return end
    local ah = _G.AuctionHouseFrame
    if self.tabPanel:IsShown() and not silent and ah and ah.SetDisplayMode and _G.AuctionHouseFrameDisplayMode then
        pcall(ah.SetDisplayMode, ah, AuctionHouseFrameDisplayMode.Buy) -- hides our panel via the tab library
    end
    if self.tabPanel:IsShown() then self.tabPanel:Hide() end
    if self.tab and PanelTemplates_DeselectTab then pcall(PanelTemplates_DeselectTab, self.tab) end
end

function AF:ToggleUI()
    local ah = _G.AuctionHouseFrame
    if ah and ah:IsShown() and self:CreateTab() then
        if self.tabPanel:IsShown() then self:HideTab() else self:ShowTab() end
        return
    end
    local f = self:CreateWindow()
    if f:IsShown() then f:Hide() else f:Show() end
end

-- Auction house window size. Scales Blizzard's frame (it grows from its top-left
-- corner); not changed during combat.
function AF:ApplyAHScale()
    local ah = _G.AuctionHouseFrame
    if not ah or (InCombatLockdown and InCombatLockdown()) then return end
    pcall(ah.SetScale, ah, self.settings.ahScale or 1)
end

function AF:SetAHScale(n, quiet)
    n = math.floor(n * 100 + 0.5) / 100
    if n < 0.6 then n = 0.6 elseif n > 1.6 then n = 1.6 end
    self.settings.ahScale = n
    self:ApplyAHScale()
    if not quiet then self:Print(string.format("Auction house size: %d%%", n * 100)) end
end

function AF:OnAuctionHouseShow()
    self:ApplyAHScale()
    if not self:CreateTab() then return end
    self.Market.OnOpen()
    self.Popup.OnOpen()
    -- measure what the game charges for deposits (a few quotes, no cost)
    C_Timer.After(1.5, function()
        if AF.ahOpen then pcall(R.Calibrate) end
    end)
    if not self.warnedData and not R.Fresh() then
        self.warnedData = true
        self:Print(R.HasData()
            and ("The price file is " .. R.AgeText() .. ". Run tools\\update_prices.py, then /reload, before flipping.")
            or "No price file yet. Run tools\\update_prices.py on your PC, then /reload.")
    end
    self:UpdateStatus()
    if self.settings.autoOpen then
        -- wait a moment so the auction house finishes selecting its default tab first
        C_Timer.After(0.3, function()
            if AF.ahOpen then AF:ShowTab() end
        end)
    end
    -- a scan that was running when you closed the auction house a moment ago carries on
    self:ResumeLive()
end

function AF:OnAuctionHouseClosed()
    self:HoldLive() -- before the tab is hidden: it remembers whether you were on it
    self:StopLive(true)
    self.Craft.StopUpdate()
    self.Market.OnClose()
    self.Popup.OnClose()
    self:HideTab(true)
end

-- Your gold changed: limits changed, so re-check what is on screen.
AF:RegisterEvent("PLAYER_MONEY", function(self)
    for _, v in pairs(self.finds or {}) do R.ApplyBudget(v) end
    if self.Reanalyze then self:Reanalyze() end
    if self.OnMoneyChangedBuy then self:OnMoneyChangedBuy() end
end)

-- Tooltip --------------------------------------------------------------------

-- The item a tooltip was opened on: how many are in the stack, and whether that very item
-- is soulbound. nil when it isn't a real item in your bags or bank (a link, a list row).
local function HoveredStack(data)
    if not (data.guid and C_Item and C_Item.GetItemLocation and C_Item.GetStackCount) then return nil end
    local ok, count, bound = pcall(function()
        local loc = C_Item.GetItemLocation(data.guid)
        if not loc then return nil end
        return C_Item.GetStackCount(loc), C_Item.IsBound and C_Item.IsBound(loc)
    end)
    if ok then return count, bound end
end

function AF:SetupTooltip()
    if not (TooltipDataProcessor and TooltipDataProcessor.AddTooltipPostCall and Enum and Enum.TooltipDataType) then
        return
    end
    local coins = AF.FormatCoins
    TooltipDataProcessor.AddTooltipPostCall(Enum.TooltipDataType.Item, function(tooltip, data)
        if not AF.settings or not AF.settings.tooltip then return end
        if tooltip ~= GameTooltip or not data or not data.id then return end
        local d = R.Get(data.id)
        -- our own lists explain their prices themselves
        local owner = tooltip.GetOwner and tooltip:GetOwner()
        local ours = owner and (owner.deal or owner.lot or owner.verdict)
        local count, bound = HoveredStack(data)
        local sale, how
        if not ours and not bound then sale, how = AF.Craft.SalePrice(data.id) end
        if not d and not sale then return end

        local function line(label, copper, r, g, b)
            tooltip:AddDoubleLine(label, coins(copper), r, g, b, 1, 1, 1)
        end
        tooltip:AddLine(" ")
        tooltip:AddDoubleLine("Auction Flipper", sale and AF.Craft.SourceText(how) or "", 0.2, 0.8, 1, 0.6, 0.6, 0.6)
        if sale then
            -- the deposit isn't taken off: it comes back when the auction sells
            local net = sale * (1 - (AF.settings.cut or 0.05))
            local stack = count and count > 1 and count or nil
            line("You'd get for 1", net, 0.3, 1, 0.3)
            if stack then line("You'd get for " .. stack, net * stack, 0.3, 1, 0.3) end
            local vendor = select(11, GetInfo(data.id)) or 0
            if vendor > net then line("Vendor pays more for " .. (stack or 1), vendor * (stack or 1), 1, 0.6, 0.2) end
            if d then tooltip:AddLine(" ") end
        end
        if d then
            line(d.stable and "Usual price" or "Usual price |cffff9a33(moving)|r", d.ref, 1, 0.82, 0)
            if (d.paid or 0) > 0 then
                line("Buyers paid", d.paid, 1, 0.82, 0)
                tooltip:AddDoubleLine("Sold in 24h", tostring(d.sold), 1, 0.82, 0, 1, 1, 1)
            end
        end
    end)
end
