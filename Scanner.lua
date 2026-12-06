local ADDON, AF = ...

local PET_CAGE_ID = 82800
local BATCH = 1500 -- listings processed per frame so the game never hangs

local GetInfo = (C_Item and C_Item.GetItemInfo) or GetItemInfo
local GetInstant = (C_Item and C_Item.GetItemInfoInstant) or GetItemInfoInstant
local RequestLoad = C_Item and C_Item.RequestLoadItemDataByID

AF.deals = {}

local function VendorPrice(itemID)
    local sell = select(11, GetInfo(itemID))
    if sell == nil then
        if RequestLoad then RequestLoad(itemID) end
        return nil, true -- not cached yet
    end
    return sell, false
end

local function IsGear(itemID)
    local classID = select(6, GetInstant(itemID))
    return classID == 2 or classID == 4 -- weapon / armor
end

-- Starting a scan ---------------------------------------------------------

function AF:StartScan()
    if not self.ahOpen then
        self:Print("Open the auction house first.")
        return
    end
    if not (C_AuctionHouse and C_AuctionHouse.ReplicateItems) then
        self:Print("This client has no full-scan API (C_AuctionHouse.ReplicateItems).")
        return
    end
    if self.scanning then
        self:Print("A scan is already running.")
        return
    end
    self.scanning = true
    self.scanStarted = GetTime()
    self:SetStatus("Requesting auction data...")
    -- The server rate-limits full scans (roughly one every 15 minutes).
    C_AuctionHouse.ReplicateItems()
end

AF:RegisterEvent("REPLICATE_ITEM_LIST_UPDATE", function(self)
    if not self.scanning then return end
    self:ProcessReplicate()
end)

-- Reading the listings -----------------------------------------------------

