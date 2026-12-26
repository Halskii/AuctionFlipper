local ADDON, AF = ...
local M = AF.Market

-- Buy, Sell and Auctions views of the Flipper tab.
-- Every action that spends or posts gold is a plain button click handled in
-- one step (Blizzard requires a real click for each), and purchases have an
-- extra confirm step showing exactly what you are about to pay.

local GetInfo = (C_Item and C_Item.GetItemInfo) or GetItemInfo
local ROW_H = 22

-- Lists build only as many rows as fit between `top` (px below the view's top) and
-- `bottom` (px above its bottom), creating them on demand with make(i). The rest
-- of the list is reached with the mouse wheel.
local function FitRows(v, top, bottom, make)
    local n = math.floor(((v:GetHeight() or 0) - top - bottom) / ROW_H)
    if n < 1 then n = 1 end
    for i = #v.rows + 1, n do v.rows[i] = make(i) end
    v.numRows = n
    return n
end

-- "Listings 1-12 of 48  (scroll for more)"
local function ScrollText(what, offset, shown, total)
    if total == 0 then return "" end
    if total <= shown then return string.format("%s: %d", what, total) end
    return string.format("%s %d-%d of %d  (scroll for more)", what, offset + 1, math.min(total, offset + shown), total)
end

-- Small helpers ------------------------------------------------------------------

local function MakeButton(parent, text, w, h, onClick)
    local b = CreateFrame("Button", nil, parent, "UIPanelButtonTemplate")
    b:SetSize(w, h or 24)
    b:SetText(text)
    if onClick then b:SetScript("OnClick", onClick) end
    return b
end

local function MakeLabel(parent, template, justify)
    local fs = parent:CreateFontString(nil, "OVERLAY", template or "GameFontHighlightSmall")
    fs:SetJustifyH(justify or "LEFT")
    return fs
end

local function MakeEdit(parent, w)
    local e = CreateFrame("EditBox", nil, parent, "InputBoxTemplate")
    e:SetSize(w, 20)
    e:SetAutoFocus(false)
    e:SetScript("OnEscapePressed", function(self) self:ClearFocus() end)
    e:SetScript("OnEnterPressed", function(self) self:ClearFocus() end)
    return e
end

local function ItemInfo(itemID)
    local name, link, quality, _, _, _, _, _, _, icon = GetInfo(itemID)
    if not name then
        if C_Item and C_Item.RequestLoadItemDataByID then C_Item.RequestLoadItemDataByID(itemID) end
        return "item:" .. itemID, nil, 134400, nil
    end
    local colored = name
    if quality and ITEM_QUALITY_COLORS and ITEM_QUALITY_COLORS[quality] then
        colored = ITEM_QUALITY_COLORS[quality].hex .. name .. "|r"
    end
    return colored, link, icon, name
end

-- Fits an item name into its label: large font if it fits on one line, then normal
-- font, then wrapped onto two lines (smallFont for tight spots).
local function FitTitle(fs, text, smallFont)
    fs:SetWordWrap(false)
    if fs.SetMaxLines then fs:SetMaxLines(1) end
    fs:SetFontObject("GameFontNormalLarge")
    fs:SetText(text)
    local avail = fs:GetWidth()
    local function width()
        return fs.GetUnboundedStringWidth and fs:GetUnboundedStringWidth() or fs:GetStringWidth()
    end
    if avail and avail > 0 and width() <= avail then return end
    fs:SetFontObject("GameFontNormal")
    if avail and avail > 0 and width() <= avail then return end
    fs:SetFontObject(smallFont or "GameFontNormal")
    fs:SetWordWrap(true)
    if fs.SetMaxLines then fs:SetMaxLines(2) end
    fs:SetText(text)
end

local function ParseGold(text)
    local g = tonumber(text)
    if not g or g <= 0 then return nil end
    return math.floor(g * 10000 + 0.5)
end

local function GoldText(copper)
    local s = string.format("%.4f", copper / 10000)
    s = s:gsub("0+$", "")
    s = s:gsub("%.$", "")
    return s
end

local function FmtTime(sec)
    if not sec then return "-" end
    if sec >= 3600 then return math.floor(sec / 3600) .. "h" end
    return math.floor(sec / 60) .. "m"
end

local function NeedsAH(v, msg)
    -- placeholder text shown when the auction house is closed
    if not v.notice then
        v.notice = MakeLabel(v, "GameFontNormal", "CENTER")
        v.notice:SetPoint("CENTER")
    end
    v.notice:SetText(msg or "Open the auction house to use this view.")
    v.notice:SetShown(not AF.ahOpen)
    return not AF.ahOpen
end

-- BUY ---------------------------------------------------------------------------------

local BUY_ROWS = 14

function AF:BuildBuyView(p, v)
    v.icon = v:CreateTexture(nil, "ARTWORK")
    v.icon:SetSize(36, 36)
    v.icon:SetPoint("TOPLEFT", 12, -10)

    v.title = MakeLabel(v, "GameFontNormalLarge")
    v.title:SetPoint("TOPLEFT", v.icon, "TOPRIGHT", 10, -2)
    v.title:SetPoint("TOPRIGHT", v, "TOPRIGHT", -100, -12) -- stop before the Back button
    v.title:SetJustifyV("TOP")

    v.sub = MakeLabel(v, "GameFontHighlightSmall")
    v.sub:SetPoint("TOPLEFT", v.title, "BOTTOMLEFT", 0, -4)

    -- Market check: a one-line summary of the live listings so you can tell at a
    -- glance whether the deal is real (filled in by VerifyText below).
    v.verify = MakeLabel(v, "GameFontHighlightSmall")
    v.verify:SetPoint("TOPLEFT", 12, -49)
    v.verify:SetPoint("TOPRIGHT", -12, -49)
    v.verify:SetWordWrap(false)

    v.backBtn = MakeButton(v, "< Back", 80, 22, function()
        p:ShowView(AF.buyReturn or "deals")
    end)
    v.backBtn:SetPoint("TOPRIGHT", -12, -10)

    local qLabel = MakeLabel(v, "GameFontNormalSmall")
    qLabel:SetPoint("TOPLEFT", 12, -62)
    qLabel:SetText("Quantity:")
    v.qty = MakeEdit(v, 60)
    v.qty:SetPoint("LEFT", qLabel, "RIGHT", 10, 0)
    v.qty:SetNumeric(true)
    v.qty:SetText("1")
    v.qty:SetScript("OnTextChanged", function(_, user) if user then v:UpdateEstimate() end end)

    v.maxBtn = MakeButton(v, "Safe qty", 80, 22, function() v:FillProfitable() end)
    v.maxBtn:SetPoint("LEFT", v.qty, "RIGHT", 8, 0)
    v.refreshBtn = MakeButton(v, "Refresh", 70, 22, function() v:Lookup() end)
    v.refreshBtn:SetPoint("LEFT", v.maxBtn, "RIGHT", 4, 0)

    v.estimate = MakeLabel(v, "GameFontHighlight")
    v.estimate:SetPoint("LEFT", v.refreshBtn, "RIGHT", 14, 0)

    -- One button, one spot: "Buy..." arms the purchase and shows what it will cost, then the
    -- same button confirms it. With several listings picked it confirms them one per click
    -- (the game takes one purchase per real click), so the mouse never has to move.
    v.buyBtn = MakeButton(v, "Buy...", 124, 24, function()
        local pend = M.pending
        if pend and pend.state == "ready" then
            -- a double-click on "Buy..." must not also confirm
            if GetTime() - (pend.readyAt or 0) < 0.4 then return end
            M.ConfirmPurchase()
            return
        end
        local res = v.result
        if not res then return end
        if res.commodity then
            M.BeginPurchase(res, tonumber(v.qty:GetText()) or 1)
            return
        end
        local rows = v:PickedRows()
        if #rows == 0 then
            local row = res.rows[v:FirstOther() or 0]
            if row then rows = { row } end
        end
        if #rows == 0 then return end
        local fresh = GetTime() - (v.resultAt or 0) <= 15
        for _, r in ipairs(rows) do fresh = fresh and M.Fresh(r) end
        if fresh then
            M.BeginPurchase(res, 1, nil, rows)
            return
        end
        -- The list has been on screen a while, or something has browsed since (see M.Fresh):
        -- listings come and go, and a bid on one that has gone just fails. Reload it first and
        -- carry on with the same listings.
        local wanted, single = {}, (#rows == 1) and rows[1].price or nil
        for _, r in ipairs(rows) do wanted[r.auctionID or false] = true end
        v:Lookup(function()
            local now = v.result
            local still = {}
            for _, r in ipairs(now and now.rows or {}) do
                if not r.mine and wanted[r.auctionID or false] then still[#still + 1] = r end
            end
            if #still == 0 and single then
                -- the same listing can come back under a new id: take the first at that price
                for _, r in ipairs(now and now.rows or {}) do
                    if not r.mine and r.price == single then still[1] = r break end
                end
            end
            if #still == 0 then
                AF:Print(#rows == 1 and "That listing is gone. The list has been refreshed."
                    or "Those listings are gone. The list has been refreshed.")
                return
            end
            if #still < #rows then
                AF:Print(string.format("%d of the %d listings you picked are gone.", #rows - #still, #rows))
            end
            v.picked = {}
            for _, r in ipairs(still) do v.picked[r] = true end
            M.BeginPurchase(now, 1, nil, still)
            v:Refresh()
        end)
    end)
    v.buyBtn:SetPoint("TOPRIGHT", -12, -58)

    -- Verdict from the safety checks on the live listings (hidden while buying)
    v.verdict = MakeLabel(v, "GameFontHighlightSmall")
    v.verdict:SetPoint("TOPLEFT", 12, -96)
    v.verdict:SetPoint("TOPRIGHT", -12, -96)
    v.verdict:SetHeight(28)
    v.verdict:SetJustifyV("TOP")
    v.verdict:SetWordWrap(true)

    -- Confirm bar (shown during a purchase)
    v.bar = CreateFrame("Frame", nil, v)
    v.bar:SetPoint("TOPLEFT", 12, -94)
    v.bar:SetPoint("TOPRIGHT", -12, -94)
    v.bar:SetHeight(36)
    v.bar.bg = v.bar:CreateTexture(nil, "BACKGROUND")
    v.bar.bg:SetAllPoints()
    v.bar.bg:SetColorTexture(0.2, 0.15, 0.02, 0.9)
    v.bar.text = MakeLabel(v.bar, "GameFontHighlight")
    v.bar.text:SetPoint("LEFT", 10, 0)
    v.bar.cancel = MakeButton(v.bar, "Cancel", 80, 24, function() M.CancelPurchase() end)
    v.bar.cancel:SetPoint("RIGHT", -6, 0)
    v.bar.confirm = MakeButton(v.bar, "Confirm purchase", 140, 24, function() M.ConfirmPurchase() end)
    v.bar.confirm:SetPoint("RIGHT", v.bar.cancel, "LEFT", -6, 0)
    v.bar.text:SetPoint("RIGHT", v.bar.confirm, "LEFT", -10, 0)
    v.bar.text:SetWordWrap(false)
    v.bar:Hide()

    -- Listings
    local h1 = MakeLabel(v, "GameFontNormalSmall", "RIGHT")
    h1:SetPoint("TOPLEFT", 12, -140)
    h1:SetWidth(120)
    h1:SetText("Unit price")
    local h2 = MakeLabel(v, "GameFontNormalSmall", "RIGHT")
    h2:SetPoint("LEFT", h1, "RIGHT", 10, 0)
    h2:SetWidth(70)
    h2:SetText("Available")
    local ht = MakeLabel(v, "GameFontNormalSmall", "RIGHT")
    ht:SetPoint("LEFT", h2, "RIGHT", 10, 0)
    ht:SetWidth(60)
    ht:SetText("Time left")
    local h3 = MakeLabel(v, "GameFontNormalSmall", "LEFT")
    h3:SetPoint("LEFT", ht, "RIGHT", 14, 0)
    h3:SetText("Cumulative cost to buy up to this row")

    -- When the listings you'd compete with end (sell or expire), for timing your post.
    v.timing = MakeLabel(v, "GameFontHighlightSmall")
    v.timing:SetPoint("TOPLEFT", 12, -124)
    v.timing:SetPoint("TOPRIGHT", -12, -124)
    v.timing:SetWordWrap(false)

    v.rows = {}
    v.offset = 0
    local function makeRow(i)
        local r = CreateFrame("Button", nil, v)
        r:SetHeight(ROW_H)
        r:SetPoint("TOPLEFT", 12, -156 - (i - 1) * ROW_H)
        r:SetPoint("TOPRIGHT", -12, -156 - (i - 1) * ROW_H)
        local hl = r:CreateTexture(nil, "HIGHLIGHT")
        hl:SetAllPoints()
        hl:SetColorTexture(1, 1, 1, 0.12)
        r.sel = r:CreateTexture(nil, "BACKGROUND")
        r.sel:SetAllPoints()
        r.sel:SetColorTexture(0.2, 0.4, 0.8, 0.25)
        r.sel:Hide()
        r.price = MakeLabel(r, "GameFontHighlight", "RIGHT")
        r.price:SetPoint("LEFT", 0, 0)
        r.price:SetWidth(120)
        r.qty = MakeLabel(r, "GameFontHighlight", "RIGHT")
        r.qty:SetPoint("LEFT", r.price, "RIGHT", 10, 0)
        r.qty:SetWidth(70)
        r.time = MakeLabel(r, "GameFontHighlightSmall", "RIGHT")
        r.time:SetPoint("LEFT", r.qty, "RIGHT", 10, 0)
        r.time:SetWidth(60)
        r.note = MakeLabel(r, "GameFontHighlightSmall", "LEFT")
        r.note:SetPoint("LEFT", r.time, "RIGHT", 14, 0)
        -- Single items: press on a listing and drag over others to pick several. Shift-click
        -- picks everything from the last pick to here, ctrl-click adds or removes one.
        r:SetScript("OnMouseDown", function(btn, button)
            local row = btn.data
            if button ~= "LeftButton" or not row or row.mine then return end
            if not v.result or v.result.commodity or M.pending then return end
            if IsShiftKeyDown() and v.anchor then
                v:PickRange(v.anchor, btn.index)
            elseif IsControlKeyDown() then
                v.picked[row] = (not v.picked[row]) or nil
                v.anchor = btn.index
            else
                v.anchor = btn.index
                v:PickRange(btn.index, btn.index)
                v.dragging = true
            end
            v:Refresh()
        end)
        r:SetScript("OnEnter", function(btn)
            if not v.dragging then return end
            if not IsMouseButtonDown("LeftButton") then v.dragging = false return end
            if btn.data and v.anchor then
                v:PickRange(v.anchor, btn.index)
                v:Refresh()
            end
        end)
        r:SetScript("OnMouseUp", function() v.dragging = false end)
        r:SetScript("OnClick", function(btn)
            local row = btn.data
            if not row or row.mine then return end
            if not (v.result and v.result.commodity) then return end -- single items: handled on mouse down
            if v.result and v.result.commodity then
                -- buy everything up to and including this listing
                local total = 0
                for _, rr in ipairs(v.result.rows) do
                    if not rr.mine then total = total + rr.qty end
                    if rr == row then break end
                end
                v.qty:SetText(tostring(total))
            else
                v.selected = btn.index
            end
            v:Refresh()
        end)
        return r
    end

    v.footer = MakeLabel(v, "GameFontNormalSmall")
    v.footer:SetPoint("BOTTOMLEFT", 12, 6)
    v:EnableMouseWheel(true)
    v:SetScript("OnMouseWheel", function(self, delta)
        local total = self.result and #self.result.rows or 0
        local max = math.max(0, total - (self.numRows or 1))
        self.offset = math.min(max, math.max(0, self.offset - delta * 3))
        self:Refresh()
    end)
    v:SetScript("OnSizeChanged", function(self) if self:IsVisible() then self:Refresh() end end)

    function v:FirstOther()
        for i, r in ipairs(self.result and self.result.rows or {}) do
            if not r.mine then return i end
        end
    end

    -- Which listings are picked (single items only). v.picked is keyed by the row itself,
    -- so scrolling doesn't disturb it; v.selected stays the first of them.
    v.picked = {}
    function v:PickRange(a, b)
        if a > b then a, b = b, a end
        self.picked = {}
        local rows = self.result and self.result.rows or {}
        for i = a, b do
            local row = rows[i]
            if row and not row.mine then self.picked[row] = true end
        end
        self.selected = nil
        for i, row in ipairs(rows) do
            if self.picked[row] then self.selected = i break end
        end
    end
    function v:SelectOnly(index)
        self.picked = {}
        self.selected = index
        self.anchor = index
        local row = index and self.result and self.result.rows[index]
        if row then self.picked[row] = true end
    end
    -- cheapest first, as listed
    function v:PickedRows()
        local out = {}
        for _, row in ipairs(self.result and self.result.rows or {}) do
            if self.picked[row] and not row.mine then out[#out + 1] = row end
        end
        return out
    end

    -- Runs the buying rule (AF.Evaluate) on the live listings. The verdict is also what
    -- the scorecard records as "the plan" if you buy.
    function v:Assess()
        local res = self.result
        if not res or not self.target then self.assess = nil return end
        local entries, a = AF.Ref.Entries(res), nil
        local traded = AF.traded and AF.traded[self.target]
        if traded and traded >= (self.resultAt or 0) then
            -- these listings are from before you bought or posted: don't put it back on the list
            a = AF.Evaluate(self.target, entries)
        else
            a = AF:Consider(self.target, entries, "live")
        end
        a.at = time()
        AF.lastVerdict = AF.lastVerdict or {}
        AF.lastVerdict[self.target] = a
        self.assess = a
        if AF.findsDirty then
            -- keep the Deals list in step, without redrawing this view from inside itself
            C_Timer.After(0, function() if AF.findsDirty then AF:Reanalyze() end end)
        end
    end

    -- the quantity the safety checks allow, from the live listings
    function v:FillProfitable()
        local a = self.assess
        if not a or a.rejected then return end
        if self.result and self.result.commodity then
            if (a.qty or 0) > 0 then self.qty:SetText(tostring(a.qty)) end
        else
            -- single items: select the cheapest listing under the safe price
            self:SelectOnly(nil)
            for i, r in ipairs(self.result and self.result.rows or {}) do
                if not r.mine and a.cutoff and r.price <= a.cutoff then
                    self:SelectOnly(i)
                    break
                end
            end
            local n = self.numRows or 1
            if self.selected and (self.selected <= self.offset or self.selected > self.offset + n) then
                self.offset = self.selected - 1
            end
        end
        self:Refresh()
    end

    -- Listings you'd be competing with when you relist: priced above the safe buy price
    -- (you wouldn't buy them) and at or under your resale price. Counts how many units
    -- end (sell or expire) soon, so you can post after the cheap competition clears.
    function v:TimingText()
        local res = self.result
        if not res then return "" end
        local a = self.assess
        local low = (a and a.cutoff and a.cutoff > 0) and a.cutoff or 0
        local high = (a and a.exit) or AF.Ref.Price(self.target)
        if not high then return "" end
        local soon, mid, later, unknown = 0, 0, 0, 0
        for _, r in ipairs(res.rows) do
            local unit = r.price
            if not r.mine and unit > low and unit <= high then
                local left = M.TimeLeftMax(r)
                if not left then unknown = unknown + r.qty
                elseif left <= 7200 then soon = soon + r.qty
                elseif left <= 43200 then mid = mid + r.qty
                else later = later + r.qty end
            end
        end
        local total = soon + mid + later + unknown
        if total == 0 then
            return "|cff1eff00Timing: no other listings between the safe buy price and your resale price (" .. AF.FormatMoney(high) .. ").|r"
        end
        local advice
        if soon >= total * 0.5 then
            advice = "|cff1eff00most end within 2h: post after they clear|r"
        elseif later >= total * 0.5 then
            advice = "|cffff9a33most have 12h+ left: expect to wait, or undercut them|r"
        else
            advice = "|cffffd100mixed: check again before you post|r"
        end
        return string.format("Timing: %d unit%s compete up to your resale price %s  -  end within 2h: %d, 2-12h: %d, 12h+: %d%s  -  %s",
            total, total == 1 and "" or "s", AF.FormatMoney(high), soon, mid, later,
            unknown > 0 and (", unknown: " .. unknown) or "", advice)
    end

    function v:VerdictText()
        local a = self.assess
        if not a then return "" end
        if a.rejected then
            local t = {}
            for _, x in ipairs(a.vetoes) do t[#t + 1] = x.text end
            return "|cffff4040NOT A BUY:|r " .. table.concat(t, "; ")
        end
        local head = "|cff1eff00BUY the cheapest:|r "
        if a.overBudget then
            head = "|cffff9a33OVER YOUR LIMIT|r (" .. a.budget[1].text .. "): "
        end
        local s = AF.settings
        if a.reset then
            if not a.overBudget then head = "|cffffd100RESET, a bet not a bargain - buy all " .. a.qty .. " up to " .. AF.FormatMoney(a.top) .. ":|r " end
            return head .. string.format(
                "%s (%s each on average), relist at %s each, %d%% over the usual %s  -  if it all sells: %s (%d%%) after the cut and deposit  -  if it goes back at the usual price: %s  -  %d sold in the last day",
                AF.FormatMoney(a.cost), AF.FormatMoney(a.buy), AF.FormatMoney(a.exit), math.floor((a.raise or 0) * 100 + 0.5),
                AF.FormatMoney(a.ref), AF.FormatMoney(a.profit), math.floor((a.roi or 0) * 100 + 0.5),
                AF.FormatMoney(a.worst or 0), a.sold or 0)
        end
        if a.bulk then
            if not a.overBudget then head = "|cff1eff00BUY ALL " .. a.qty .. " under the usual price:|r " end
            return head .. string.format(
                "%s (%s each on average, up to %s), relist at %s each (next listing %s, usual %s)  -  less the %d%% cut and %s for %d lost deposit%s: profit %s, %d%% return  -  %d sold in the last day",
                AF.FormatMoney(a.cost), AF.FormatMoney(a.buy), AF.FormatMoney(a.top or a.buy), AF.FormatMoney(a.exit),
                AF.FormatMoney(a.next), AF.FormatMoney(a.ref), math.floor((s.cut or 0.05) * 100 + 0.5),
                AF.FormatMoney(a.depositCost * a.qty), s.failPosts or 1, (s.failPosts or 1) == 1 and "" or "s",
                AF.FormatMoney(a.profit), math.floor((a.roi or 0) * 100 + 0.5), a.sold or 0)
        end
        local mark = AF.Ref.MarkText(a)
        return head .. string.format(
            "%s, relist at %s (next listing %s, usual %s)  -  less the %d%% cut and %s for %d lost deposit%s: profit %s, %d%% return  -  %d sold in the last day",
            AF.FormatMoney(a.cost), AF.FormatMoney(a.exit), AF.FormatMoney(a.next), AF.FormatMoney(a.ref),
            math.floor((s.cut or 0.05) * 100 + 0.5), AF.FormatMoney(a.depositCost), s.failPosts or 1,
            (s.failPosts or 1) == 1 and "" or "s", AF.FormatMoney(a.profit), math.floor((a.roi or 0) * 100 + 0.5),
            a.sold or 0) .. (mark and ("  -  " .. mark) or "")
    end

    -- The highest unit price the rule would still buy at.
    function v:FlipCutoff()
        local a = self.assess
        if a and not a.rejected and a.cutoff and a.cutoff > 0 then return a.cutoff end
        return nil
    end

    -- Summary of the live listings: how deep the market is, how the cheapest price
    -- compares with the rest of the listings and the usual price, and how much is under the cutoff.
    function v:VerifyText()
        local res = self.result
        if not res then return self.loading and "|cff808080checking live listings...|r" or "" end
        local others, units = {}, 0
        for _, r in ipairs(res.rows) do
            if not r.mine then
                others[#others + 1] = r
                units = units + r.qty
            end
        end
        if #others == 0 then
            return "|cffff9a33No listings from other sellers right now.|r"
        end
        local lowest = others[1].price
        -- live market = price at the 25th percentile of the quantity listed
        local need, acc, live = math.max(1, units * 0.25), 0, lowest
        for _, r in ipairs(others) do
            acc = acc + r.qty
            live = r.price
            if acc >= need then break end
        end

        local bits = {}
        bits[#bits + 1] = string.format("%d listing%s, %d unit%s", #others, #others == 1 and "" or "s",
            units, units == 1 and "" or "s")
        bits[#bits + 1] = "lowest " .. AF.FormatMoney(lowest)
        bits[#bits + 1] = "live market " .. AF.FormatMoney(live)

        local market = AF.Ref.Price(self.target)
        if market and market > 0 then
            local diff = (lowest / market - 1) * 100
            local tone = diff <= -15 and "|cff1eff00" or (diff <= 5 and "|cffffd100" or "|cffff9a33")
            bits[#bits + 1] = string.format("%slowest is %d%% %s the usual price (%s)|r", tone,
                math.floor(math.abs(diff) + 0.5), diff < 0 and "below" or "above", AF.FormatMoney(market))
        end
        if live > lowest * 1.5 then
            bits[#bits + 1] = "|cffff9a33lowest is far under the rest: check it's not a one-off|r"
        end

        local cutoff = self:FlipCutoff()
        if cutoff then
            local under = 0
            for _, r in ipairs(others) do
                if r.price <= cutoff then under = under + r.qty end
            end
            bits[#bits + 1] = under > 0
                and string.format("|cff1eff00%d unit%s under the safe price (%s)|r", under, under == 1 and "" or "s", AF.FormatMoney(cutoff))
                or string.format("|cffff9a33nothing under the safe price (%s)|r", AF.FormatMoney(cutoff))
        end
        return table.concat(bits, "  |cff808080-|r  ")
    end

    -- after (optional): called once the fresh listings are on screen
    function v:Lookup(after)
        if not self.target or not AF.ahOpen then return end
        self.loading = true
        self:Refresh()
        local target = self.target
        M.DropSweep()
        M.Search(target, function(res)
            if self.target ~= target then return end -- you moved on to another item
            self.loading = false
            self.result = res
            self.resultAt = GetTime()
            self:SelectOnly(nil)
            self:Assess()
            if after then
                self:Refresh()
                after()
                return
            end
            if self.autoFill then
                self.autoFill = false
                if self.assess and not self.assess.rejected then self:FillProfitable() return end
            end
            self:Refresh()
        end, true)
    end

    function v:UpdateEstimate()
        local res = self.result
        if not res then self.estimate:SetText("") return end
        if res.commodity then
            local qty = tonumber(self.qty:GetText()) or 1
            local cost, got = M.Estimate(res.rows, qty)
            if got < qty then
                self.estimate:SetText(string.format("Only %d available: %s", got, AF.FormatMoney(cost)))
            else
                self.estimate:SetText(string.format("%d for about %s", qty, AF.FormatMoney(cost)))
            end
        else
            local picked = self:PickedRows()
            if #picked > 1 then
                local sum = 0
                for _, r in ipairs(picked) do sum = sum + r.price end
                self.estimate:SetText(string.format("%d listings for %s", #picked, AF.FormatMoney(sum)))
            else
                local row = picked[1] or res.rows[self:FirstOther() or 0]
                self.estimate:SetText(row and ("1 for " .. AF.FormatMoney(row.price)) or "")
            end
        end
    end

    function v:UpdatePurchase()
        local pend = M.pending
        local bar = self.bar
        self.verdict:SetShown(not pend)
        self.timing:SetShown(not pend)
        if not pend then
            bar:Hide()
            self:UpdateSendState()
            return
        end
        bar:Show()
        bar.confirm:SetShown(pend.state == "ready")
        self:UpdateSendState()
        bar.cancel:SetText((pend.state == "done" or pend.state == "failed") and "Close" or "Cancel")
        local name = select(4, ItemInfo(pend.itemID))
        if pend.state == "pricing" then
            bar.text:SetText("Getting a firm price...")
        elseif pend.state == "ready" and pend.batch then
            local a = self.assess
            local text = string.format("Buying %d listings of %s for %s in all, one click each: next is %s (%d of %d)",
                pend.count, name, AF.FormatMoney(pend.batchTotal), AF.FormatMoney(pend.total), pend.index, pend.count)
            if a and a.exit then
                local profit = 0
                for _, b in ipairs(pend.batch) do
                    profit = profit + a.exit * (1 - AF.settings.cut) - (a.depositCost or 0) - b.price
                end
                text = text .. string.format("  -  est. profit %s if all resell at %s", AF.FormatMoney(profit), AF.FormatMoney(a.exit))
            end
            local over = 0
            for _, b in ipairs(pend.batch) do
                if a and a.cutoff and b.price > a.cutoff then over = over + 1 end
            end
            if a and a.rejected then
                text = "|cffff4040NOT RECOMMENDED|r " .. text
            elseif over > 0 then
                text = string.format("|cffff9a33%d ABOVE THE RULE'S BUY PRICE|r (%s) ", over, AF.FormatMoney(a.cutoff)) .. text
            elseif pend.count > 1 and a and not a.bulk then
                text = "|cffff9a33SEVERAL COPIES|r (the rule was tested buying one) " .. text
            end
            bar.text:SetText(text)
        elseif pend.state == "ready" then
            local text = string.format("Buy %dx %s for %s total (%s each)", pend.qty, name,
                AF.FormatMoney(pend.total), AF.FormatMoney(pend.unit))
            local a0 = self.assess
            if a0 and a0.exit and pend.itemID == self.target then
                local profit = (a0.exit * (1 - AF.settings.cut) - (a0.depositCost or 0)) * pend.qty - pend.total
                text = text .. string.format("  -  est. profit %s after cut and deposit", AF.FormatMoney(profit))
            end
            local res = self.result
            if res and res.commodity then
                local est = M.Estimate(res.rows, pend.qty)
                if est > 0 and pend.total > est * 1.05 then
                    text = "|cffff4040PRICE ROSE|r " .. text
                end
            end
            local a = self.assess
            local unit = pend.unit or (pend.total and pend.qty and pend.qty > 0 and pend.total / pend.qty)
            if a and (a.rejected or pend.qty > (a.qty or 0) or (unit and a.cutoff and unit > a.cutoff)) then
                text = "|cffff4040NOT RECOMMENDED|r " .. text
            elseif a and a.bulk and pend.qty < (a.qty or 0) then
                -- part of a cheap group: the rest stays listed in front of yours
                text = string.format("|cffff9a33PARTIAL|r (the %d cheaper units you leave will sit under your listing) ",
                    a.qty - pend.qty) .. text
            elseif a and a.overBudget then
                text = "|cffff9a33OVER YOUR LIMIT|r " .. text
            end
            bar.text:SetText(text)
        elseif pend.state == "sent" then
            bar.text:SetText(pend.batch and string.format("Purchase sent... (%d of %d)", pend.index, pend.count)
                or "Purchase sent...")
        elseif pend.state == "done" then
            bar.text:SetText(pend.batch and string.format("|cff1eff00Purchased %d of %d for %s.|r%s", pend.bought, pend.count,
                AF.FormatMoney(pend.spent), pend.missed > 0 and ("  " .. pend.missed .. " had already sold.") or "")
                or "|cff1eff00Purchased.|r")
        else
            bar.text:SetText("|cffff4040" .. (pend.why or "Purchase failed.") .. "|r")
        end
    end

    -- Confirm (and Buy, for stackables) send a request to the game, which drops it without
    -- a word if another request is still in flight. So those buttons are only live while
    -- the game is ready; that is usually a fraction of a second.
    function v:UpdateSendState()
        local pend = M.pending
        local can = M.CanSend() and not (pend and pend.checking)
        if pend and pend.state == "ready" then
            self.bar.confirm:SetEnabled(can)
            self.bar.confirm:SetText(can and "Confirm purchase" or "One moment...")
            -- the Buy button is the confirm button too, so the mouse can stay where it is
            self.buyBtn:SetText(pend.checking and "Checking..."
                or pend.batch and string.format("Confirm %d of %d", pend.index, pend.count) or "Confirm")
            self.buyBtn:SetEnabled(can)
            return
        end
        local res = self.result
        local base = res ~= nil and #res.rows > 0 and not self.loading
        local picked = (res and not res.commodity) and #self:PickedRows() or 0
        self.buyBtn:SetText(picked > 1 and ("Buy " .. picked .. "...") or "Buy...")
        if res and res.commodity then base = base and can end
        self.buyBtn:SetEnabled(base and not (pend and (pend.state == "pricing" or pend.state == "sent")))
    end
    local sinceCheck = 0
    v:SetScript("OnUpdate", function(self, elapsed)
        sinceCheck = sinceCheck + (elapsed or 0)
        if sinceCheck < 0.1 then return end
        sinceCheck = 0
        if self.dragging and not IsMouseButtonDown("LeftButton") then self.dragging = false end
        if self.target then self:UpdateSendState() end
    end)
    -- Leaving the view with a purchase still waiting for Confirm cancels it, so it can't
    -- sit there holding everything else up.
    v:SetScript("OnHide", function()
        local pend = M.pending
        if pend and (pend.state == "ready" or pend.state == "pricing") then M.CancelPurchase() end
    end)

    function v:Refresh()
        if NeedsAH(self, "Open the auction house to buy.") then return end
        if not self.target then
            self.title:SetText("Pick an item")
            self.sub:SetText("Click a row in Deals to look up its live listings here.")
            self.verify:SetText("")
            self.verdict:SetText("")
            self.timing:SetText("")
            self.icon:SetTexture(134400)
            for _, r in ipairs(self.rows) do r:Hide() end
            self.footer:SetText("")
            self.estimate:SetText("")
            self.buyBtn:Disable()
            self:UpdatePurchase()
            return
        end
        local colored, _, icon = ItemInfo(self.target)
        FitTitle(self.title, colored, "GameFontNormalSmall")
        self.icon:SetTexture(icon)

        local d = AF.Ref.Get(self.target)
        local parts = {}
        if self.loading then parts[#parts + 1] = "looking up live listings..." end
        if d then
            parts[#parts + 1] = "usual price " .. AF.FormatMoney(d.ref) .. (d.stable and "" or " |cffff9a33(moving)|r")
            if (d.paid or 0) > 0 then parts[#parts + 1] = "buyers paid " .. AF.FormatMoney(d.paid) end
            parts[#parts + 1] = (d.sold or 0) .. " sold in the last day"
        end
        local be = M.BreakEven(self.target)
        if be then parts[#parts + 1] = "your break-even " .. AF.FormatMoney(be) end
        self.sub:SetText(table.concat(parts, "   "))
        self.verify:SetText(self:VerifyText())
        self.verdict:SetText(self.loading and "" or self:VerdictText())
        self.timing:SetText(self.loading and "" or self:TimingText())
        self.verdict:SetShown(not M.pending)
        self.timing:SetShown(not M.pending)

        local res = self.result
        local n = FitRows(self, 156, 22, makeRow)
        local total = res and #res.rows or 0
        local maxOff = math.max(0, total - n)
        if self.offset > maxOff then self.offset = maxOff end
        -- running total includes the listings scrolled past
        local cum = 0
        for k = 1, self.offset do
            local row = res.rows[k]
            if row and not row.mine then cum = cum + row.qty * row.price end
        end
        for i, r in ipairs(self.rows) do
            local idx = self.offset + i
            local row = (i <= n and res) and res.rows[idx] or nil
            r.data = row
            r.index = idx
            if row then
                r.price:SetText(AF.FormatMoney(row.price))
                r.qty:SetText(tostring(row.qty))
                local left = M.TimeLeftMax(row)
                local tcol = (left and left <= 1800) and "|cffff9a33" or ((left and left <= 7200) and "|cffffd100" or "|cffc0c0c0")
                r.time:SetText(tcol .. M.TimeLeftText(row) .. "|r")
                if not row.mine then cum = cum + row.qty * row.price end
                local note = row.mine and "|cff9d9d9dyours|r" or AF.FormatMoney(cum)
                if (res.variants or 0) > 1 and row.link then
                    -- gear with several versions: say which one this listing is
                    local name = row.link:match("%[(.-)%]")
                    if name then note = note .. "   |cffc0c0c0" .. name .. "|r" end
                end
                r.note:SetText(note)
                r.sel:SetShown((not res.commodity) and self.picked[row] == true)
                r:Show()
            else
                r:Hide()
            end
        end
        local hint = (res and not res.commodity and total > 1)
            and "   |cffc0c0c0Drag over listings to pick several (shift-click: a range, ctrl-click: one more).|r" or ""
        self.footer:SetText(ScrollText("Listings", self.offset, n, total) .. hint)
        self:UpdateEstimate()
        self:UpdatePurchase()
        self:UpdateSendState()
    end

    v:SetScript("OnShow", function(self) self:Refresh() end)
end

-- Open the Buy view for an item and look up its listings.
function AF:BuyTarget(itemID, qty)
    local panel = self.tabPanel
    if not panel then return end
    local v = panel.views.buy
    v.target = itemID
    v.result = nil
    v.selected = nil
    v.picked, v.anchor, v.dragging = {}, nil, false
    v.assess = nil
    v.offset = 0
    -- the quantity is recalculated from the live listings as soon as they arrive
    v.qty:SetText(tostring(math.max(1, qty or 1)))
    v.autoFill = true
    v:Lookup()
end

-- Gold changed: your limits changed, so re-run the checks on what's on screen.
function AF:OnMoneyChangedBuy()
    local panel = self.tabPanel
    local v = panel and panel.views.buy
    if v and v:IsVisible() and v.result then
        v:Assess()
        v:Refresh()
    end
end

function AF:OnPurchaseState()
    AF.Popup.OnPurchase()
    local panel = self.tabPanel
    if not panel then return end
    local v = panel.views.buy
    if v:IsVisible() then v:UpdatePurchase() end
    local pend = M.pending
    if pend and pend.state == "done" then
        C_Timer.After(2.5, function()
            if M.pending == pend then
                M.pending = nil
                if v:IsVisible() then v:Lookup() end
            end
        end)
    elseif pend and pend.state == "failed" and not pend.reloaded then
        -- show what is really there now; the message stays up until you close it or buy again
        pend.reloaded = true
        if v:IsVisible() then v:Lookup() end
    end
end

-- SELL --------------------------------------------------------------------------------

local SELL_ROWS = 18

function AF:BuildSellView(p, v)
    v.duration = AF.settings and AF.settings.postDuration or 2
    v.offset = 0

    -- Left: what's in your bags
    local hdr = MakeLabel(v, "GameFontNormalSmall")
    hdr:SetPoint("TOPLEFT", 12, -8)
    hdr:SetText("Sellable items in your bags (most valuable first, at the usual price)")

    v.rows = {}
    local function makeRow(i)
        local r = CreateFrame("Button", nil, v)
        r:SetSize(400, ROW_H)
        r:SetPoint("TOPLEFT", 12, -26 - (i - 1) * ROW_H)
        local hl = r:CreateTexture(nil, "HIGHLIGHT")
        hl:SetAllPoints()
        hl:SetColorTexture(1, 1, 1, 0.12)
        r.sel = r:CreateTexture(nil, "BACKGROUND")
        r.sel:SetAllPoints()
        r.sel:SetColorTexture(0.2, 0.4, 0.8, 0.25)
        r.sel:Hide()
        r.icon = r:CreateTexture(nil, "ARTWORK")
        r.icon:SetSize(18, 18)
        r.icon:SetPoint("LEFT", 2, 0)
        r.name = MakeLabel(r, "GameFontHighlightSmall")
        r.name:SetPoint("LEFT", 26, 0)
        r.name:SetWidth(230)
        r.name:SetWordWrap(false)
        r.count = MakeLabel(r, "GameFontHighlightSmall", "RIGHT")
        r.count:SetPoint("LEFT", r.name, "RIGHT", 4, 0)
        r.count:SetWidth(40)
        r.value = MakeLabel(r, "GameFontHighlightSmall", "RIGHT")
        r.value:SetPoint("LEFT", r.count, "RIGHT", 4, 0)
        r.value:SetWidth(90)
        r:SetScript("OnClick", function(btn)
            if btn.entry then v:Select(btn.entry) end
        end)
        r:SetScript("OnEnter", function(btn)
            if not btn.entry then return end
            GameTooltip:SetOwner(btn, "ANCHOR_RIGHT")
            if btn.entry.link then GameTooltip:SetHyperlink(btn.entry.link) end
            GameTooltip:Show()
        end)
        r:SetScript("OnLeave", function() GameTooltip:Hide() end)
        return r
    end
    v.makeRow = makeRow

    v.listFooter = MakeLabel(v, "GameFontNormalSmall")
    v.listFooter:SetPoint("BOTTOMLEFT", 12, 6)
    v:SetScript("OnSizeChanged", function(self) if self:IsVisible() then self:Refresh() end end)

    v:EnableMouseWheel(true)
    v:SetScript("OnMouseWheel", function(self, delta)
        local max = math.max(0, #(self.entries or {}) - (self.numRows or 1))
        self.offset = math.min(max, math.max(0, self.offset - delta * 3))
        self:Refresh()
    end)

    -- Right: the listing you're about to post
    local X = 440
    v.title = MakeLabel(v, "GameFontNormalLarge")
    v.title:SetPoint("TOPLEFT", X, -8)
    v.title:SetPoint("TOPRIGHT", v, "TOPRIGHT", -12, -8)
    v.title:SetJustifyV("TOP")
    v.title:SetText("Select an item")

    v.market = MakeLabel(v, "GameFontHighlightSmall")
    v.market:SetPoint("TOPLEFT", v.title, "BOTTOMLEFT", 0, -6)
    v.market:SetPoint("TOPRIGHT", v, "TOPRIGHT", -12, 0)
    v.market:SetWordWrap(true)
    v.market:SetJustifyV("TOP")

    local ql = MakeLabel(v, "GameFontNormalSmall")
    ql:SetPoint("TOPLEFT", X, -96)
    ql:SetText("Quantity:")
    v.qty = MakeEdit(v, 60)
    v.qty:SetPoint("LEFT", ql, "RIGHT", 10, 0)
    v.qty:SetNumeric(true)
    v.qty:SetScript("OnTextChanged", function(_, user) if user then v:UpdateInfo() end end)
    v.allBtn = MakeButton(v, "All", 40, 22, function()
        if v.sel then v.qty:SetText(tostring(v.sel.commodity and v.sel.count or 1)) v:UpdateInfo() end
    end)
    v.allBtn:SetPoint("LEFT", v.qty, "RIGHT", 6, 0)

    local pl = MakeLabel(v, "GameFontNormalSmall")
    pl:SetPoint("TOPLEFT", X, -128)
    pl:SetText("Price each (gold):")
    v.price = MakeEdit(v, 90)
    v.price:SetPoint("LEFT", pl, "RIGHT", 10, 0)
    v.price:SetMaxLetters(14)
    v.price:SetScript("OnTextChanged", function(_, user)
        if user then v.priceDirty = true v:UpdateInfo() end
    end)
    v.sugBtn = MakeButton(v, "Suggested", 84, 22, function()
        if not v.sel then
            AF:Print("Pick an item from your bags first.")
            return
        end
        if not v.suggested then v:ComputeSuggestion() end
        if v.suggested then
            v.price:SetText(GoldText(v.suggested))
            v.priceDirty = false
            v:UpdateInfo()
        elseif not v.result then
            AF:Print("Still looking up the live listings for this item. Try again in a moment.")
        else
            AF:Print("No price to suggest: nobody else is listing it, and the price file has nothing for it.")
        end
    end)
    v.sugBtn:SetPoint("LEFT", v.price, "RIGHT", 6, 0)

    local dl = MakeLabel(v, "GameFontNormalSmall")
    dl:SetPoint("TOPLEFT", X, -160)
    dl:SetText("Duration:")
    v.durBtns = {}
    local prev
    for _, d in ipairs(M.DURATIONS) do
        local b = MakeButton(v, d.label, 50, 22, function()
            v.duration = d.id
            AF.settings.postDuration = d.id -- deposits in the buying rule use the length you post with
            v:UpdateInfo()
        end)
        if prev then b:SetPoint("LEFT", prev, "RIGHT", 4, 0) else b:SetPoint("LEFT", dl, "RIGHT", 10, 0) end
        v.durBtns[d.id] = b
        prev = b
    end

    v.info = MakeLabel(v, "GameFontHighlight")
    v.info:SetPoint("TOPLEFT", X, -196)
    v.info:SetPoint("TOPRIGHT", v, "TOPRIGHT", -12, -196)
    v.info:SetWordWrap(true)
    v.info:SetJustifyV("TOP")

    v.postBtn = MakeButton(v, "Post auction", 130, 28, function() v:DoPost() end)
    v.postBtn:SetPoint("TOPLEFT", X, -320)

    -- bag contents -------------------------------------------------------------------
    function v:LoadBags()
        local keep = self.sel and (self.sel.stackable and self.sel.itemID or nil)
        self.entries = M.BagItems()
        if self.sel then
            local found
            for _, e in ipairs(self.entries) do
                if keep and e.itemID == keep then found = e break end
            end
            self.sel = found -- gear stacks move around, so drop the selection
        end
    end

    function v:Select(entry)
        self.sel = entry
        self.result = nil
        self.priceDirty = false
        self.suggested = nil
        self.sug = nil
        self.qty:SetText(tostring(entry.commodity and entry.count or 1)) -- single items post one per click
        self.price:SetText("")
        self:Refresh()
        local target = entry.commodity and entry.itemID or C_AuctionHouse.GetItemKeyFromItem(entry.loc)
        M.Search(target, function(res)
            if not self.sel or self.sel.itemID ~= entry.itemID then return end
            self.result = res
            self:ComputeSuggestion()
            if self.suggested and not self.priceDirty then
                self.price:SetText(GoldText(self.suggested))
            end
            self:Refresh()
        end, true)
    end

    -- Works out the suggested price (from the live listings if we have them).
    function v:ComputeSuggestion()
        local e = self.sel
        if not e then return end
        local lowest = self.result and M.LowestOther(self.result.rows) or nil
        local ok, sug = pcall(M.SuggestSellPrice, e.itemID, lowest, self.result and AF.Ref.Entries(self.result) or nil)
        if ok and sug then
            self.sug = sug
            self.suggested = sug.price
        else
            self.sug, self.suggested = nil, nil
            AF:Print("Couldn't work out a suggested price: " .. tostring(sug))
        end
    end

    function v:UpdateInfo()
        local e = self.sel
        for id, b in pairs(self.durBtns) do b:SetEnabled(id ~= self.duration) end
        if not e then self.info:SetText("") self.postBtn:Disable() return end

        local qty = math.min(tonumber(self.qty:GetText()) or 0, e.commodity and e.count or 1)
        local price = ParseGold(self.price:GetText())
        local lines = {}
        local sug = self.sug
        if sug and sug.price then
            local head = sug.hold and "|cffff9a33HOLD:|r " or "|cff1eff00Suggested|r "
            lines[#lines + 1] = head .. AF.FormatMoney(sug.price) .. "  |cffc0c0c0(" .. sug.why .. ")|r"
            if sug.soldPerDay and sug.soldPerDay > 0 then
                lines[#lines + 1] = string.format("|cffc0c0c0%d sold in the last day%s|r", sug.soldPerDay,
                    (sug.paid or 0) > 0 and ("; buyers paid " .. AF.FormatMoney(sug.paid) .. " on average") or "")
            end
        end
        if price and sug and sug.floor and price < sug.floor then
            lines[#lines + 1] = "|cffff4040This price is below your floor (" .. AF.FormatMoney(sug.floor)
                .. "): you'd lose money or get less than a vendor pays.|r"
        end
        if qty > 0 and price then
            local cut = AF.settings.cut or 0.05
            local gross = price * qty
            local net = gross * (1 - cut)
            lines[#lines + 1] = string.format("Total listing: %s   You receive %s after the %d%% cut",
                AF.FormatMoney(gross), AF.FormatMoney(net), cut * 100 + 0.5)
            local dep = M.Deposit(e, self.duration, qty)
            if dep then
                lines[#lines + 1] = "Deposit: " .. AF.FormatMoney(dep) .. "  |cffc0c0c0(returned if it sells, lost if it expires or you cancel)|r"
            end
            -- what this sale means against what you paid (from the scorecard)
            local unitCost = AF.Ledger.UnitCost(e.itemID)
            if unitCost then
                local profit = net - unitCost * qty
                lines[#lines + 1] = string.format("%sIf it sells: %s%s|r  |cffc0c0c0(cost you %s each, deposits already lost included)|r",
                    profit >= 0 and "|cff1eff00" or "|cffff4040", profit >= 0 and "profit " or "loss ",
                    AF.FormatMoney(math.abs(profit)), AF.FormatMoney(unitCost))
                if dep and dep > 0 then
                    lines[#lines + 1] = string.format("|cffc0c0c0If it doesn't: you lose the %s deposit and your break-even rises to %s each|r",
                        AF.FormatMoney(dep), AF.FormatMoney((unitCost * qty + dep) / qty / (1 - cut)))
                end
            end
        end
        self.info:SetText(table.concat(lines, "\n"))
        self.postBtn:SetEnabled(qty > 0 and price ~= nil)
    end

    function v:DoPost()
        local e = self.sel
        if not e then return end
        local qty = math.min(tonumber(self.qty:GetText()) or 0, e.commodity and e.count or 1)
        local price = ParseGold(self.price:GetText())
        if qty <= 0 or not price then return end
        M.Post(e, qty, price, self.duration)
        AF:Print(string.format("Posting %dx %s at %s each...", qty, select(4, ItemInfo(e.itemID)),
            AF.FormatMoney(M.RoundPrice(price))))
    end

    function v:Refresh()
        if NeedsAH(self, "Open the auction house to sell.") then return end
        if not self.entries then self:LoadBags() end
        local list = self.entries
        local n = FitRows(self, 26, 22, self.makeRow)
        local max = math.max(0, #list - n)
        if self.offset > max then self.offset = max end
        self.listFooter:SetText(ScrollText("Items", self.offset, n, #list))
        for i, r in ipairs(self.rows) do
            local e = (i <= n) and list[self.offset + i] or nil
            r.entry = e
            if e then
                local colored, _, icon = ItemInfo(e.itemID)
                r.icon:SetTexture(icon)
                r.name:SetText(colored)
                r.count:SetText(tostring(e.count))
                local m = AF.Ref.Price(e.itemID)
                r.value:SetText(m and AF.FormatMoney(m) or "")
                r.sel:SetShown(self.sel == e)
                r:Show()
            else
                r:Hide()
            end
        end

        local e = self.sel
        if not e then
            FitTitle(self.title, "Select an item")
            self.market:SetText("Pick something from your bags. The price box is filled with the suggested price:\njust under the cheapest other listing (or under the old price when a few cheap ones sit below it), never below what you paid.")
            self:UpdateInfo()
            return
        end
        FitTitle(self.title, (ItemInfo(e.itemID)))
        local parts = {}
        local res = self.result
        if not res then
            parts[#parts + 1] = "Looking up live listings..."
        else
            local lowest = M.LowestOther(res.rows)
            local lowRow
            for _, r in ipairs(res.rows) do
                if not r.mine then lowRow = r break end
            end
            parts[#parts + 1] = lowest and ("Lowest other listing: " .. AF.FormatMoney(lowest)
                .. "  |cffc0c0c0(ends in " .. M.TimeLeftText(lowRow) .. ")|r") or "No other listings."
            if lowRow and (M.TimeLeftMax(lowRow) or 1e9) <= 1800 then
                parts[#parts + 1] = "|cffffd100The cheapest listing ends within 30 minutes: waiting may get you a better price.|r"
            end
            if #res.rows > 0 and res.rows[1].mine then parts[#parts + 1] = "You already hold the lowest listing." end
        end
        local d = AF.Ref.Get(e.itemID)
        if d then
            parts[#parts + 1] = "Usual price: " .. AF.FormatMoney(d.ref) .. (d.stable and "" or " |cffff9a33(moving)|r")
        end
        self.market:SetText(table.concat(parts, "\n"))
        self:UpdateInfo()
    end

    v:SetScript("OnShow", function(self)
        self:LoadBags()
        self:Refresh()
    end)
end

function AF:OnBagsChanged()
    local panel = self.tabPanel
    if not panel then return end
    local v = panel.views.sell
    if v:IsVisible() then
        v:LoadBags()
        v:Refresh()
    end
end

AF:RegisterEvent("BAG_UPDATE_DELAYED", function(self) self:OnBagsChanged() end)

-- AUCTIONS ---------------------------------------------------------------------------

local AUC_ROWS = 22

function AF:BuildAuctionsView(p, v)
    v.offset = 0
    v.armed = nil

    v.check = MakeButton(v, "Check undercuts now", 150, 24, function() M.CheckUndercuts(true) end)
    v.check:SetPoint("TOPLEFT", 12, -8)

    v.help = MakeLabel(v, "GameFontHighlightSmall")
    v.help:SetPoint("LEFT", v.check, "RIGHT", 12, 0)
    v.help:SetPoint("RIGHT", v, "RIGHT", -12, 0)
    v.help:SetWordWrap(false)
    v.help:SetText("Blizzard can't edit a listing: cancel it (items return by mail), then repost in Sell at the suggested price.")

    local cols = {
        { key = "action", w = 80,  label = "" },
        { key = "time",   w = 50,  label = "Left" },
        { key = "status", w = 200, label = "Status" },
        { key = "other",  w = 100, label = "Lowest other" },
        { key = "mine",   w = 100, label = "Your price" },
        { key = "qty",    w = 50,  label = "Qty" },
    }
    local off = 12
    for _, c in ipairs(cols) do
        c.off = off
        off = off + c.w + 6
    end
    local itemRightOff = off

    for _, c in ipairs(cols) do
        local h = MakeLabel(v, "GameFontNormalSmall", "RIGHT")
        h:SetPoint("TOPRIGHT", v, "TOPRIGHT", -c.off, -40)
        h:SetWidth(c.w)
        h:SetText(c.label)
    end
    local ih = MakeLabel(v, "GameFontNormalSmall")
    ih:SetPoint("TOPLEFT", 30, -40)
    ih:SetText("Item")

    v.rows = {}
    local function makeRow(i)
        local r = CreateFrame("Frame", nil, v)
        r:SetHeight(ROW_H)
        r:SetPoint("TOPLEFT", 8, -56 - (i - 1) * ROW_H)
        r:SetPoint("TOPRIGHT", -8, -56 - (i - 1) * ROW_H)
        r.icon = r:CreateTexture(nil, "ARTWORK")
        r.icon:SetSize(18, 18)
        r.icon:SetPoint("LEFT", 2, 0)
        r.cells = {}
        for _, c in ipairs(cols) do
            if c.key == "action" then
                local b = MakeButton(r, "Cancel", c.w, 20, function(btn) v:OnCancelClick(r) end)
                b:SetPoint("RIGHT", r, "RIGHT", -(c.off - 8), 0)
                r.cells.action = b
            else
                local fs = MakeLabel(r, "GameFontHighlightSmall", "RIGHT")
                fs:SetPoint("RIGHT", r, "RIGHT", -(c.off - 8), 0)
                fs:SetWidth(c.w)
                fs:SetWordWrap(false)
                r.cells[c.key] = fs
            end
        end
        local item = MakeLabel(r, "GameFontHighlightSmall")
        item:SetPoint("LEFT", 26, 0)
        item:SetPoint("RIGHT", r, "RIGHT", -(itemRightOff - 8), 0)
        item:SetWordWrap(false)
        r.cells.item = item
        return r
    end
    v.makeRow = makeRow

    v.footer = MakeLabel(v, "GameFontNormalSmall")
    v.footer:SetPoint("BOTTOMLEFT", 12, 6)
    v:SetScript("OnSizeChanged", function(self) if self:IsVisible() then self:Refresh() end end)

    v:EnableMouseWheel(true)
    v:SetScript("OnMouseWheel", function(self, delta)
        local max = math.max(0, #M.owned - (self.numRows or 1))
        self.offset = math.min(max, math.max(0, self.offset - delta * 3))
        self:Refresh()
    end)

    -- Cancelling forfeits the deposit, so it takes two clicks.
    function v:OnCancelClick(row)
        local a = row.auction
        if not a then return end
        if self.armed == a.auctionID then
            self.armed = nil
            M.Cancel(a.auctionID)
        else
            self.armed = a.auctionID
            self:Refresh()
            C_Timer.After(4, function()
                if self.armed == a.auctionID then
                    self.armed = nil
                    self:Refresh()
                end
            end)
        end
    end

    function v:Refresh()
        if NeedsAH(self, "Open the auction house to see your auctions.") then return end
        local list = M.owned
        local n = FitRows(self, 56, 22, self.makeRow)
        local max = math.max(0, #list - n)
        if self.offset > max then self.offset = max end
        self.footer:SetText(ScrollText("Auctions", self.offset, n, #list))
        for i, r in ipairs(self.rows) do
            local a = (i <= n) and list[self.offset + i] or nil
            r.auction = a
            if a then
                local colored, _, icon = ItemInfo(a.itemID)
                r.icon:SetTexture(icon)
                r.cells.item:SetText(colored)
                r.cells.qty:SetText(tostring(a.qty))
                local u = M.undercut[a.itemID]
                local unit = a.buyout -- always the price of one
                r.cells.mine:SetText(AF.FormatMoney(unit))
                r.cells.time:SetText(FmtTime(a.timeLeft))
                if u and u.other then
                    r.cells.other:SetText(AF.FormatMoney(u.other))
                    if u.other < (u.mine or unit) then
                        local sug = M.SuggestSellPrice(a.itemID, u.other, u.entries)
                        if sug.hold then
                            r.cells.status:SetText("|cffff4040UNDERCUT|r  |cffff9a33hold (below your cost)|r")
                        else
                            r.cells.status:SetText("|cffff4040UNDERCUT|r  suggest " .. AF.FormatMoney(sug.price))
                        end
                    else
                        r.cells.status:SetText("|cff1eff00OK|r")
                    end
                else
                    r.cells.other:SetText(u and "-" or "")
                    r.cells.status:SetText("|cff9d9d9d" .. (u and "no competition" or "not checked") .. "|r")
                end
                r.cells.action:SetText(self.armed == a.auctionID and "Sure?" or "Cancel")
                r:Show()
            else
                r:Hide()
            end
        end
    end

    v:SetScript("OnShow", function(self)
        M.RefreshOwned()
        self:Refresh()
    end)
end

function AF:OnOwnedUpdated()
    local panel = self.tabPanel
    if not panel then return end
    local v = panel.views.auctions
    if v:IsVisible() then v:Refresh() end
end
