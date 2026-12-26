local ADDON, AF = ...
local M = AF.Market

-- The deal popup: while the live scan runs, a deal that would make at least the profit you
-- set appears in a small window with a Buy button, so you don't have to open it from the
-- list. Turned on by the checkbox in the Deals view (settings.popup, settings.popupProfit).
--
-- The game wants a real click for every purchase, so nothing here buys by itself. A single
-- item is bought by one click, at exactly the price shown. For a stackable the game first
-- has to quote a firm price for the group, so that takes a second click on the same button.
local P = {}
AF.Popup = P

local ARM = 0.5        -- seconds the Buy button stays off after what it would buy changes
local GRACE = 10       -- seconds the scan waits for you when a deal appears
local LOOK_AGAIN = 20  -- listings older than this are judged again when you go for the popup
local RETRY = 2        -- seconds before a check the game didn't answer is tried again
local MAX_AGE = 180    -- a deal not seen for this long is no longer offered
local QUOTE_AGE = 15   -- a stackable's quoted price is let go if you walk away from it

local GetInfo = (C_Item and C_Item.GetItemInfo) or GetItemInfo

P.skipped = {} -- [itemID] = price you skipped it at (until the auction house closes)

local function Active(p)
    return p ~= nil and (p.state == "pricing" or p.state == "ready" or p.state == "sent")
end

local function Hovered()
    return P.frame ~= nil and P.frame:IsShown() and P.frame:IsMouseOver() and true or false
end

-- Is the popup in use on this screen at all?
local function Enabled()
    if not (AF.settings.popup and AF.ahOpen and AF.live.running) then return false end
    local panel = AF.tabPanel
    if not (panel and panel:IsShown()) then return false end
    -- you are already looking at an item to buy
    local buy = panel.currentView == "buy" and panel.views.buy
    return not (buy and buy.target)
end

local function Wanted(v)
    if not v or v.rejected or v.source ~= "live" then return false end
    if v.reset then return false end -- a bet, not a bargain: only in the Bulk view
    if (v.profit or 0) < (AF.settings.popupProfit or 0) then return false end
    if time() - (v.seen or 0) > MAX_AGE then return false end
    if not v.commodity and not (v.row and v.row.auctionID) then return false end
    local skipped = P.skipped[v.itemID]
    if skipped and math.abs(skipped - v.buy) <= 0.5 then return false end
    return (AF:FindShown(v, true))
end

-- The scan and other searches wait while the popup needs the game's attention: a purchase
-- sent while another request is on its way would be dropped, and one sent after the scan
-- has browsed again would be ignored.
function P.Holding()
    if not (P.frame and P.frame:IsShown()) then return false end
    return P.checking ~= nil or Hovered() or GetTime() < (P.graceUntil or 0)
end

M.Held = P.Holding

local function Notice(text, seconds)
    P.notice, P.noticeUntil = text, GetTime() + (seconds or 1.5)
end

-- Does this deal have to be looked up again before it can be bought? After a while because
-- it may have sold, and a single item also as soon as anything has browsed the auction
-- house, because the game then ignores a bid on it (M.Fresh in Market.lua).
local function Stale(v)
    return GetTime() - (v.looked or 0) > LOOK_AGAIN or not (v.commodity or M.Fresh(v.row))
end

local function CheckAgain(v)
    local itemID, row = v.itemID, v.row
    P.checking = v
    M.DropSweep()

    local function judge()
        local function judged(res)
            if P.checking ~= v then return end
            P.checking = nil
            if res then
                local now = AF:Consider(itemID, AF.Ref.Entries(res), "live")
                if now.rejected and P.itemID == itemID then
                    Notice("|cffff9a33Gone:|r it isn't a deal any more.")
                end
                if AF.findsDirty then AF:Reanalyze() end
            else
                P.retryAt = GetTime() + RETRY
            end
            P.Refresh()
        end
        local d = AF.Ref.Get(itemID)
        if d and not v.commodity then
            M.SearchLow(itemID, d.ref * (AF.settings.holdShare or 0.9), judged, true)
        else
            M.Search(itemID, judged, true)
        end
    end

    if #(M.itemKeys[itemID] or {}) < 2 or not (row and row.itemKey) or GetTime() - (v.looked or 0) > LOOK_AGAIN then
        judge()
        return
    end
    -- gear with several versions, judged a moment ago: one request for just this version is
    -- enough to see that the listing is still there and to make the game take a bid on it
    M.Search(row.itemKey, function(res)
        if P.checking ~= v then return end
        for _, r in ipairs(res and res.rows or {}) do
            if r.auctionID == row.auctionID and r.price == row.price then
                v.row, v.seen, P.checking = r, time(), nil
                P.Refresh()
                return
            end
        end
        judge()
    end, true)
