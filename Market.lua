local ADDON, AF = ...

-- Live auction house operations: searching listings, buying, posting,
-- cancelling and watching your own auctions for undercuts.
--
-- Blizzard requires a real mouse click or key press for every purchase, post
-- and cancel. Every function that spends or posts something (BeginPurchase,
-- ConfirmPurchase, Post, Cancel) must therefore be called directly from a
-- button's OnClick. Nothing here buys or posts on its own.

local M = {}
AF.Market = M

local AH = C_AuctionHouse
local GetItemInfo = (C_Item and C_Item.GetItemInfo) or GetItemInfo

-- Forever's auction lengths (TSM's Forever constants): 2, 8 and 24 hours.
M.DURATIONS = { { id = 1, label = "2h" }, { id = 2, label = "8h" }, { id = 3, label = "24h" } }

-- Time left on a listing. Stackable (commodity) results give exact seconds; other
-- items only a band: 0 = under 30m, 1 = 30m-2h, 2 = 2-12h, 3 = over 12h.
local BAND_TEXT = { [0] = "<30m", [1] = "30m-2h", [2] = "2-12h", [3] = "12h+" }
local BAND_MAX = { [0] = 1800, [1] = 7200, [2] = 43200, [3] = 86400 }
function M.TimeLeftText(row)
    local sec = row and row.timeLeft
    if sec then
        if sec < 3600 then return math.max(1, math.floor(sec / 60)) .. "m" end
        return math.floor(sec / 3600) .. "h"
    end
    return row and row.timeBand and BAND_TEXT[row.timeBand] or "?"
end
-- Upper bound on seconds left (for "ends within" counts).
function M.TimeLeftMax(row)
    if row.timeLeft then return row.timeLeft end
    return row.timeBand and BAND_MAX[row.timeBand] or nil
end

-- Price helpers ---------------------------------------------------------------

function M.RoundPrice(price)
    if AH.SupportsCopperValues and not AH.SupportsCopperValues() then
        return math.max(100, math.floor(price / 100) * 100)
    end
    return math.max(1, math.floor(price))
end

-- One step under the lowest other listing. The step is the configured undercut
-- but never more than 1% of the price, so cheap items aren't given away.
function M.UndercutPrice(lowest)
    local step = math.max(1, math.min(AF.settings.undercut or 100, math.floor(lowest * 0.01)))
    return M.RoundPrice(lowest - step)
end

local function RoundUp(price)
    if AH.SupportsCopperValues and not AH.SupportsCopperValues() then
        return math.max(100, math.ceil(price / 100) * 100)
    end
    return math.max(1, math.ceil(price))
end

-- Suggested listing price for something you're selling. Protects your gold first:
--   floor   = never below what you paid (break-even after the AH cut, if you bought it
--             through the Flipper tab), nor below what a vendor would give you.
--   compete = one undercut under the cheapest OTHER listing, capped at 1.5x the market
--             value so you don't chase an overpriced listing up.
--   hold    = if undercutting would mean going under your floor, the price stays at the
--             floor and you're told to wait: the cheaper listings have to sell first.
--   alone   = no other sellers: the market value (TSM, else your scans), else the floor.
-- Returns { price, floor, market, lowest, hold, why, soldPerDay }
function M.SuggestSellPrice(itemID, lowestOther)
    local s = AF.settings
    local cut = s.cut or 0.05
    local market = AF.TSMMarket(itemID)
    if not market then
        local hist = AF:RealmData().items[itemID]
        market = hist and AF.HistoryValue(hist) or nil
    end
    local vendor = select(11, GetItemInfo(itemID)) or 0
    local be = M.BreakEven(itemID)
    local floor = math.max(be or 0, vendor > 0 and vendor / (1 - cut) or 0)
    local r = { market = market, lowest = lowestOther, floor = floor > 0 and RoundUp(floor) or nil, breakEven = be }
    r.soldPerDay = AF.TSMRatio and AF.TSMRatio(s.tsmSoldSource, itemID) or nil

    if lowestOther then
        local p = M.UndercutPrice(lowestOther)
        r.why = "undercuts the cheapest other listing"
        if market and p > market * 1.5 then
            p = M.RoundPrice(market * 1.5)
            r.why = "other sellers are far above market value: capped at 1.5x market"
        end
        if r.floor and p < r.floor then
            r.price, r.hold = r.floor, true
            r.why = be and "cheaper listings are below what you paid: hold, or list at your break-even and wait"
                or "cheaper listings are below the vendor price: sell to a vendor instead"
        else
            r.price = p
        end
    elseif market then
        r.price = math.max(M.RoundPrice(market), r.floor or 0)
        r.why = "no other sellers: listed at market value"
    elseif r.floor then
        r.price = r.floor
        r.why = "no other sellers and no market data: listed at your floor"
    end
    return r
