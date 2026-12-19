local ADDON, AF = ...

-- Gathers everything the purchase assessment (AF.Assess in Analysis.lua) needs for
-- one item: TSM values, your scan history, listings, the deposit, and your capital
-- (gold on hand plus flip stock you still hold, at what you paid).

local GetInfo = (C_Item and C_Item.GetItemInfo) or GetItemInfo
local GetCount = (C_Item and C_Item.GetItemCount) or GetItemCount

-- Deposit for posting one unit at your default duration. Uses the game's own
-- calculation for stackable (commodity) items; otherwise an estimate from the
-- vendor price, which is what deposits are based on.
local DUR_MULT = { 1, 2, 4 }
function AF.EstimateDeposit(itemID)
    local dur = AF.settings.postDuration or 2
    local AH = C_AuctionHouse
    local maxStack = select(8, GetInfo(itemID))
    if AH and AH.CalculateCommodityDeposit and maxStack and maxStack > 1 then
        local ok, dep = pcall(AH.CalculateCommodityDeposit, itemID, dur, 1)
        if ok and type(dep) == "number" then return dep end
    end
    local vendor = select(11, GetInfo(itemID))
    if vendor and vendor > 0 then return vendor * 0.15 * (DUR_MULT[dur] or 2) end
    return 0
end

-- Your auctions are only visible while the auction house is open, so remember the
-- last known quantities per item (used to count stock you still hold).
function AF:OnOwnedSnapshot(list)
    local q = {}
    for _, a in ipairs(list or {}) do
        if a.itemID then q[a.itemID] = (q[a.itemID] or 0) + (a.qty or 1) end
    end
    self:RealmData().ownedQty = q
end

-- Gold tied up in flip stock: for every item you bought through the Flipper tab,
-- the units you still hold (bags, bank, your auctions) valued at your average cost.
function AF:Exposure()
    local realm = self:RealmData()
    local owned = realm.ownedQty or {}
    local total, per = 0, {}
    for itemID, c in pairs(realm.cost or {}) do
        if c.qty and c.qty > 0 and c.total then
            local held = (GetCount and GetCount(itemID, true) or 0) + (owned[itemID] or 0)
            local n = math.min(c.qty, held)
            if n > 0 then
                local v = n * c.total / c.qty
                per[itemID] = v
                total = total + v
            end
        end
    end
    return total, per
end

function AF:Capital()
    local total, per = self:Exposure()
    return { gold = GetMoney and GetMoney() or 0, exposure = total, per = per }
end

-- All inputs for one item. opts = { entries, lowest, capital, scan, buyAll }
function AF:ItemMetrics(itemID, kind, opts)
    opts = opts or {}
    local s = self.settings
    local realm = self:RealmData()
    local hist = realm.items[itemID]
    local scan = opts.scan
    local agg = scan and scan.agg and scan.agg[itemID]
    local tsm, ratio = AF.TSMValue, AF.TSMRatio

    local m = { kind = kind, itemID = itemID, buyAll = opts.buyAll, ignoreBudget = opts.ignoreBudget }
    m.tsmLoaded = (s.useTSM and TSM_API and TSM_API.GetCustomPriceValue) and true or false
    if kind == "market" and m.tsmLoaded then
        m.soldPerDay = ratio(s.tsmSoldSource, itemID)
        m.saleRate = ratio(s.tsmSaleSource, itemID)
        -- TSM's historical price is a 60-day average: only used when your data
        -- window reaches back that far (/flip set datadays).
        if (s.dataDays or 60) >= 60 then m.histAvg = tsm(s.tsmHistSource, itemID) end
        m.marketNow = tsm(s.tsmSource, itemID)
        m.saleAvg = tsm(s.tsmSaleAvgSource, itemID)
    end
    if kind == "vendor" then m.vendor = select(11, GetInfo(itemID)) end
    -- your own scans inside the data window
    local recent = AF.Recent(hist, "v", "ts", s.dataDays)
    if #recent >= 3 then m.hist = recent end

    -- supply signals for the score
    if agg then
        m.supply, m.supplyLive = agg.totalQty, true
        local cap, near = agg.min * 1.05, 0
        for i = 1, #agg.entries do
            if agg.entries[i].unit > cap then break end
            near = near + 1
        end
        m.floorCount = near
    elseif hist then
        if hist.qty then m.supply, m.supplyLive = hist.qty, false end
        m.floorCount = hist.near
    end
    local supply = AF.Recent(hist, "q", "qt", s.dataDays)
    if #supply >= 3 then
        m.supplyMedian = AF.Median(supply)
        m.supplyHist = supply
    end

    m.entries = opts.entries or (agg and agg.entries) or nil
    m.lowest = (m.entries and m.entries[1] and m.entries[1].unit) or opts.lowest
    m.deposit = (kind == "market") and AF.EstimateDeposit(itemID) or 0

    local cap = opts.capital or self:Capital()
    m.gold, m.exposure, m.heldCost = cap.gold, cap.exposure, cap.per[itemID] or 0
    return m
end

-- Assess + score one item. Returns assessment, score, metrics. A consistently
-- falling price (from the score) becomes a veto here.
function AF:JudgeMetrics(m)
    local a = AF.Assess(m, self.settings)
    m.roi = a.roi or 0
    m.unitProfit = a.unitProfit or 0
    m.ref = a.exit or m.lowest or 0
    local r = AF.ScorePick(m)
    if r.declining then
        table.insert(a.vetoes, 1, { code = "falling", text = "price consistently falling" })
        a.rejected = true
    end
    -- rank: profit per day of capital tied up, weighted by the quality score
    a.rank = a.rejected and -1 or (a.profitPerDay or 0) * (0.5 + r.score / 200)
    return a, r, m
end

function AF:Judge(itemID, kind, opts)
    return self:JudgeMetrics(self:ItemMetrics(itemID, kind, opts))
end

-- Short labels for the "hidden" counts.
AF.VETO_LABEL = {
    falling = "falling", slow = "too slow", pump = "price pumped", nosales = "no sales data",
    margin = "no safe price", budget = "over gold limits", glut = "cheap stock glut",
    small = "too small", noprice = "no price", downside = "downside risk",
}