end

-- Clicks ---------------------------------------------------------------------------------

function P.Buy()
    local pend = P.pend
    if pend then
        if pend.state == "ready" and M.pending == pend and GetTime() >= (P.armAt or 0) then M.ConfirmPurchase() end
        return
    end
    local v = P.deal
    if not v or P.notice or P.checking or GetTime() < (P.armAt or 0) then return end
    if Active(M.pending) or GetMoney() < v.cost then return end
    if Stale(v) then
        CheckAgain(v) -- clicked before the check on pointing at it had begun
        P.Refresh()
        return
    end
    if not M.CanSend() then return end

    -- what the scorecard records as the plan for this purchase
    v.at = time()
    AF.lastVerdict = AF.lastVerdict or {}
    AF.lastVerdict[v.itemID] = v
    P.plan = v
    -- no redrawing before this: the game would block the purchase (see "Buying" in Market.lua)
    M.BuyNow({ commodity = v.commodity and true or false, itemID = v.itemID, from = "popup" }, v.qty, v.row,
        function(pend) P.pend = pend end)
    P.Refresh()
end

function P.Skip()
    local pend = P.pend
    if pend then
        if pend.state ~= "sent" and M.pending == pend then M.CancelPurchase() end
        return
    end
    local v = P.deal
    if v then P.skipped[v.itemID] = v.buy end
    P.notice = nil
    P.Refresh()
end

-- Every change of a purchase, whoever started it (called from TradeUI.lua).
function P.OnPurchase()
    local pend = P.pend
    if pend then
        if pend.state == "done" then
            P.pend = nil
            Notice("|cff1eff00Bought|r for " .. AF.FormatCoins(pend.total or 0) .. ".")
        elseif pend.state == "failed" then
            P.pend = nil
            if pend.blocked then
                Notice("|cffff4040Not bought:|r blocked. Click the item's name instead.", 6)
            else
                Notice("|cffff4040Not bought:|r " .. (pend.short or "the reason is in your chat window."), 3)
            end
            if M.pending == pend then M.pending = nil end
            -- see at once whether it is still there: if so you can try again, if not it goes
            local v = P.plan
            if v and AF.finds[v.itemID] == v then
                v.looked = 0
                CheckAgain(v)
            end
        elseif M.pending ~= pend then
            P.pend = nil -- cancelled
        elseif pend.state == "ready" and pend.commodity and not P.quotedAt then
            P.quotedAt = GetTime()
            -- dearer than shown: make sure a quick second click can't agree to it unseen
            if P.plan and (pend.total or 0) > P.plan.cost * 1.01 then P.armAt = GetTime() + 1 end
        end
    end
    if not P.pend then P.quotedAt = nil end
    if P.notice then P.itemID = nil end -- whatever comes next counts as a new deal
    P.Refresh()
end

-- The window ------------------------------------------------------------------------------

