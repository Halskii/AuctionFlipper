local ADDON, AF = ...

local ROW_H = 22
local MAX_ROWS = 40
local HEADER_Y = -32   -- column headers (inside the Deals view)
local ROWS_Y = -48     -- first row (inside the Deals view)
local FOOTER_H = 24
local GetInfo = (C_Item and C_Item.GetItemInfo) or GetItemInfo

-- Columns are laid out from the right edge so the panel works at any width;
-- the Item column takes whatever space is left.
local COLS = {
    { key = "kind",  label = "Type",         w = 48 },
    { key = "total", label = "Total profit", w = 92 },
    { key = "units", label = "Units",        w = 46 },
    { key = "roi",   label = "ROI",          w = 46 },
    { key = "unit",  label = "Profit/ea",    w = 92 },
    { key = "ref",   label = "Sell value",   w = 92 },
    { key = "buy",   label = "Buy at",       w = 92 },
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
-- Buying always happens through Blizzard's own UI: you click Buy yourself.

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

-- The panel (used both inside the auction house tab and standalone) ------------
-- Top bar switches between four views: Deals, Buy, Sell and Auctions.

local VIEWS = {
    { key = "deals",    label = "Deals" },
    { key = "picks",    label = "Picks" },
    { key = "buyouts",  label = "Buyouts" },
    { key = "buy",      label = "Buy" },
    { key = "sell",     label = "Sell" },
    { key = "auctions", label = "Auctions" },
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
        b:SetSize(84, 24)
        if prev then b:SetPoint("LEFT", prev, "RIGHT", 4, 0) else b:SetPoint("TOPLEFT", 8, -8) end
        b:SetText(v.label)
        b:SetScript("OnClick", function() p:ShowView(v.key) end)
        p.viewButtons[v.key] = b
        prev = b
    end

    local scan = CreateFrame("Button", nil, p, "UIPanelButtonTemplate")
    scan:SetSize(90, 24)
    scan:SetPoint("TOPRIGHT", -8, -8)
    scan:SetText("Scan AH")
    scan:SetScript("OnClick", function() AF:StartScan() end)
    p.scanButton = scan

    local quick = CreateFrame("Button", nil, p, "UIPanelButtonTemplate")
    quick:SetSize(100, 24)
    quick:SetPoint("RIGHT", scan, "LEFT", -4, 0)
    quick:SetText("TSM refresh")
    quick:SetScript("OnClick", function()
        AF.quickSnapshot = nil
        AF:QuickScan(true)
    end)
    p.quickButton = quick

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

    p.dealsView = newView()
    p.views.deals = p.dealsView
    AF:BuildDealsView(p, p.dealsView)

    p.views.picks = newView()
    p.views.buyouts = newView()
    p.views.buy = newView()
    p.views.sell = newView()
    p.views.auctions = newView()
    if AF.BuildPicksView then AF:BuildPicksView(p, p.views.picks) end
    if AF.BuildBuyoutsView then AF:BuildBuyoutsView(p, p.views.buyouts) end
    if AF.BuildBuyView then AF:BuildBuyView(p, p.views.buy) end
    if AF.BuildSellView then AF:BuildSellView(p, p.views.sell) end
    if AF.BuildAuctionsView then AF:BuildAuctionsView(p, p.views.auctions) end

    function p:ShowView(name)
        self.currentView = name
        for key, view in pairs(self.views) do
            if key == name then view:Show() else view:Hide() end
            self.viewButtons[key]:SetEnabled(key ~= name)
        end
        AF:RefreshUI()
    end

    p:SetScript("OnShow", function(self)
        if not self.currentView then self:ShowView("deals") else self:ShowView(self.currentView) end
        AF:MaybeAutoQuick()
    end)

    self.panels = self.panels or {}
    table.insert(self.panels, p)
    return p
end

-- Deals view: filters, column headers and the ranked list ------------------------

function AF:BuildDealsView(p, v)
    v.offset = 0
    v.rows = {}

    -- Filters (max price + rarities). Changing either re-runs the flip
    -- instantly on the data we already have.
    local priceLabel = v:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    priceLabel:SetPoint("TOPLEFT", 10, -8)
    priceLabel:SetText("Max price (gold):")

    local box = CreateFrame("EditBox", nil, v, "InputBoxTemplate")
    box:SetSize(64, 20)
    box:SetPoint("LEFT", priceLabel, "RIGHT", 10, 0)
    box:SetAutoFocus(false)
    box:SetMaxLetters(9)
    local function applyPrice()
        local text = box:GetText()
        local g = tonumber(text)
        if text == "" or (g and g <= 0) then
            AF.settings.maxPrice = 0
        elseif g then
            AF.settings.maxPrice = g * 10000
        end
        AF:Reanalyze()
    end
    box:SetScript("OnEnterPressed", function(self) self:ClearFocus() applyPrice() end)
    box:SetScript("OnEscapePressed", function(self) self:ClearFocus() v:SyncControls() end)
    v.priceBox = box

    v.checks = {}
    local prev = box
    for i, r in ipairs(RARITIES) do
        local cb = CreateFrame("CheckButton", nil, v, "UICheckButtonTemplate")
        cb:SetSize(22, 22)
        if i == 1 then
            cb:SetPoint("LEFT", box, "RIGHT", 18, 0)
        else
            cb:SetPoint("LEFT", prev, "RIGHT", 4, 0)
        end
        local label = cb:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
        label:SetPoint("LEFT", cb, "RIGHT", 0, 1)
        label:SetText("|cff" .. r.hex .. r.name .. "|r")
        cb:SetScript("OnClick", function(self)
            AF.settings.rarity[r.q] = self:GetChecked() and true or false
            AF:Reanalyze()
        end)
        local spacer = CreateFrame("Frame", nil, v) -- next checkbox starts after this label
        spacer:SetSize(label:GetStringWidth() + 8, 1)
        spacer:SetPoint("LEFT", cb, "RIGHT", 0, 0)
        prev = spacer
        v.checks[r.q] = cb
    end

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
                row.icon:SetTexture(icon or 134400)
                row.cells.item:SetText(name)
                row.cells.buy:SetText(AF.FormatMoney(deal.buy))
                row.cells.ref:SetText(AF.FormatMoney(deal.ref))
                row.cells.unit:SetText(AF.FormatMoney(deal.unitProfit))
                row.cells.roi:SetText(string.format("%d%%", deal.roi * 100))
                if deal.snapshot then
                    row.cells.units:SetText("?")
                else
                    row.cells.units:SetText(deal.units >= 100000 and "99k+" or tostring(deal.units))
                end
                row.cells.total:SetText(AF.FormatMoney(deal.profit))
                local kindText = "|cff1eff00market|r"
                if deal.kind == "vendor" then
                    kindText = "|cff9d9d9dvendor|r"
                elseif deal.snapshot then
                    kindText = "|cffffd100snap|r"
                elseif deal.source == "tsm" then
                    kindText = "|cff33ccffTSM|r"
                end
                row.cells.kind:SetText(kindText)
                row:Show()
            else
                row:Hide()
            end
        end

        if #deals > 0 then
            self.footer:SetText(string.format(
                "Showing %d-%d of %d  (scroll for more)  -  raw price gaps, net of %d%% AH cut  -  Picks applies the safety checks  -  click a row to buy",
                self.offset + 1, math.min(#deals, self.offset + self.numRows), #deals,
                (AF.settings.cut or 0) * 100))
        else
            self.footer:SetText("No flips match. Try a higher max price, more rarities, or lower /flip set minroi.")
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
        if not btn.deal then return end
        GameTooltip:SetOwner(btn, "ANCHOR_RIGHT")
        GameTooltip:SetItemByID(btn.deal.itemID)
        GameTooltip:AddLine(" ")
        if btn.deal.saleRate then
            GameTooltip:AddLine(string.format("TSM sale rate: %.0f%%", btn.deal.saleRate * 100), 1, 1, 1)
        end
        GameTooltip:AddLine("Click: look up live listings and buy here", 0.6, 0.8, 1)
        GameTooltip:AddLine("Ctrl-click: normal auction house search", 0.6, 0.8, 1)
        GameTooltip:AddLine("Shift-click: link in chat", 0.6, 0.8, 1)
        GameTooltip:Show()
    end)
    row:SetScript("OnLeave", function() GameTooltip:Hide() end)
    return row
end

function AF:RefreshUI()
    for _, p in ipairs(self.panels or {}) do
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

-- Opens the Picks view (in the auction house tab, or the standalone window) and
-- scores the current deals.
function AF:OpenPicks()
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
    panel:ShowView("picks")
    self:MaybeAutoQuick()
    self:SuggestPicks(true)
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
    self:MaybeAutoQuick()
    if self.settings.autoOpen then
        -- wait a moment so the auction house finishes selecting its default tab first
        C_Timer.After(0.3, function()
            if AF.ahOpen then AF:ShowTab() end
        end)
    end
end

function AF:OnAuctionHouseClosed()
    self.Market.OnClose()
    self:HideTab(true)
end

-- Tooltip --------------------------------------------------------------------

function AF:SetupTooltip()
    if not (TooltipDataProcessor and TooltipDataProcessor.AddTooltipPostCall and Enum and Enum.TooltipDataType) then
        return
    end
    TooltipDataProcessor.AddTooltipPostCall(Enum.TooltipDataType.Item, function(tooltip, data)
        if not AF.settings or not AF.settings.tooltip then return end
        if tooltip ~= GameTooltip or not data or not data.id then return end
        local hist = AF:RealmData().items[data.id]
        if not hist then return end
        local mv, samples = AF.HistoryValue(hist)
        if not mv then return end
        tooltip:AddDoubleLine("Flipper market", AF.FormatMoney(mv) .. "  |cff9d9d9d(" .. samples .. " scans)|r")
        if hist.min then
            tooltip:AddDoubleLine("Flipper lowest", AF.FormatMoney(hist.min))
        end
    end)
end