function AF:ProcessReplicate()
    local total = C_AuctionHouse.GetNumReplicateItems()
    if not total or total == 0 then
        self.scanning = false
        self:SetStatus("Scan returned no listings (still on cooldown?). Try again in a few minutes.")
        return
    end

    local byItem = {}
    local index = 0

    local function step()
        if not self.scanning then return end
        local last = math.min(index + BATCH, total)
        for i = index + 1, last do
            local _, _, count, _, _, _, _, _, _, buyout, _, _, _, _, _, saleStatus, itemID =
                C_AuctionHouse.GetReplicateItemInfo(i)
            if itemID and itemID ~= PET_CAGE_ID and buyout and buyout > 0
                and count and count > 0 and saleStatus ~= 1 then
                local list = byItem[itemID]
                if not list then
                    list = {}
                    byItem[itemID] = list
                end
                list[#list + 1] = { unit = buyout / count, qty = count }
            end
        end
        index = last
        self:SetStatus(string.format("Reading listings... %d / %d", index, total))
        if index < total then
            C_Timer.After(0, step)
        else
            self:FinishScan(byItem, total)
        end
    end
    step()
end

function AF:FinishScan(byItem, totalListings)
    local realm = self:RealmData()
    local now = time()
    local itemsAgg = {}
    local count = 0

    for itemID, entries in pairs(byItem) do
        local sum = AF.Summarize(entries)
        if sum then
            sum.entries = entries
            -- Capture history BEFORE adding this scan so deals compare the
            -- current price against what the market looked like previously.
            local mv, samples = AF.HistoryValue(realm.items[itemID])
            sum.mv, sum.samples = mv, samples
            itemsAgg[itemID] = sum
            count = count + 1
        end
    end

    -- Record history.
    for itemID, sum in pairs(itemsAgg) do
        local hist = realm.items[itemID]
        if not hist then
            hist = {}
            realm.items[itemID] = hist
        end
        AF.PushHistory(hist, sum.market, now, self.settings.historySize)
        hist.min = sum.min
        hist.qty = sum.totalQty
        -- Supply per scan (short ring, keeps the saved file small) so Picks can tell
        -- when an item is more crowded than usual.
        hist.q = hist.q or {}
        hist.q[#hist.q + 1] = sum.totalQty
        while #hist.q > 7 do table.remove(hist.q, 1) end
        -- Listings within 5% of the lowest price: a crowd there means undercut wars.
        local near, cap = 0, sum.min * 1.05
        for i = 1, #sum.entries do
            if sum.entries[i].unit > cap then break end
            near = near + 1
        end
        hist.near = near
    end

    -- Forget items not seen for 60 days.
    local cutoff = now - 60 * 86400
    for itemID, hist in pairs(realm.items) do
        if (hist.t or 0) < cutoff then realm.items[itemID] = nil end
    end

    realm.lastScan = now
    self.lastScan = { agg = itemsAgg, time = now, listings = totalListings }
    self.scanning = false
    self:Reanalyze()
    self:Print(string.format("Scan done: %d listings, %d items, %d flip candidates.",
        totalListings, count, #self.deals))
end

-- TradeSkillMaster bridge ----------------------------------------------------
-- Uses TSM's public addon API, so it works with whatever data the TSM desktop
-- app has put into the game (AuctionDB values for your realm/region).

local function TSMValue(source, itemID)
    if not (TSM_API and TSM_API.GetCustomPriceValue) or not source or source == "" then
        return nil
    end
    local ok, value = pcall(TSM_API.GetCustomPriceValue, source, "i:" .. itemID)
    if ok and type(value) == "number" and value > 0 then return value end
    return nil
end

AF.TSMValue = TSMValue

-- TSM returns values rounded to whole numbers (they're meant to be copper), so a
-- sale rate of 0.18 or 0.4 sold per day comes back as 0. TSM's own tooltip asks for
-- "value * 1000" and divides; we do the same.
local function TSMRatio(source, itemID)
    if not source or source == "" then return nil end
    local v = TSMValue("(" .. source .. ") * 1000", itemID)
    return v and v / 1000 or nil
end
AF.TSMRatio = TSMRatio

function AF.TSMMarket(itemID)
    return TSMValue(AF.settings.tsmSource, itemID)
end

function AF:CheckTSM()
    if not (TSM_API and TSM_API.GetCustomPriceValue) then
        self:Print("TradeSkillMaster addon not found. Install/enable TradeSkillMaster for Forever.")
        return
    end
    self:Print("TradeSkillMaster found.")
    for _, key in ipairs({ self.settings.tsmSource, self.settings.tsmMinSource,
        self.settings.tsmSaleSource, self.settings.tsmSoldSource, self.settings.tsmHistSource,
        self.settings.tsmRecentSource, self.settings.tsmSaleAvgSource }) do
        local ok, valid, err = pcall(TSM_API.IsCustomPriceValid, key)
        print(string.format("  %s: %s", key, (ok and valid) and "valid" or ("NOT valid " .. tostring(err or valid))))
    end
    -- Sample lookup on a common item (Linen Cloth, 2589) to prove data is present.
    local v = TSMValue(self.settings.tsmSource, 2589)
    print("  sample " .. self.settings.tsmSource .. " for item 2589: " ..
        (v and AF.FormatMoney(v) or "no data (is the TSM desktop app running and synced?)"))
    local keys = {}
    pcall(TSM_API.GetPriceSourceKeys, keys)
    local db = {}
    for _, k in ipairs(keys) do
        if k:find("^DB") then db[#db + 1] = k end
    end
    table.sort(db)
    print("  price sources: " .. table.concat(db, ", "))
end

-- Item quality / rarity filter -------------------------------------------------

local qualityCache = {}
local function ItemQuality(itemID)
    local q = qualityCache[itemID]
    if q ~= nil then return q end
    if C_Item and C_Item.GetItemQualityByID then
        q = C_Item.GetItemQualityByID(itemID)
    end
    if q == nil then q = select(3, GetInfo(itemID)) end
    if q ~= nil then qualityCache[itemID] = q end -- don't cache "unknown"
    return q
end
AF.ItemQuality = ItemQuality

-- Rarity checkboxes cover 0 (poor) .. 5 (legendary); 6+ count as 5.
local function PassesRarity(s, itemID)
    local r = s.rarity
    if not r then return true end
    local q = ItemQuality(itemID)
    if q == nil then return true end -- unknown yet: don't hide it
    if q > 5 then q = 5 end
    return r[q] ~= false
end
AF.PassesRarity = PassesRarity
AF.IsGear = IsGear

-- Quick mode: deals from TSM's snapshot, no auction house scan ----------------
-- TSM's desktop app already holds the lowest price (DBMinBuyout) and market
-- value (DBMarket) for every item on your auction house. We sweep item IDs
-- through the TSM API once (a few seconds, spread over frames) and remember
-- every item priced below market. Deals are then computed from that snapshot,
-- so changing the price/rarity filters is instant (no new sweep). The snapshot
-- is only as fresh as the desktop app's last sync, so click a row to check the
-- live listing.

function AF:QuickScan(force)
    if self.quickRunning then return end
    if not (TSM_API and TSM_API.GetCustomPriceValue) then
        if force then
            self:Print("TradeSkillMaster isn't loaded, so there's no snapshot to use. Press Scan AH instead.")
        end
        return
    end

    local s = self.settings
    self.quickRunning = true
    local id, maxId = 0, s.tsmMaxItemID or 330000
    local found, snap = 0, {}

    local function step()
        local started = debugprofilestop()
        while id < maxId do
            id = id + 1
            local lowest = TSMValue(s.tsmMinSource, id)
            if lowest then
                found = found + 1
                local market = TSMValue(s.tsmSource, id)
                if market and market > lowest then
                    snap[#snap + 1] = { id = id, lowest = lowest, market = market }
                end
            end
            -- keep the game responsive: yield after ~8ms of work
            if id % 50 == 0 and debugprofilestop() - started > 8 then break end
        end

        if id < maxId then
            self:SetStatus(string.format("Reading TSM data... %d%%", id / maxId * 100))
            C_Timer.After(0, step)
            return
        end

        self.quickSnapshot = snap
        self.quickTime = time()
        self.quickRunning = false
        self:Reanalyze()
        if found == 0 then
            self:Print("TSM returned no prices. Is the TSM desktop app running and synced? Try /flip tsm.")
        else
            self:Print(string.format("TSM snapshot: %d items priced, %d flip candidates.", found, #self.deals))
        end
    end
    step()
end

-- Runs the quick pass automatically the first time the window or AH opens.
function AF:MaybeAutoQuick()
    if not self.lastScan and not self.quickSnapshot and not self.quickRunning and self.settings.useTSM then
        self:QuickScan(false)
    end
end

-- Turning scan/snapshot data into deals --------------------------------------
-- Re-runnable at any time: filters (max price, rarity, ROI...) are read from
-- settings each time.

function AF:Reanalyze()
    local scan = self.lastScan
    local snap = (not scan) and self.quickSnapshot or nil
    local deals = {}
    local pending = false
    local s = self.settings

    if scan then
        for itemID, agg in pairs(scan.agg) do
            local skip = (not s.includeGear) and IsGear(itemID)
            if not skip then
                local vendor, loading
                if s.vendorFlips then
                    vendor, loading = VendorPrice(itemID)
                    if loading then pending = true end
                end
                local tsm
                if s.useTSM and s.marketFlips then
                    if agg.tsm == nil then
                        agg.tsm = TSMValue(s.tsmSource, itemID) or false
                    end
                    tsm = agg.tsm or nil
                end
                local deal = AF.Evaluate(agg, {
                    mv = agg.mv,
                    samples = agg.samples or 0,
                    vendor = vendor,
                    tsm = tsm,
                    saleRateFn = s.useTSM and function()
                        return TSMRatio(s.tsmSaleSource, itemID)
                    end or nil,
                }, s)
                if deal and PassesRarity(s, itemID) then
                    deal.itemID = itemID
                    deals[#deals + 1] = deal
                end
            end
        end
    elseif snap then
        local s2 = setmetatable({
            minProfit = 0, minSamples = 0, vendorFlips = false, marketFlips = true,
        }, { __index = s })
        local maxPrice = s.maxPrice or 0
        for i = 1, #snap do
            local e = snap[i]
            -- cheap pre-check so we only build tables for plausible deals
            if e.lowest * (1 + s.minROI) <= e.market * (1 - s.cut)
                and (maxPrice <= 0 or e.lowest <= maxPrice) then
                local deal = AF.Evaluate(
                    { entries = { { unit = e.lowest, qty = 1 } }, min = e.lowest, totalQty = 1 },
                    { tsm = e.market, samples = 0, saleRateFn = function()
                        return TSMRatio(s.tsmSaleSource, e.id)
                    end },
                    s2)
                if deal and (s.includeGear or not IsGear(e.id)) and PassesRarity(s, e.id) then
                    deal.itemID = e.id
                    deal.snapshot = true
                    deals[#deals + 1] = deal
                end
            end
        end
    end

    table.sort(deals, function(a, b) return a.profit > b.profit end)
    -- Picks scores every candidate, not just the ones shown, so keep the full list.
    self.allDeals = deals
    self.dealsStamp = (self.dealsStamp or 0) + 1
    if snap then
        local top = {}
        for i = 1, math.min(#deals, 300) do top[i] = deals[i] end
        deals = top
    end

    self.deals = deals
    self.pendingItemInfo = pending
    if snap then
        self:SetStatus(string.format(
            "%d candidates from TSM's snapshot (as of your desktop app's last sync). Click a row to check it live, or Scan AH.",
            #deals))
    elseif scan then
        local msg = string.format("%d deals from last scan (%s ago)",
            #deals, SecondsToTime and SecondsToTime(time() - scan.time) or "?")
        if pending then msg = msg .. " - loading item data for vendor prices..." end
        self:SetStatus(msg)
    else
        self:SetStatus("No data yet. Open the auction house and press Scan AH.")
    end
    if self.RefreshUI then self:RefreshUI() end
end

-- Vendor prices and item names arrive asynchronously; refresh once they do.
local reanalyzeQueued, refreshQueued = false, false
AF:RegisterEvent("GET_ITEM_INFO_RECEIVED", function(self)
    if self.pendingItemInfo and not reanalyzeQueued then
        reanalyzeQueued = true
        C_Timer.After(1.5, function()
            reanalyzeQueued = false
            if AF.pendingItemInfo then AF:Reanalyze() end
        end)
    end
    if not refreshQueued then
        refreshQueued = true
        C_Timer.After(0.5, function()
            refreshQueued = false
            if AF.RefreshUI then AF:RefreshUI() end
        end)
    end
end)
