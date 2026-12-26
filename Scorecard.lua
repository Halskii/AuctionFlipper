local ADDON, AF = ...
local L = AF.Ledger

-- Scorecard view: what the flips actually did. Numbers come from your auction mail
-- (see Ledger.lua), so open the mailbox to bring it up to date.

local GetInfo = (C_Item and C_Item.GetItemInfo) or GetItemInfo
local ROW_H = 22
local TOP = 92 -- first row, px below the view's top

local COLS = {
    { key = "result", label = "Result",        w = 250, justify = "LEFT" },
    { key = "plan",   label = "Planned sale",  w = 92 },
    { key = "paid",   label = "Paid",          w = 92 },
    { key = "qty",    label = "Qty",           w = 36 },
    { key = "when",   label = "Bought",        w = 64 },
}
do
    local off = 12
    for _, c in ipairs(COLS) do
        c.off = off
        off = off + c.w + 8
    end
    COLS.itemRightOff = off
end

local function Label(parent, template, justify)
    local fs = parent:CreateFontString(nil, "OVERLAY", template or "GameFontHighlightSmall")
    fs:SetJustifyH(justify or "LEFT")
    return fs
end

local function Ago(t)
    local d = time() - (t or 0)
    if d < 3600 then return math.max(1, math.floor(d / 60)) .. "m ago" end
    if d < 86400 then return math.floor(d / 3600) .. "h ago" end
    return math.floor(d / 86400) .. "d ago"
end

local function Signed(copper)
    if copper >= 0 then return "|cff1eff00+" .. AF.FormatMoney(copper) .. "|r" end
    return "|cffff4040" .. AF.FormatMoney(copper) .. "|r"
end

local function ResultText(lot)
    local state = L.LotState(lot)
    local fails = (lot.fails or 0) > 0 and string.format("  |cffff9a33%d unsold listing%s, %s deposit lost|r",
        lot.fails, lot.fails == 1 and "" or "s", AF.FormatMoney(lot.depLost or 0)) or ""
    if state == "sold" then
        local text = Signed(L.LotProfit(lot))
        if lot.planProfit then text = text .. "  |cff9d9d9d(expected " .. AF.FormatMoney(lot.planProfit) .. ")|r" end
        return text .. fails
    elseif state == "part" then
        return string.format("%d of %d sold, %s so far", lot.sold, lot.qty,
            Signed(lot.got - lot.cost * lot.sold / lot.qty)) .. fails
    elseif state == "listed" then
        return "|cffffd100listed at " .. AF.FormatMoney(lot.listed) .. "|r" .. fails
    end
    return "|cffc0c0c0not listed|r" .. fails
end