local function Build()
    local f = CreateFrame("Frame", "AuctionFlipperPopup", UIParent, "BackdropTemplate")
    f:SetSize(330, 176)
    f:SetFrameStrata("DIALOG")
    f:SetClampedToScreen(true)
    if f.SetBackdrop then
        f:SetBackdrop({ bgFile = "Interface\\DialogFrame\\UI-DialogBox-Background-Dark",
            edgeFile = "Interface\\Tooltips\\UI-Tooltip-Border", tile = true, tileSize = 32, edgeSize = 16,
            insets = { left = 4, right = 4, top = 4, bottom = 4 } })
    end
    local pos = AF.settings.popupPos
    if type(pos) == "table" and pos[1] then
        f:SetPoint(pos[1], UIParent, pos[2], pos[3], pos[4])
    else
        f:SetPoint("CENTER", UIParent, "CENTER", 0, 160)
    end
    f:EnableMouse(true)
    f:SetMovable(true)
    f:RegisterForDrag("LeftButton")
    f:SetScript("OnDragStart", f.StartMoving)
    f:SetScript("OnDragStop", function(self)
        self:StopMovingOrSizing()
        local point, _, rel, x, y = self:GetPoint(1)
        AF.settings.popupPos = { point, rel, x, y }
    end)

    f.title = f:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    f.title:SetPoint("TOPLEFT", 12, -10)
    f.more = f:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
    f.more:SetPoint("TOPRIGHT", -12, -10)

    local item = CreateFrame("Button", nil, f)
    item:SetPoint("TOPLEFT", 10, -26)
    item:SetPoint("TOPRIGHT", -10, -26)
    item:SetHeight(32)
    item.icon = item:CreateTexture(nil, "ARTWORK")
    item.icon:SetSize(30, 30)
    item.icon:SetPoint("LEFT", 2, 0)
    item.name = item:CreateFontString(nil, "OVERLAY", "GameFontNormal")
    item.name:SetPoint("LEFT", item.icon, "RIGHT", 8, 0)
    item.name:SetPoint("RIGHT", -2, 0)
    item.name:SetJustifyH("LEFT")
    item.name:SetWordWrap(false)
    item:SetScript("OnEnter", function(self)
        local v = P.shown
        if not v then return end
        GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
        if v.row and v.row.link then GameTooltip:SetHyperlink(v.row.link) else GameTooltip:SetItemByID(v.itemID) end
        GameTooltip:AddLine(" ")
        GameTooltip:AddLine("Click: open it in the Buy view instead", 0.6, 0.8, 1)
        GameTooltip:Show()
    end)
    item:SetScript("OnLeave", function() GameTooltip:Hide() end)
    item:SetScript("OnClick", function()
        if P.shown and not P.pend then AF:OpenBuy(P.shown.itemID) P.Refresh() end
    end)
    f.item = item

    f.lines = {}
    for i = 1, 3 do
        local l = f:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
        l:SetPoint("TOPLEFT", 14, -48 - i * 17)
        l:SetJustifyH("LEFT")
        local r = f:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
        r:SetPoint("TOPRIGHT", -14, -48 - i * 17)
        r:SetJustifyH("RIGHT")
        f.lines[i] = { l = l, r = r }
    end
    f.note = f:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    f.note:SetPoint("BOTTOMLEFT", 14, 40)
    f.note:SetPoint("BOTTOMRIGHT", -14, 40)
    f.note:SetJustifyH("LEFT")
    f.note:SetWordWrap(false)

    f.buy = CreateFrame("Button", nil, f, "UIPanelButtonTemplate")
    f.buy:SetSize(206, 26)
    f.buy:SetPoint("BOTTOMLEFT", 10, 10)
    f.buy:SetScript("OnClick", P.Buy)
    f.skip = CreateFrame("Button", nil, f, "UIPanelButtonTemplate")
    f.skip:SetSize(96, 26)
    f.skip:SetPoint("BOTTOMRIGHT", -10, 10)
    f.skip:SetScript("OnClick", P.Skip)

    f:Hide()
    P.frame = f
end

