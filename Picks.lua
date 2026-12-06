local ADDON, AF = ...

-- Picks: the vetted list. Every flip candidate goes through the purchase assessment
-- (AF.Assess: conservative resale price, downside gate, risk-scaled ROI, position
-- sizing, fees, vetoes) and the quality score (AF.ScorePick). Safe items are ranked by
-- profit per day of gold tied up, weighted by the score.

local ROW_H = 34
local MAX_PICKS = 40
local TOP_Y = -76      -- first row (inside the Picks view)
local HEADER_Y = -62
local FOOTER_H = 24
local GetInfo = (C_Item and C_Item.GetItemInfo) or GetItemInfo
local GetInstant = (C_Item and C_Item.GetItemInfoInstant) or GetItemInfoInstant

-- Item type filter. Groups are item classes (Enum.ItemClass ids); anything not
-- listed falls into "Other".
local GROUPS = {
    { key = "consumable", label = "Consumables", classes = { 0 } },
    { key = "tradegoods", label = "Trade goods", classes = { 7 } },
    { key = "weapon",     label = "Weapons",     classes = { 2 }, gear = true },
    { key = "armor",      label = "Armor",       classes = { 4 }, gear = true },
    { key = "recipe",     label = "Recipes",     classes = { 9 } },
    { key = "container",  label = "Containers",  classes = { 1, 11 } },
    { key = "gem",        label = "Gems",        classes = { 3 } },
    { key = "other",      label = "Other" },
}
local CLASS_GROUP = {}
for _, g in ipairs(GROUPS) do
    for _, c in ipairs(g.classes or {}) do CLASS_GROUP[c] = g.key end
end
AF.ITEM_GROUPS = GROUPS

function AF.ItemGroupOf(itemID)
    local classID = select(6, GetInstant(itemID))
    return CLASS_GROUP[classID] or "other"
end

local TONE = {
    good = "|cff1eff00",
    ok   = "|cffffd100",
    warn = "|cffff9a33",
    bad  = "|cffff4040",
}