end

-- Lowest unit price break-even for something we know the cost of (after the AH cut).
function M.BreakEven(itemID)
    local c = AF:RealmData().cost[itemID]
    if not c or c.qty <= 0 then return nil end
    return (c.total / c.qty) / (1 - (AF.settings.cut or 0.05))
end

function M.RecordPurchase(itemID, qty, total)
    local cost = AF:RealmData().cost
    local c = cost[itemID]
    if not c then
        c = { qty = 0, total = 0 }
        cost[itemID] = c
    end
    c.qty = c.qty + qty
    c.total = c.total + total
end

-- Searching ---------------------------------------------------------------------
-- Searches run one at a time through a queue (the server throttles queries).

local SORTS
local function Sorts()
    if not SORTS then
        SORTS = { { sortOrder = Enum.AuctionHouseSortOrder.Price, reverseSort = false } }
    end
    return SORTS
end

local queue, current = {}, nil

local function ReadCommodity(itemID)
    local rows = {}
    for i = 1, AH.GetNumCommoditySearchResults(itemID) do
        local r = AH.GetCommoditySearchResultInfo(itemID, i)
        if r and r.unitPrice then
            rows[#rows + 1] = {
                price = r.unitPrice, qty = r.quantity or 1, mine = r.containsOwnerItem and true or false,
                auctionID = r.auctionID, timeLeft = r.timeLeftSeconds,
            }
        end
    end
    table.sort(rows, function(a, b) return a.price < b.price end)
    return { itemID = itemID, commodity = true, rows = rows }
end

local function ReadItem(itemKey)
    local rows = {}
    for i = 1, AH.GetNumItemSearchResults(itemKey) do
        local r = AH.GetItemSearchResultInfo(itemKey, i)
        if r and r.buyoutAmount and r.buyoutAmount > 0 then
            rows[#rows + 1] = {
                price = r.buyoutAmount, qty = r.quantity or 1, mine = r.containsOwnerItem and true or false,
                auctionID = r.auctionID, timeLeft = r.timeLeftSeconds, timeBand = r.timeLeft, link = r.itemLink,
            }
        end
    end
    table.sort(rows, function(a, b) return a.price < b.price end)
    return { itemID = itemKey.itemID, itemKey = itemKey, commodity = false, rows = rows }
end

local pump
local function finish(result)
    local job = current
    current = nil
    if job then
        local ok, err = pcall(job.cb, result)
        if not ok then AF:Print("search callback error: " .. tostring(err)) end
    end
    C_Timer.After(0.6, pump)
end

pump = function()
    if current or #queue == 0 or not AF.ahOpen then return end
    if AH.IsThrottledMessageSystemReady and not AH.IsThrottledMessageSystemReady() then
        C_Timer.After(0.5, pump)
        return
    end
    current = table.remove(queue, 1)
    local job = current
    AH.SendSearchQuery(job.key, Sorts(), true)
    C_Timer.After(8, function()
        if current == job then finish(nil) end -- no answer: give up on this one
    end)
end

