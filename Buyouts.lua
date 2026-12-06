local ADDON, AF = ...

-- Buyouts: markets you could clear completely within your gold limits.
-- Needs a full auction house scan (it has to know every listing of an item).
-- "Buyout" here means buying every listing of the item. Each one goes through the
-- same safety checks as Picks (AF.Assess with buyAll): conservative resale price,
-- downside gate, risk-scaled ROI, fees, the per-item and keep-liquid gold limits,
-- time to sell and the falling/pumped-market vetoes.

local ROW_H = 22
local MAX_ROWS = 40
local MAX_KEPT = 1500   -- candidates kept after computing (affordability is applied live)
local HEADER_Y = -36
local ROWS_Y = -52
local FOOTER_H = 24
local GetInfo = (C_Item and C_Item.GetItemInfo) or GetItemInfo

local TONE = {
    good = "|cff1eff00",
    ok   = "|cffffd100",
    warn = "|cffff9a33",
    bad  = "|cffff4040",
}

local COLS = {
    { key = "profit", label = "Est. profit",  w = 96 },
    { key = "cost",   label = "Buyout cost",  w = 96 },
    { key = "roi",    label = "ROI",          w = 46 },
    { key = "days",   label = "Days to sell", w = 76 },
    { key = "units",  label = "Units",        w = 56 },
    { key = "ref",    label = "Sells for",    w = 92 },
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

local function ItemName(itemID)
    local name, link, quality, _, _, _, _, _, _, icon = GetInfo(itemID)
    if not name then
        if C_Item and C_Item.RequestLoadItemDataByID then C_Item.RequestLoadItemDataByID(itemID) end
        return "item:" .. itemID, nil, nil, nil
    end
    return name, link, icon, quality
end

-- Computing ----------------------------------------------------------------------------

-- Walks every item in the last full scan (a slice per frame) and keeps the markets
-- where buying all listings and reselling at market value would still pay.
function AF:ComputeBuyouts()
    if self.buyoutsRunning then return end
    local scan = self.lastScan
    self.buyoutScan = scan
    if not scan then
        self.buyoutCands, self.buyouts = {}, {}
        self:RefreshUI()
        return
    end

    local s = self.settings
    local tsm = AF.TSMValue
    local capital = self:Capital()
    local cands, key = {}, nil
    self.buyoutsRunning = true
    self.buyoutsDone, self.buyoutsTotal = 0, 0
    for _ in pairs(scan.agg) do self.buyoutsTotal = self.buyoutsTotal + 1 end

    local function finish()
        self.buyoutCands = cands
        self.buyoutsRunning = false
        self:AssessBuyouts()
    end

    local function step()
        local started = debugprofilestop()
        local n = 0
        while true do
            local itemID, agg = next(scan.agg, key)
            if itemID == nil then finish() return end
            key = itemID
            self.buyoutsDone = self.buyoutsDone + 1
            n = n + 1

            if (s.includeGear or not AF.IsGear(itemID)) and agg.entries and #agg.entries > 0 then
                -- quick pre-check with the plain market value; the full checks run below
                local ref
                if agg.mv and (agg.samples or 0) >= s.minSamples then ref = agg.mv end
                if s.useTSM and tsm then
                    local t = tsm(s.tsmSource, itemID)
                    if t and (not ref or t < ref) then ref = t end
                end
                if ref and ref > agg.min then
                    local cost = 0
                    for i = 1, #agg.entries do cost = cost + agg.entries[i].unit * agg.entries[i].qty end
                    if agg.totalQty * ref * (1 - s.cut) > cost * (1 + s.minROI) then
                        cands[#cands + 1] = {
                            itemID = itemID,
                            m = self:ItemMetrics(itemID, "market",
                                { entries = agg.entries, scan = scan, capital = capital, buyAll = true }),
                        }
                    end
                end
            end

            if n % 25 == 0 and debugprofilestop() - started > 8 then break end
        end
        C_Timer.After(0, step)
    end
    step()
end

-- Runs the safety checks on every candidate with your current gold. Cheap enough to
-- redo whenever your gold changes.
function AF:AssessBuyouts()
    local capital = self:Capital()
    local list = {}
    for _, c in ipairs(self.buyoutCands or {}) do
        local m = c.m
        m.gold, m.exposure, m.heldCost = capital.gold, capital.exposure, capital.per[c.itemID] or 0
        local a, r = self:JudgeMetrics(m)
        if not a.rejected then
            list[#list + 1] = { itemID = c.itemID, a = a, r = r, m = m }
        end
    end
    table.sort(list, function(x, y) return x.a.rank > y.a.rank end)
    self.buyouts = list
    self:RefreshUI()
end

-- Affordable markets, best first. Gold is read live, so this follows your balance.
local function Affordable()
    local money = GetMoney and GetMoney() or 0
    local list = {}
    for _, b in ipairs(AF.buyouts or {}) do
        if AF.PassesRarity(AF.settings, b.itemID) then
            list[#list + 1] = b
            if #list >= MAX_ROWS then break end
        end
    end
    return list, money
end

-- The view ------------------------------------------------------------------------------

function AF:BuildBuyoutRow(view, i)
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
        local b = btn.buyout
        if not b then return end
        local name, link = ItemName(b.itemID)
        if IsShiftKeyDown() and link and HandleModifiedItemClick then
            HandleModifiedItemClick(link)
        elseif IsControlKeyDown() then
            AF:SearchAH(name)
        else
            AF:OpenBuy(b.itemID)
        end
    end)
    row:SetScript("OnEnter", function(btn)
        local b = btn.buyout
        if not b then return end
        GameTooltip:SetOwner(btn, "ANCHOR_RIGHT")
        GameTooltip:SetItemByID(b.itemID)
        GameTooltip:AddLine(" ")
        local a = b.a
        local function line(l, r) GameTooltip:AddDoubleLine(l, r, 1, 1, 1, 1, 1, 1) end
        line("Listings / units", #(b.m.entries or {}) .. " / " .. a.qty)
        line("Cheapest listing", AF.FormatMoney(b.m.lowest))
        line("Average price you'd pay", AF.FormatMoney(a.avgCost))
        line("Resale price (conservative)", AF.FormatMoney(a.exit) .. "  |cff9d9d9d" .. (a.exitSource or "") .. "|r")
        line("Bad-case price", AF.FormatMoney(a.bad))
        line("Required ROI for this risk", string.format("%d%%", math.floor(a.req * 100 + 0.5)))
        if (a.fee or 0) > 0 then line("Expected lost deposits / unit", AF.FormatMoney(a.fee)) end
        line("Your gold limit for this item", AF.FormatMoney(a.budget))
        for _, n in ipairs(a.notes) do GameTooltip:AddLine(n, 0.7, 0.7, 0.7, true) end
        GameTooltip:AddLine(" ")
        GameTooltip:AddLine("Profit assumes every unit resells at the conservative price after the AH cut and fees.", 0.8, 0.8, 0.8, true)
        GameTooltip:AddLine("Click: look up live listings in the Buy tab to verify", 0.6, 0.8, 1)
        GameTooltip:Show()
    end)
    row:SetScript("OnLeave", function() GameTooltip:Hide() end)
    return row
end

function AF:BuildBuyoutsView(p, v)
    v.rows = {}
    v.offset = 0

    local go = CreateFrame("Button", nil, v, "UIPanelButtonTemplate")
    go:SetSize(130, 24)
    go:SetPoint("TOPLEFT", 10, -6)
    go:SetText("Find buyouts")
    go:SetScript("OnClick", function() AF:ComputeBuyouts() end)

    v.money = v:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    v.money:SetPoint("LEFT", go, "RIGHT", 14, 0)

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

    v.empty = v:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
    v.empty:SetPoint("CENTER", v, "CENTER", 0, 0)
    v.empty:SetWidth(520)

    v.footer = v:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    v.footer:SetPoint("BOTTOMLEFT", 10, 8)

    function v:SyncControls()
        self.money:SetText("You have: " .. AF.FormatMoney(GetMoney and GetMoney() or 0)
            .. "  |cff808080(markets you can clear within your gold limits)|r")
    end

    function v:EnsureRows()
        local avail = self:GetHeight() + ROWS_Y - FOOTER_H
        local n = math.max(1, math.min(MAX_ROWS, math.floor(avail / ROW_H)))
        self.numRows = n
        for i = #self.rows + 1, n do
            self.rows[i] = AF:BuildBuyoutRow(self, i)
        end
    end

    v:EnableMouseWheel(true)
    v:SetScript("OnMouseWheel", function(self, delta)
        local list = Affordable()
        local max = math.max(0, #list - (self.numRows or 1))
        self.offset = math.min(max, math.max(0, self.offset - delta * 3))
        self:Refresh()
    end)
    v:SetScript("OnSizeChanged", function(self) if self:IsVisible() then self:Refresh() end end)

    function v:Refresh()
        -- new scan since we last computed? compute again
        if not AF.buyoutsRunning and AF.buyoutScan ~= AF.lastScan then
            AF:ComputeBuyouts()
        end
        self:EnsureRows()

        local list, money = Affordable()
        local max = math.max(0, #list - self.numRows)
        if self.offset > max then self.offset = max end

        for i, row in ipairs(self.rows) do
            local b = i <= self.numRows and list[self.offset + i] or nil
            row.buyout = b
            if b then
                local a = b.a
                local name, _, icon, quality = ItemName(b.itemID)
                if quality and ITEM_QUALITY_COLORS and ITEM_QUALITY_COLORS[quality] then
                    name = ITEM_QUALITY_COLORS[quality].hex .. name .. "|r"
                end
                row.icon:SetTexture(icon or 134400)
                row.cells.item:SetText(name)
                row.cells.ref:SetText(AF.FormatMoney(a.exit))
                row.cells.units:SetText(a.qty >= 100000 and "99k+" or tostring(a.qty))
                if a.days then
                    local tone = a.days <= 3 and TONE.good or (a.days <= 7 and TONE.ok or TONE.warn)
                    row.cells.days:SetText(tone .. (a.days < 1 and "<1" or tostring(math.floor(a.days + 0.5))) .. "|r")
                else
                    row.cells.days:SetText("|cff808080?|r")
                end
                row.cells.roi:SetText(string.format("%d%%", a.roi * 100))
                row.cells.cost:SetText(AF.FormatMoney(a.cost))
                row.cells.profit:SetText(AF.FormatMoney(a.profit))
                row:Show()
            else
                row:Hide()
            end
        end

        if AF.buyoutsRunning then
            self.empty:SetText(string.format("Checking markets... %d / %d", AF.buyoutsDone or 0, AF.buyoutsTotal or 0))
            self.footer:SetText("")
        elseif not AF.lastScan then
            self.empty:SetText("Buyouts need every listing of an item. Press Scan AH first.")
            self.footer:SetText("")
        elseif #list > 0 then
            self.empty:SetText("")
            self.footer:SetText(string.format(
                "%d markets you can clear safely  -  ranked by profit per day  -  conservative resale price, after the AH cut and fees  -  click to check live listings",
                #list))
        else
            self.empty:SetText("No market you can fully buy out passes the safety checks right now (gold limits, time to sell, resale margin).")
            self.footer:SetText("")
        end
    end

    v:SetScript("OnShow", function(self)
        self:SyncControls()
        self:Refresh()
    end)
end

-- Gold changed: the affordable list changes with it. Called from the single
-- PLAYER_MONEY handler in Picks.lua (AF:RegisterEvent keeps one handler per event).
function AF:OnMoneyChangedBuyouts()
    if self.buyoutCands and not self.buyoutsRunning then self:AssessBuyouts() end
    for _, p in ipairs(self.panels or {}) do
        local v = p.views and p.views.buyouts
        if v and v:IsVisible() then
            v:SyncControls()
            v:Refresh()
        end
    end
end