-- Picks what to show and brings the window up to date. Called on every change and a few
-- times a second while the auction house is open.
function P.Refresh()
    if not AF.settings then return end
    local now = GetTime()
    if P.notice and now >= (P.noticeUntil or 0) then P.notice = nil end

    if not P.pend and not P.notice then
        local best, count = nil, 0
        if Enabled() then
            for itemID, v in pairs(AF.finds) do
                if Wanted(v) then
                    count = count + 1
                    -- the one on show stays put: nothing swaps places under your mouse
                    if itemID == P.itemID or (not (best and best.itemID == P.itemID)
                        and (not best or v.profit > best.profit or (v.profit == best.profit and itemID < best.itemID))) then
                        best = v
                    end
                end
            end
        end
        P.count = count
        if not best then
            P.deal, P.itemID, P.shown = nil, nil, nil
            if P.frame then P.frame:Hide() end
            return
        end
        if not P.frame then Build() end
        if best.itemID ~= P.itemID then
            P.graceUntil = now + GRACE
            P.armAt = now + ARM
        elseif P.shown and (P.shown.cost ~= best.cost or P.shown.qty ~= best.qty) then
            P.armAt = now + ARM
        end
        P.deal, P.itemID, P.shown = best, best.itemID, best
    end
    local f, v = P.frame, P.shown
    if not (f and v) then return end
    f:Show()

    local coins = AF.FormatCoins
    local name, _, quality, _, _, _, _, _, _, icon = GetInfo(v.itemID)
    name = name or ("item " .. v.itemID)
    -- the listing's own link names the version ("of the Bear") and carries its colour
    local label = v.row and v.row.link
    if not label then
        local c = quality and ITEM_QUALITY_COLORS and ITEM_QUALITY_COLORS[quality]
        label = c and (c.hex .. name .. "|r") or name
    end
    f.item.icon:SetTexture(icon or 134400)
    f.item.name:SetText(v.qty > 1 and (v.qty .. " x " .. label) or label)
    f.title:SetText("Auction Flipper: deal found")
    local others = (P.count or 0) - 1
    f.more:SetText(others > 0 and (others .. " more waiting") or "")

    local pend = P.pend
    local cost, profit = v.cost, v.profit
    if pend and pend.commodity and pend.total then
        cost, profit = pend.total, v.profit - (pend.total - v.cost)
    end
    f.lines[1].l:SetText("Buy for")
    f.lines[1].r:SetText(coins(cost))
    f.lines[2].l:SetText(v.qty > 1 and "Resell at (each)" or "Resell at")
    f.lines[2].r:SetText(coins(v.exit))
    f.lines[3].l:SetText("Profit after cut and deposit")
    f.lines[3].r:SetText((profit > 0 and "|cff1eff00" or "|cffff4040") .. coins(profit) .. "|r")

    local note = string.format("%d sold in the last day, usual price %s", v.sold or 0, AF.FormatMoney(v.ref))
    if v.thin then
        note = string.format("|cffff9a33Thin:|r buyers paid %s lately  -  %d sold in the last day", AF.FormatMoney(v.week), v.sold or 0)
    end
    if v.overBudget then note = "|cffff9a33Over your per-buy limit|r  -  " .. note end
    local hovered = Hovered()
    local text, on, skip = "Buy", false, "Skip"
    if P.notice then
        note, text = P.notice, "Buy"
    elseif pend then
        skip = "Cancel"
        if pend.state == "pricing" then
            text = "Getting a price..."
        elseif pend.state == "ready" then
            on = M.CanSend() and now >= (P.armAt or 0)
            text = "Confirm"
            note = cost > v.cost * 1.01 and "|cffff4040The price went up.|r Check it before you confirm."
                or "Click again to buy at this price."
        else
            text = "Buying..."
        end
    elseif GetMoney() < v.cost then
        text = "Not enough gold"
    elseif P.checking then
        text, note = "Checking...", "Making sure it is still there."
    elseif Active(M.pending) then
        text = "Finish the other purchase"
    else
        -- while the scan runs on behind it the button just looks ready; pointing at the window
        -- holds the scan, and then it has to be ready
        on = now >= (P.armAt or 0) and (not hovered or (M.CanSend() and not Stale(v)))
    end
    f.note:SetText(note)
    f.buy:SetText(text)
    f.buy:SetEnabled(on)
    f.skip:SetText(skip)
    f.skip:SetEnabled(not P.notice and not (pend and pend.state == "sent"))
end

local function Tick()
    if Hovered() then M.DropSweep() end -- you are going for the button: end a long sweep now
    if P.pend and P.pend.state == "ready" and P.quotedAt then
        if Hovered() then
            P.quotedAt = GetTime()
        elseif GetTime() - P.quotedAt > QUOTE_AGE and M.pending == P.pend then
            M.CancelPurchase() -- you walked away: don't hold the scan up
        end
    end
    P.Refresh()
    local v = P.deal
    if v and not P.pend and not P.notice and not P.checking and not Active(M.pending)
        and P.Holding() and GetTime() >= (P.retryAt or 0) and Stale(v) then
        CheckAgain(v)
        P.Refresh()
    end
end

local ticker
function P.OnOpen()
    if ticker then ticker:Cancel() end
    ticker = C_Timer.NewTicker(0.1, Tick)
end

function P.OnClose()
    if ticker then ticker:Cancel() ticker = nil end
    P.deal, P.itemID, P.shown, P.pend, P.plan, P.checking, P.notice, P.quotedAt = nil, nil, nil, nil, nil, nil, nil, nil
    P.skipped = {}
    if P.frame then P.frame:Hide() end
end