-- target: an itemID, or an itemKey table (use the latter for gear).
-- callback(result) gets { itemID, commodity, rows = {price, qty, mine, auctionID} } or nil on failure.
function M.Search(target, callback)
    local key = type(target) == "table" and target or AH.MakeItemKey(target)
    queue[#queue + 1] = { key = key, cb = callback }
    pump()
end

AF:RegisterEvent("COMMODITY_SEARCH_RESULTS_UPDATED", function(_, itemID)
    if current and current.key.itemID == itemID then finish(ReadCommodity(itemID)) end
end)

AF:RegisterEvent("ITEM_SEARCH_RESULTS_UPDATED", function(_, itemKey)
    if current and itemKey and current.key.itemID == itemKey.itemID then finish(ReadItem(itemKey)) end
end)

function M.LowestOther(rows)
    for _, r in ipairs(rows or {}) do
        if not r.mine then return r.price end
    end
end

-- Cost of buying `qty` units walking up the listings (ignoring your own).
function M.Estimate(rows, qty)
    local need, cost, got = qty, 0, 0
    for _, r in ipairs(rows or {}) do
        if not r.mine and need > 0 then
            local take = math.min(r.qty, need)
            cost = cost + take * r.price
            got = got + take
            need = need - take
        end
    end
    return cost, got
end

-- Buying --------------------------------------------------------------------------
-- State machine in M.pending: pricing -> ready -> sent -> done | failed

M.pending = nil

local function purchaseChanged()
    if AF.OnPurchaseState then AF:OnPurchaseState() end
end

-- Call from a click. For commodities this asks the server for a firm price;
-- for single items `row` is the listing to buy.
function M.BeginPurchase(result, qty, row)
    if M.pending and M.pending.state ~= "done" and M.pending.state ~= "failed" then
        AF:Print("Finish or cancel the current purchase first.")
        return
    end
    if result.commodity then
        AH.StartCommoditiesPurchase(result.itemID, qty)
        M.pending = { commodity = true, itemID = result.itemID, qty = qty, state = "pricing" }
    else
        if not row then return end
        M.pending = {
            commodity = false, itemID = result.itemID, qty = row.qty, auctionID = row.auctionID,
            unit = row.price / math.max(1, row.qty), total = row.price, price = row.price, state = "ready",
        }
    end
    purchaseChanged()
end

-- Call from a click on the Confirm button.
function M.ConfirmPurchase()
    local p = M.pending
    if not p or p.state ~= "ready" then return end
    if p.commodity then
        AH.ConfirmCommoditiesPurchase(p.itemID, p.qty)
    else
        AH.PlaceBid(p.auctionID, p.price)
    end
    p.state = "sent"
    purchaseChanged()
end

function M.CancelPurchase()
    local p = M.pending
    if p and p.commodity and p.state ~= "sent" and p.state ~= "done" and AH.CancelCommoditiesPurchase then
        AH.CancelCommoditiesPurchase()
    end
    M.pending = nil
    purchaseChanged()
end

local function purchaseDone(success)
    local p = M.pending
    if not p or p.state ~= "sent" then return end
    if success then
        p.state = "done"
        M.RecordPurchase(p.itemID, p.qty, p.total or 0)
        AF:Print(string.format("Bought %dx %s for %s.", p.qty,
            select(2, GetItemInfo(p.itemID)) or ("item " .. p.itemID), AF.FormatMoney(p.total or 0)))
    else
        p.state = "failed"
        AF:Print("Purchase failed.")
    end
    purchaseChanged()
end

AF:RegisterEvent("COMMODITY_PRICE_UPDATED", function(_, unitPrice, totalPrice)
    local p = M.pending
    if p and p.commodity and p.state == "pricing" then
        p.unit, p.total, p.state = unitPrice, totalPrice, "ready"
        purchaseChanged()
    end
end)

AF:RegisterEvent("COMMODITY_PRICE_UNAVAILABLE", function()
    local p = M.pending
    if p and p.state == "pricing" then
        p.state = "failed"
        AF:Print("That quantity isn't available any more.")
        purchaseChanged()
    end
end)

AF:RegisterEvent("COMMODITY_PURCHASE_SUCCEEDED", function() purchaseDone(true) end)
AF:RegisterEvent("COMMODITY_PURCHASE_FAILED", function() purchaseDone(false) end)
AF:RegisterEvent("AUCTION_HOUSE_PURCHASE_COMPLETED", function()
    local p = M.pending
    if p and not p.commodity then purchaseDone(true) end
end)

-- Selling ---------------------------------------------------------------------------

local function StackSize(itemID)
    return select(8, (C_Item and C_Item.GetItemInfo or GetItemInfo)(itemID)) or 1
end

-- Everything in your bags the auction house will accept, one entry per item
-- (stackable items are totalled across stacks).
function M.BagItems()
    local list, byKey = {}, {}
    local lastBag = NUM_TOTAL_EQUIPPED_BAG_SLOTS or ((NUM_BAG_SLOTS or 4) + 1)
    for bag = 0, lastBag do
        for slot = 1, C_Container.GetContainerNumSlots(bag) do
            local info = C_Container.GetContainerItemInfo(bag, slot)
            if info and info.itemID then
                local loc = ItemLocation:CreateFromBagAndSlot(bag, slot)
                local ok, valid = pcall(AH.IsSellItemValid, loc, false)
                if ok and valid then
                    local stackable = StackSize(info.itemID) > 1
                    local key = stackable and info.itemID or (bag .. ":" .. slot)
                    local e = byKey[key]
                    if not e then
                        e = { itemID = info.itemID, count = 0, loc = loc, link = info.hyperlink,
                              quality = info.quality, stackable = stackable }
                        local okS, status = pcall(AH.GetItemCommodityStatus, loc)
                        e.commodity = okS and Enum.ItemCommodityStatus
                            and status == Enum.ItemCommodityStatus.Commodity or false
                        byKey[key] = e
                        list[#list + 1] = e
                    end
                    e.count = e.count + (info.stackCount or 1)
                end
            end
        end
    end
    table.sort(list, function(a, b)
        local ma = AF.TSMMarket and AF.TSMMarket(a.itemID) or 0
        local mb = AF.TSMMarket and AF.TSMMarket(b.itemID) or 0
        return ma * a.count > mb * b.count
    end)
    return list
end

function M.Deposit(entry, duration, qty)
    local ok, dep
    if entry.commodity then
        ok, dep = pcall(AH.CalculateCommodityDeposit, entry.itemID, duration, qty)
    else
        ok, dep = pcall(AH.CalculateItemDeposit, entry.loc, duration, qty)
    end
    return ok and dep or nil
end

-- Call from a click.
function M.Post(entry, qty, unitPrice, duration)
    unitPrice = M.RoundPrice(unitPrice)
    if entry.commodity then
        AH.PostCommodity(entry.loc, duration, qty, unitPrice)
    else
        AH.PostItem(entry.loc, duration, qty, nil, unitPrice * qty)
    end
end

-- Your auctions + undercut watching ------------------------------------------------

M.owned = {}
M.undercut = {} -- [itemID] = { mine = unit, other = unit, notified = unit }
M.undercutCount = 0

function M.RefreshOwned()
    if AF.ahOpen and AH.QueryOwnedAuctions then AH.QueryOwnedAuctions({}) end
end

local function ReadOwned()
    local list = {}
    local activeStatus = Enum.AuctionStatus and Enum.AuctionStatus.Active or 0
    for i = 1, AH.GetNumOwnedAuctions() do
        local a = AH.GetOwnedAuctionInfo(i)
        if a and a.itemKey and (a.status == nil or a.status == activeStatus) then
            list[#list + 1] = {
                auctionID = a.auctionID, itemID = a.itemKey.itemID, link = a.itemLink,
                qty = a.quantity or 1, buyout = a.buyoutAmount or 0, timeLeft = a.timeLeftSeconds,
                itemKey = a.itemKey,
            }
        end
    end
    return list
end

local checkQueued = false
AF:RegisterEvent("OWNED_AUCTIONS_UPDATED", function()
    M.owned = ReadOwned()
    if AF.OnOwnedSnapshot then AF:OnOwnedSnapshot(M.owned) end
    if AF.OnOwnedUpdated then AF:OnOwnedUpdated() end
    -- Only search in the background right after opening, or while our tab is on
    -- screen, so our searches never fight with what you browse in the normal tabs.
    local allowed = M.initialCheck or (AF.tabPanel and AF.tabPanel:IsShown())
    if AF.settings.undercutCheck and allowed and not checkQueued then
        M.initialCheck = false
        checkQueued = true
        C_Timer.After(1, function()
            checkQueued = false
            M.CheckUndercuts(false)
        end)
    end
end)

AF:RegisterEvent("AUCTION_CANCELED", function() M.RefreshOwned() end)
AF:RegisterEvent("AUCTION_HOUSE_AUCTION_CREATED", function()
    M.RefreshOwned()
    if AF.OnBagsChanged then AF:OnBagsChanged() end
end)

local function UpdateBadge()
    local n = 0
    for _, u in pairs(M.undercut) do
        if u.other and u.mine and u.other < u.mine then n = n + 1 end
    end
    M.undercutCount = n
    if AF.OnUndercutBadge then AF:OnUndercutBadge(n) end
end

-- Checks each distinct item you have listed against the live lowest price.
-- Needs the auction house open; runs through the throttled search queue.
function M.CheckUndercuts(manual)
    if not AF.ahOpen then
        if manual then AF:Print("Open the auction house first.") end
        return
    end
    if #M.owned == 0 then
        if manual then
            M.RefreshOwned()
            AF:Print("Loading your auctions, then checking...")
        end
        return
    end

    local mineByItem, order = {}, {}
    for _, a in ipairs(M.owned) do
        local e = mineByItem[a.itemID]
        if not e then
            e = { itemKey = a.itemKey, auctions = {} }
            mineByItem[a.itemID] = e
            order[#order + 1] = a.itemID
        end
        e.auctions[#e.auctions + 1] = a
    end

    for i = 1, math.min(#order, 25) do
        local itemID = order[i]
        local e = mineByItem[itemID]
        M.Search(e.itemKey, function(res)
            if not res then return end
            -- my lowest unit price for this item
            local mine
            for _, a in ipairs(e.auctions) do
                local unit = res.commodity and a.buyout or (a.buyout / math.max(1, a.qty))
                if not mine or unit < mine then mine = unit end
            end
            local other = M.LowestOther(res.rows)
            local u = M.undercut[itemID] or {}
            u.mine, u.other, u.commodity = mine, other, res.commodity
            M.undercut[itemID] = u
            if mine and other and other < mine then
                if u.notified ~= other then
                    u.notified = other
                    AF:NotifyUndercut(itemID, mine, other)
                end
            else
                u.notified = nil
            end
            UpdateBadge()
            if AF.OnOwnedUpdated then AF:OnOwnedUpdated() end
        end)
    end
end

function AF:NotifyUndercut(itemID, mine, other)
    local _, link = GetItemInfo(itemID)
    local sug = M.SuggestSellPrice(itemID, other)
    local advice = sug.hold and ("hold: that's below your break-even " .. AF.FormatMoney(sug.floor))
        or ("suggested " .. AF.FormatMoney(sug.price))
    self:Print(string.format("|cffff4040Undercut!|r %s  yours %s  now lowest %s  (%s)",
        link or ("item " .. itemID), AF.FormatMoney(mine), AF.FormatMoney(other), advice))
    local sound = SOUNDKIT and (SOUNDKIT.RAID_WARNING or SOUNDKIT.UI_AUTO_QUEST_COMPLETE)
    if sound then PlaySound(sound) end
end

function M.Cancel(auctionID)
    AH.CancelAuction(auctionID)
end

-- Lifecycle ----------------------------------------------------------------------------

local ticker
function M.OnOpen()
    wipe(queue)
    current = nil
    M.owned = {}
    M.initialCheck = true
    M.RefreshOwned() -- one check right after the auction house opens
    if ticker then ticker:Cancel() end
    ticker = C_Timer.NewTicker(AF.settings.undercutInterval or 60, function()
        -- Only in the background while our tab is the one on screen, so our
        -- searches never fight with what you're browsing in the normal tabs.
        if AF.ahOpen and AF.settings.undercutCheck and AF.tabPanel and AF.tabPanel:IsShown() then
            M.RefreshOwned()
        end
    end)
end

function M.OnClose()
    if ticker then ticker:Cancel() ticker = nil end
    wipe(queue)
    current = nil
    M.pending = nil
end