local COLS = {
    { key = "buy",    label = "Avg buy",   w = 84 },
    { key = "perday", label = "Profit/day", w = 80 },
    { key = "profit", label = "Profit",    w = 84 },
    { key = "roi",    label = "ROI",       w = 40 },
    { key = "qty",    label = "Qty",       w = 40 },
    { key = "trend",  label = "Trend",     w = 48 },
    { key = "stab",   label = "Price",     w = 58 },
    { key = "vel",    label = "Sells/day", w = 58 },
    { key = "score",  label = "Score",     w = 40 },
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

-- Builds the visible list (top MAX_PICKS) from everything that was assessed.
-- Rejected items are hidden unless "Hide rejected" is off; the footer counts them.
function AF:ApplyPicksFilter()
    local all = self.picksAll or {}
    local s = self.settings or {}
    local money = GetMoney and GetMoney() or 0
    local types = s.itemTypes or {}
    local out, hidden = {}, {}
    local hiddenN = 0
    for i = 1, #all do
        local p = all[i]
        if types[p.group] ~= false then
            if s.hideRejected and p.a.rejected then
                hiddenN = hiddenN + 1
                local code = p.a.vetoes[1] and p.a.vetoes[1].code or "other"
                hidden[code] = (hidden[code] or 0) + 1
            elseif #out < MAX_PICKS then
                out[#out + 1] = p
            end
        end
    end
    self.picks = out
    self.picksHidden, self.picksHiddenN = hidden, hiddenN
end

-- Scores every candidate from the last flip analysis (not just the ones the Deals
-- tab shows) in small slices so the game stays smooth. force = run even if the
-- candidates haven't changed since the last run.
function AF:SuggestPicks(force)
    if self.picksRunning then return end
    if not force and self.picksStamp == self.dealsStamp and self.picks then return end

    local list = self.allDeals or {}
    local scan = self.lastScan
    local capital = self:Capital()
    local out, i = {}, 0

    self.picksStamp = self.dealsStamp
    self.picksTotal = #list
    self.picksRunning = true

    local function finish()
        table.sort(out, function(x, y)
            if x.a.rejected ~= y.a.rejected then return not x.a.rejected end
            if x.a.rank ~= y.a.rank then return x.a.rank > y.a.rank end
            return x.score > y.score
        end)
        self.picksAll = out
        self:ApplyPicksFilter()
        self.picksTime = time()
        self.picksRunning = false
        self:RefreshUI()
    end

    local function step()
        local started = debugprofilestop()
        while i < #list do
            i = i + 1
            local d = list[i]
            local a, r, m = self:Judge(d.itemID, d.kind,
                { scan = scan, lowest = d.buy, capital = capital, ignoreBudget = not self.settings.affordOnly })
            out[#out + 1] = { itemID = d.itemID, deal = d, m = m, r = r, a = a, score = r.score,
                group = AF.ItemGroupOf(d.itemID) }
            if i % 10 == 0 and debugprofilestop() - started > 8 then break end
        end
        if i < #list then
            self.picksDone = i
            C_Timer.After(0, step)
        else
            finish()
        end
    end

    self.picksDone = 0
    step()
end

-- The view ------------------------------------------------------------------------------

local function ReasonLine(p)
    local r, a = p.r, p.a
    local bits = {}
    if a.rejected then
        local v = {}
        for _, x in ipairs(a.vetoes) do v[#v + 1] = x.text end
        bits[#bits + 1] = TONE.bad .. "REJECTED: " .. table.concat(v, "; ") .. "|r"
    elseif a.qty and a.qty > 0 then
        if a.overBudget then bits[#bits + 1] = TONE.warn .. "needs more gold|r" end
        bits[#bits + 1] = string.format("|cffffffffresell ~%s (%s)|r", AF.FormatMoney(a.exit), a.exitSource or "?")
    end
    for _, reason in ipairs(r.reasons) do
        bits[#bits + 1] = (TONE[reason.tone] or "") .. reason.text .. "|r"
    end
    return table.concat(bits, "  |cff808080-|r  ")
end

local function ScoreText(score)
    local tone = score >= 70 and TONE.good or (score >= 50 and TONE.ok or TONE.warn)
    return tone .. math.floor(score + 0.5) .. "|r"
end

local function StabText(parts)
    local v = parts.stab
    if v == nil then return "|cff808080?|r" end
    if v >= 0.7 then return TONE.good .. "Stable|r" end
    if v >= 0.4 then return TONE.ok .. "Choppy|r" end
    return TONE.bad .. "Volatile|r"
end

-- Price direction: "+12%" rising, "-18%" falling, "flat" in between. Plain text
-- (no arrow glyphs: the default fonts don't have them).
local function TrendText(r)
    local c = r.trend
    if c == nil then return "|cff808080?|r" end
    local pct = math.floor(math.abs(c) * 100 + 0.5)
    if c >= 0.08 then return TONE.good .. "+" .. pct .. "%|r" end
    if c <= -0.20 then return TONE.bad .. "-" .. pct .. "%|r" end
    if c <= -0.08 then return TONE.warn .. "-" .. pct .. "%|r" end
    return "|cffc0c0c0flat|r"
end

local function SupplyText(p)
    local r = p.r
    if p.deal.kind == "vendor" then return "|cff808080-|r" end
    if r.supplyDays then
        local days = r.supplyDays
        local tone = days <= 3 and TONE.good or (days <= 10 and TONE.ok or TONE.bad)
        return tone .. (days < 1 and "<1d" or (math.floor(days + 0.5) .. "d")) .. "|r"
    end
    if r.supplyRatio then
        local tone = r.supplyRatio <= 1.3 and TONE.good or (r.supplyRatio <= 2 and TONE.ok or TONE.bad)
        return tone .. string.format("x%.1f", r.supplyRatio) .. "|r"
    end
    return "|cff808080?|r"
end

local function SellsText(p)
    if p.deal.kind == "vendor" then return "|cff9d9d9dvendor|r" end
    local m = p.m
    if m.soldPerDay then
        return m.soldPerDay >= 10 and tostring(math.floor(m.soldPerDay + 0.5)) or string.format("%.1f", m.soldPerDay)
    end
    if m.saleRate then return string.format("%d%%", math.floor(m.saleRate * 100 + 0.5)) end
    return "|cff808080?|r"
end

function AF:BuildPickRow(view, i)
    local row = CreateFrame("Button", nil, view)
    row:SetHeight(ROW_H)
    row:SetPoint("TOPLEFT", view, "TOPLEFT", 6, TOP_Y - (i - 1) * ROW_H)
    row:SetPoint("TOPRIGHT", view, "TOPRIGHT", -6, TOP_Y - (i - 1) * ROW_H)
    row:RegisterForClicks("LeftButtonUp")

    local hl = row:CreateTexture(nil, "HIGHLIGHT")
    hl:SetAllPoints()
    hl:SetColorTexture(1, 1, 1, 0.12)

    -- thin separator so the two-line rows read as separate entries
    local sep = row:CreateTexture(nil, "BACKGROUND")
    sep:SetPoint("BOTTOMLEFT", 0, 0)
    sep:SetPoint("BOTTOMRIGHT", 0, 0)
    sep:SetHeight(1)
    sep:SetColorTexture(1, 1, 1, 0.06)

    row.icon = row:CreateTexture(nil, "ARTWORK")
    row.icon:SetSize(26, 26)
    row.icon:SetPoint("LEFT", 3, 0)

    row.cells = {}
    for _, col in ipairs(COLS) do
        local fs = row:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
        fs:SetPoint("TOPRIGHT", row, "TOPRIGHT", -(col.off - 6), -5)
        fs:SetWidth(col.w)
        fs:SetJustifyH("RIGHT")
        fs:SetWordWrap(false)
        row.cells[col.key] = fs
    end

    local item = row:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
    item:SetPoint("TOPLEFT", row, "TOPLEFT", 36, -4)
    item:SetPoint("TOPRIGHT", row, "TOPRIGHT", -(COLS.itemRightOff - 6), -4)
    item:SetJustifyH("LEFT")
    item:SetWordWrap(false)
    row.cells.item = item

    local why = row:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    why:SetPoint("TOPLEFT", row, "TOPLEFT", 36, -19)
    why:SetPoint("TOPRIGHT", row, "TOPRIGHT", -6, -19)
    why:SetJustifyH("LEFT")
    why:SetWordWrap(false)
    row.why = why

    row:SetScript("OnClick", function(btn)
        local p = btn.pick
        if not p then return end
        local name, link = ItemName(p.itemID)
        if IsShiftKeyDown() and link and HandleModifiedItemClick then
            HandleModifiedItemClick(link)
        elseif IsControlKeyDown() then
            AF:SearchAH(name)
        else
            AF:OpenBuy(p.itemID, p.a.qty)
        end
    end)

    row:SetScript("OnEnter", function(btn)
        local p = btn.pick
        if not p then return end
        GameTooltip:SetOwner(btn, "ANCHOR_RIGHT")
        GameTooltip:SetItemByID(p.itemID)
        GameTooltip:AddLine(" ")
        local a = p.a
        local function line(l, r) GameTooltip:AddDoubleLine(l, r, 1, 1, 1, 1, 1, 1) end
        if a.rejected then
            GameTooltip:AddLine("Rejected by safety checks:", 1, 0.25, 0.25)
            for _, x in ipairs(a.vetoes) do GameTooltip:AddLine("  " .. x.text, 1, 0.5, 0.5, true) end
        end
        if a.exit then
            line("Resale price (conservative)", AF.FormatMoney(a.exit) .. "  |cff9d9d9d" .. (a.exitSource or "") .. "|r")
            if a.bad then line("Bad-case price", AF.FormatMoney(a.bad)) end
            line("Safe buy price (at most)", AF.FormatMoney(math.max(0, a.cutoff or 0)))
            line("Required ROI for this risk", string.format("%d%%", math.floor((a.req or 0) * 100 + 0.5)))
            if (a.fee or 0) > 0 then line("Expected lost deposits / unit", AF.FormatMoney(a.fee)) end
            if a.qty and a.qty > 0 then
                line("Buy", string.format("%d for %s  (limited by %s)", a.qty, AF.FormatMoney(a.cost), a.limit or "?"))
                line("Expected profit", AF.FormatMoney(a.profit) .. string.format("  (%d%% ROI)", math.floor(a.roi * 100 + 0.5)))
                line("Time to sell", a.days and (a.days < 1 and "under a day" or string.format("about %d days", math.floor(a.days + 0.5))) or "unknown")
            end
            line("Your gold limit for this item", AF.FormatMoney(a.budget or 0))
            if a.unverified then GameTooltip:AddLine("Listings not checked yet: click to verify live.", 1, 0.6, 0.2, true) end
            for _, n in ipairs(a.notes) do GameTooltip:AddLine(n, 0.7, 0.7, 0.7, true) end
            GameTooltip:AddLine(" ")
        end
        GameTooltip:AddLine(string.format("Pick score %d / 100  (%s confidence)",
            math.floor(p.score + 0.5), p.r.confidence), 1, 0.82, 0)
        local function part(label, v)
            GameTooltip:AddDoubleLine(label, v and string.format("%d%%", math.floor(v * 100 + 0.5)) or "no data",
                1, 1, 1, v and 1 or 0.5, v and 1 or 0.5, v and 1 or 0.5)
        end
        part("Sell speed (27%)", p.r.parts.vel)
        part("Price stability (20%)", p.r.parts.stab)
        part("Supply / crowding (18%)", p.r.parts.sat)
        part("Market trend (15%)", p.r.parts.trend)
        part("Margin (20%)", p.r.parts.margin)
        GameTooltip:AddLine(" ")
        GameTooltip:AddLine("Click: look up live listings and buy here", 0.6, 0.8, 1)
        GameTooltip:AddLine("Ctrl-click: normal auction house search", 0.6, 0.8, 1)
        GameTooltip:AddLine("Shift-click: link in chat", 0.6, 0.8, 1)
        GameTooltip:Show()
    end)
    row:SetScript("OnLeave", function() GameTooltip:Hide() end)
    return row
end

-- ", 12 rejected: 5 too slow, 4 falling, 3 no safe price"
local function HiddenText()
    local n = AF.picksHiddenN or 0
    if n == 0 then return "" end
    local parts = {}
    for code, c in pairs(AF.picksHidden or {}) do parts[#parts + 1] = { code = code, c = c } end
    table.sort(parts, function(x, y) return x.c > y.c end)
    local bits = {}
    for i = 1, math.min(3, #parts) do
        bits[#bits + 1] = parts[i].c .. " " .. (AF.VETO_LABEL[parts[i].code] or parts[i].code)
    end
    return string.format(", %d rejected: %s", n, table.concat(bits, ", "))
end

function AF:BuildPicksView(p, v)
    v.rows = {}

    local go = CreateFrame("Button", nil, v, "UIPanelButtonTemplate")
    go:SetSize(130, 24)
    go:SetPoint("TOPLEFT", 10, -6)
    go:SetText("Suggest flips")
    go:SetScript("OnClick", function()
        -- Re-reads the current candidates (and any new scan data) and re-scores.
        AF:SuggestPicks(true)
    end)
    v.goButton = go

    -- "Only what I can afford": hides picks whose buy price is above your gold.
    local cb = CreateFrame("CheckButton", nil, v, "UICheckButtonTemplate")
    cb:SetSize(24, 24)
    cb:SetPoint("LEFT", go, "RIGHT", 14, 0)
    local cbLabel = cb:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    cbLabel:SetPoint("LEFT", cb, "RIGHT", 0, 1)
    cbLabel:SetText("Only what I can afford")
    cb:SetScript("OnClick", function(self)
        AF.settings.affordOnly = self:GetChecked() and true or false
        v.offset = 0
        AF:SuggestPicks(true) -- quantities depend on it, so re-assess
    end)
    cb:SetScript("OnEnter", function(self)
        GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
        GameTooltip:AddLine("Only what I can afford", 1, 1, 1)
        GameTooltip:AddLine("On: your gold limits apply (at most 20% of your capital per item, always keep 50% as gold), so quantities and picks fit your gold.", 0.8, 0.8, 0.8, true)
        GameTooltip:AddLine("Off: shows what you could flip with more gold, ignoring those limits. The Buy view still checks your real limits before you buy.", 0.8, 0.8, 0.8, true)
        GameTooltip:Show()
    end)
    cb:SetScript("OnLeave", function() GameTooltip:Hide() end)
    v.affordCheck = cb

    v.money = v:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    v.money:SetPoint("LEFT", cbLabel, "RIGHT", 14, 0)

    -- "Hide rejected": drops anything that fails a safety check.
    local hcb = CreateFrame("CheckButton", nil, v, "UICheckButtonTemplate")
    hcb:SetSize(24, 24)
    local hLabel = hcb:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    hLabel:SetPoint("LEFT", hcb, "RIGHT", 0, 1)
    hLabel:SetText("Hide rejected")
    hcb:SetPoint("TOPRIGHT", v, "TOPRIGHT", -(hLabel:GetStringWidth() + 14), -7)
    hcb:SetScript("OnClick", function(self)
        AF.settings.hideRejected = self:GetChecked() and true or false
        AF:ApplyPicksFilter()
        v.offset = 0
        v:Refresh()
    end)
    hcb:SetScript("OnEnter", function(self)
        GameTooltip:SetOwner(self, "ANCHOR_LEFT")
        GameTooltip:AddLine("Hide rejected", 1, 1, 1)
        GameTooltip:AddLine("Hides anything that fails a safety check: price consistently falling, too slow to sell, market pumped far above its historical price, no sales data, no listing cheap enough to clear the safety margin, over your gold limits, too much cheap stock left to undercut you, or profit under your minimum. Untick to see them with the reason.", 0.8, 0.8, 0.8, true)
        GameTooltip:Show()
    end)
    hcb:SetScript("OnLeave", function() GameTooltip:Hide() end)
    v.hideCheck = hcb

    -- Item type filter row: one checkbox per group, re-filters instantly.
    v.typeChecks = {}
    local prev
    for i, g in ipairs(GROUPS) do
        local tcb = CreateFrame("CheckButton", nil, v, "UICheckButtonTemplate")
        tcb:SetSize(22, 22)
        if i == 1 then
            tcb:SetPoint("TOPLEFT", 6, -31)
        else
            tcb:SetPoint("LEFT", prev, "RIGHT", 4, 0)
        end
        local label = tcb:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
        label:SetPoint("LEFT", tcb, "RIGHT", 0, 1)
        label:SetText(g.label)
        tcb:SetScript("OnClick", function(self)
            AF.settings.itemTypes[g.key] = self:GetChecked() and true or false
            AF:ApplyPicksFilter()
            v.offset = 0
            v:Refresh()
        end)
        if g.gear then
            tcb:SetScript("OnEnter", function(self)
                GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
                GameTooltip:AddLine(g.label, 1, 1, 1)
                GameTooltip:AddLine("Weapons and armor are left out of the flip list unless you run /flip set includegear true, because their value depends on stats.", 0.8, 0.8, 0.8, true)
                GameTooltip:Show()
            end)
            tcb:SetScript("OnLeave", function() GameTooltip:Hide() end)
        end
        local spacer = CreateFrame("Frame", nil, v) -- next checkbox starts after this label
        spacer:SetSize(label:GetStringWidth() + 8, 1)
        spacer:SetPoint("LEFT", tcb, "RIGHT", 0, 0)
        prev = spacer
        v.typeChecks[g.key] = tcb
    end

    function v:SyncControls()
        if not AF.settings then return end
        self.affordCheck:SetChecked(AF.settings.affordOnly and true or false)
        self.hideCheck:SetChecked(AF.settings.hideRejected and true or false)
        local cap = AF:Capital()
        self.money:SetText("You have: " .. AF.FormatMoney(cap.gold) .. "   |cff9d9d9dlimit per item: "
            .. AF.FormatMoney(math.max(0, AF.settings.maxItemShare * (cap.gold + cap.exposure))) .. "|r")
        for key, tcb in pairs(self.typeChecks) do
            tcb:SetChecked(AF.settings.itemTypes[key] ~= false)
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
    ih:SetPoint("TOPLEFT", v, "TOPLEFT", 36, HEADER_Y)
    ih:SetText("Item  (why it ranks here)")

    v.empty = v:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
    v.empty:SetPoint("CENTER", v, "CENTER", 0, 0)
    v.empty:SetWidth(520)

    v.footer = v:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    v.footer:SetPoint("BOTTOMLEFT", 10, 8)

    v.offset = 0

    function v:EnsureRows()
        local avail = self:GetHeight() + TOP_Y - FOOTER_H
        local n = math.max(1, math.min(MAX_PICKS, math.floor(avail / ROW_H)))
        self.numRows = n
        for i = #self.rows + 1, n do
            self.rows[i] = AF:BuildPickRow(self, i)
        end
    end

    v:EnableMouseWheel(true)
    v:SetScript("OnMouseWheel", function(self, delta)
        local max = math.max(0, #(AF.picks or {}) - (self.numRows or 1))
        self.offset = math.min(max, math.max(0, self.offset - delta * 2))
        self:Refresh()
    end)
    v:SetScript("OnSizeChanged", function(self) if self:IsVisible() then self:Refresh() end end)

    function v:Refresh()
        -- Candidates changed (new scan, new filters)? Score again.
        if not AF.picksRunning and AF.dealsStamp and AF.picksStamp ~= AF.dealsStamp then
            AF:SuggestPicks(true)
        end
        self:EnsureRows()

        local picks = AF.picks or {}
        local max = math.max(0, #picks - self.numRows)
        if self.offset > max then self.offset = max end

        for i, row in ipairs(self.rows) do
            local pick = i <= self.numRows and picks[self.offset + i] or nil
            row.pick = pick
            if pick then
                local a = pick.a
                local name, _, icon, quality = ItemName(pick.itemID)
                if quality and ITEM_QUALITY_COLORS and ITEM_QUALITY_COLORS[quality] then
                    name = ITEM_QUALITY_COLORS[quality].hex .. name .. "|r"
                end
                row.icon:SetTexture(icon or 134400)
                row.cells.item:SetText(name)
                row.cells.score:SetText(ScoreText(pick.score))
                row.cells.vel:SetText(SellsText(pick))
                row.cells.stab:SetText(StabText(pick.r.parts))
                row.cells.trend:SetText(pick.deal.kind == "vendor" and "|cff808080-|r" or TrendText(pick.r))
                if a.qty and a.qty > 0 then
                    row.cells.qty:SetText(a.qty >= 100000 and "99k+" or tostring(a.qty))
                    row.cells.roi:SetText(string.format("%d%%", (a.roi or 0) * 100))
                    row.cells.profit:SetText(AF.FormatMoney(a.profit))
                    row.cells.perday:SetText(AF.FormatMoney(a.profitPerDay))
                    row.cells.buy:SetText(AF.FormatMoney(a.avgCost))
                else
                    row.cells.qty:SetText(TONE.bad .. "0|r")
                    row.cells.roi:SetText("-")
                    row.cells.profit:SetText("-")
                    row.cells.perday:SetText("-")
                    row.cells.buy:SetText(AF.FormatMoney(pick.m.lowest))
                end
                row.why:SetText(ReasonLine(pick))
                row:Show()
            else
                row:Hide()
            end
        end

        if AF.picksRunning then
            self.empty:SetText(string.format("Scoring candidates... %d / %d", AF.picksDone or 0, AF.picksTotal or 0))
            self.footer:SetText("")
        elseif #picks > 0 then
            self.empty:SetText("")
            self.footer:SetText(string.format(
                "Top %d of %d candidates%s  -  ranked by profit per day  -  hover a row for the full breakdown  -  click to buy the safe quantity",
                #picks, AF.picksTotal or #picks,
                (AF.settings.affordOnly and "" or " (ignoring your gold limits)") .. HiddenText()))
        else
            local haveData = (AF.allDeals and #AF.allDeals > 0)
            if haveData and AF.picksAll and #AF.picksAll > 0 then
                self.empty:SetText("Nothing passes the safety checks with these filters" .. HiddenText()
                    .. ". Untick \"Hide rejected\" to see why, or tick more item types.")
            elseif haveData then
                self.empty:SetText("Press Suggest flips.")
            elseif AF.quickRunning then
                self.empty:SetText("Reading TSM data...")
            else
                self.empty:SetText("No flip candidates to rank yet. Press TSM refresh or Scan AH, or loosen the Deals filters (max price, rarity).")
            end
            self.footer:SetText("")
        end
    end

    v:SetScript("OnShow", function(self)
        self:SyncControls()
        AF:SuggestPicks(false)
        self:Refresh()
    end)
end

-- Gold changed (bought something, looted, mail...): refresh the affordable list.
local moneyQueued = false
AF:RegisterEvent("PLAYER_MONEY", function(self)
    if moneyQueued then return end
    moneyQueued = true
    C_Timer.After(1, function()
        moneyQueued = false
        if not AF.settings then return end
        if AF.OnMoneyChangedBuyouts then AF:OnMoneyChangedBuyouts() end
        if AF.OnMoneyChangedBuy then AF:OnMoneyChangedBuy() end
        for _, p in ipairs(AF.panels or {}) do
            local v = p.views and p.views.picks
            if v and v:IsVisible() then v:SyncControls() end
        end
        -- position limits depend on your gold, so re-assess
        if AF.picksAll then AF:SuggestPicks(true) end
    end)
end)