function AF:BuildScorecardView(p, v)
    v.offset = 0
    v.rows = {}

    v.summary = Label(v, "GameFontHighlight")
    v.summary:SetPoint("TOPLEFT", 12, -8)
    v.summary:SetPoint("TOPRIGHT", -12, -8)
    v.summary:SetJustifyV("TOP")
    v.summary:SetWordWrap(true)
    v.summary:SetSpacing(3)

    for _, c in ipairs(COLS) do
        local h = Label(v, "GameFontNormalSmall", c.justify or "RIGHT")
        h:SetPoint("TOPRIGHT", v, "TOPRIGHT", -c.off, -TOP + 16)
        h:SetWidth(c.w)
        h:SetText(c.label)
    end
    local ih = Label(v, "GameFontNormalSmall")
    ih:SetPoint("TOPLEFT", 30, -TOP + 16)
    ih:SetText("Item")

    local function makeRow(i)
        local r = CreateFrame("Button", nil, v)
        r:SetHeight(ROW_H)
        r:SetPoint("TOPLEFT", 8, -TOP - (i - 1) * ROW_H)
        r:SetPoint("TOPRIGHT", -8, -TOP - (i - 1) * ROW_H)
        r:RegisterForClicks("LeftButtonUp", "RightButtonUp")
        local hl = r:CreateTexture(nil, "HIGHLIGHT")
        hl:SetAllPoints()
        hl:SetColorTexture(1, 1, 1, 0.12)
        r.icon = r:CreateTexture(nil, "ARTWORK")
        r.icon:SetSize(18, 18)
        r.icon:SetPoint("LEFT", 2, 0)
        r.cells = {}
        for _, c in ipairs(COLS) do
            local fs = Label(r, "GameFontHighlightSmall", c.justify or "RIGHT")
            fs:SetPoint("RIGHT", r, "RIGHT", -(c.off - 8), 0)
            fs:SetWidth(c.w)
            fs:SetWordWrap(false)
            r.cells[c.key] = fs
        end
        local item = Label(r, "GameFontHighlightSmall")
        item:SetPoint("LEFT", 26, 0)
        item:SetPoint("RIGHT", r, "RIGHT", -(COLS.itemRightOff - 8), 0)
        item:SetWordWrap(false)
        r.cells.item = item

        r:SetScript("OnClick", function(btn, button)
            local lot = btn.lot
            if not lot then return end
            if button == "RightButton" and IsShiftKeyDown() then
                L.Remove(lot)
            elseif button == "LeftButton" and IsShiftKeyDown() then
                local _, link = GetInfo(lot.itemID)
                if link and HandleModifiedItemClick then HandleModifiedItemClick(link) end
            end
        end)
        r:SetScript("OnEnter", function(btn)
            local lot = btn.lot
            if not lot then return end
            GameTooltip:SetOwner(btn, "ANCHOR_RIGHT")
            GameTooltip:SetItemByID(lot.itemID)
            GameTooltip:AddLine(" ")
            GameTooltip:AddDoubleLine("Paid", AF.FormatMoney(lot.cost), 1, 1, 1, 1, 1, 1)
            if lot.ref then GameTooltip:AddDoubleLine("Usual price then", AF.FormatMoney(lot.ref), 1, 1, 1, 1, 1, 1) end
            if lot.plan then GameTooltip:AddDoubleLine("Planned sale price", AF.FormatMoney(lot.plan), 1, 1, 1, 1, 1, 1) end
            if lot.sold > 0 then
                GameTooltip:AddDoubleLine("Received after the cut", AF.FormatMoney(lot.got), 1, 1, 1, 1, 1, 1)
            end
            if (lot.depLost or 0) > 0 then
                GameTooltip:AddDoubleLine("Deposits lost", AF.FormatMoney(lot.depLost), 1, 1, 1, 1, 0.4, 0.4)
            end
            if lot.reset then
                GameTooltip:AddLine("A reset: bought at the going price to relist above it.", 1, 0.82, 0, true)
            end
            if lot.thin then
                GameTooltip:AddLine("Thin: close to what buyers had paid that week.", 1, 0.6, 0.2, true)
            elseif lot.second then
                GameTooltip:AddLine("Found by the second rule (smaller discount, faster seller).", 0.6, 0.8, 1, true)
            end
            if lot.ok == false then
                GameTooltip:AddLine("The rule said no: " .. (lot.why or "?"), 1, 0.6, 0.2, true)
            elseif lot.ok == nil then
                GameTooltip:AddLine("Bought without a verdict from the rule.", 0.7, 0.7, 0.7, true)
            end
            GameTooltip:AddLine("Shift-right-click: remove from the scorecard (used it, vendored it...)", 0.6, 0.8, 1, true)
            GameTooltip:Show()
        end)
        r:SetScript("OnLeave", function() GameTooltip:Hide() end)
        return r
    end

    v.footer = Label(v, "GameFontNormalSmall")
    v.footer:SetPoint("BOTTOMLEFT", 12, 6)

    v:EnableMouseWheel(true)
    v:SetScript("OnMouseWheel", function(self, delta)
        local max = math.max(0, #(self.lots or {}) - (self.numRows or 1))
        self.offset = math.min(max, math.max(0, self.offset - delta * 3))
        self:Refresh()
    end)
    v:SetScript("OnSizeChanged", function(self) if self:IsVisible() then self:Refresh() end end)

    function v:SummaryText()
        local s = L.Summary()
        local cut = math.floor((AF.settings.cut or 0.05) * 100 + 0.5)
        local lines = {}
        if s.lots == 0 then
            lines[1] = "Nothing bought through the Flipper tab yet."
            lines[2] = "|cffc0c0c0Every purchase made in the Buy view is logged here with what the rule expected. "
                .. "Sales and expired auctions are read from your auction mail, so open the mailbox to update.|r"
        else
            lines[1] = string.format("Bought %d (%s spent)   -   sold %d   -   still holding %d (%s tied up)",
                s.lots, AF.FormatMoney(s.spent), s.closed, s.open, AF.FormatMoney(s.openCost))
            local l2 = string.format("Result so far: %s after the %d%% cut and lost deposits", Signed(s.realized), cut)
            if s.closed > 0 then
                l2 = l2 .. string.format("   -   %d made money, %d lost", s.wins, s.losses)
            end
            if s.plannedN > 0 then
                l2 = l2 .. "   -   the rule expected " .. AF.FormatMoney(s.planned) .. " on those"
            end
            lines[2] = l2
        end
        local f = s.finds or {}
        local l3 = string.format("|cffc0c0c0Deposits lost: %s", AF.FormatMoney(s.depLost + s.otherDepLost))
        l3 = l3 .. string.format("   -   deals found %d, bought %d, gone before you bought %d",
            f.found or 0, f.bought or 0, f.gone or 0)
        if s.againstAdvice > 0 then
            l3 = l3 .. string.format("   -   %d bought against the rule (marked !)", s.againstAdvice)
        end
        lines[#lines + 1] = l3 .. "|r"
        return table.concat(lines, "\n")
    end

    function v:Refresh()
        self.summary:SetText(self:SummaryText())
        self.lots = L.Lots()
        local lots = self.lots
        local n = math.floor(((self:GetHeight() or 0) - TOP - 22) / ROW_H)
        if n < 1 then n = 1 end
        for i = #self.rows + 1, n do self.rows[i] = makeRow(i) end
        self.numRows = n
        local max = math.max(0, #lots - n)
        if self.offset > max then self.offset = max end
        for i, r in ipairs(self.rows) do
            local lot = (i <= n) and lots[self.offset + i] or nil
            r.lot = lot
            if lot then
                local name, _, quality, _, _, _, _, _, _, icon = GetInfo(lot.itemID)
                name = name or lot.name or ("item:" .. lot.itemID)
                if quality and ITEM_QUALITY_COLORS and ITEM_QUALITY_COLORS[quality] then
                    name = ITEM_QUALITY_COLORS[quality].hex .. name .. "|r"
                end
                if lot.ok == false then name = "|cffff9a33!|r " .. name end
                r.icon:SetTexture(icon or 134400)
                r.cells.item:SetText(name)
                r.cells.when:SetText(Ago(lot.t))
                r.cells.qty:SetText(tostring(lot.qty))
                r.cells.paid:SetText(AF.FormatMoney(lot.cost))
                r.cells.plan:SetText(lot.plan and AF.FormatMoney(lot.plan * lot.qty) or "|cff9d9d9d-|r")
                r.cells.result:SetText(ResultText(lot))
                r:Show()
            else
                r:Hide()
            end
        end
        if #lots == 0 then
            self.footer:SetText("")
        elseif #lots <= n then
            self.footer:SetText("Purchases: " .. #lots .. "   (open your mailbox to update sales)")
        else
            self.footer:SetText(string.format("Purchases %d-%d of %d  (scroll for more)", self.offset + 1,
                math.min(#lots, self.offset + n), #lots))
        end
    end

    v:SetScript("OnShow", function(self) self:Refresh() end)
end

function AF:OnLedgerChanged()
    for _, p in ipairs(self.panels or {}) do
        local v = p.views and p.views.scorecard
        if v and v:IsVisible() then v:Refresh() end
    end
end
