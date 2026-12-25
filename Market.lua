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

-- Forever's auction lengths: 2, 8 and 24 hours.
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

-- Suggested listing price for something you're selling. It is read off the listings,
-- not off an average:
--   normal  = one undercut under the cheapest OTHER listing.
--   cheap listings below the usual price (a few, with the old price still standing behind
--             them) = list just under the OLD price and let the cheap ones sell first.
--   dropped = many listings under the usual price: the price has moved, so undercut the
--             cheapest one.
--   floor   = never below what you paid (cost plus deposits already lost, after the AH
--             cut), nor below what a vendor gives you. If the market is under your floor
--             you are told to hold.
--   alone   = no other sellers: the usual price from the price file.
-- entries (optional): other sellers' listings, cheapest first ({ unit, qty }).
-- Returns { price, floor, market, lowest, hold, why, soldPerDay, wait }
function M.SuggestSellPrice(itemID, lowestOther, entries)
    local s = AF.settings
    local cut = s.cut or 0.05
    local d = AF.Ref.Get(itemID)
    local ref = d and d.ref or nil
    local vendor = select(11, GetItemInfo(itemID)) or 0
    local be = M.BreakEven(itemID)
    local floor = math.max(be or 0, vendor > 0 and vendor / (1 - cut) or 0)
    local r = { market = ref, lowest = lowestOther, floor = floor > 0 and RoundUp(floor) or nil, breakEven = be,
                soldPerDay = d and d.sold or nil, paid = d and d.paid or nil }
    if entries and #entries > 0 and not lowestOther then lowestOther = entries[1].unit end

    local target, why
    if entries and #entries > 0 and ref and d.stable then
        local under, _, _, nextEntry, limit = AF.Ref.UnderLine(d, entries)
        local nextUnit = nextEntry and nextEntry.unit
        if under == 0 then
            target, why = M.UndercutPrice(entries[1].unit), "just under the cheapest other listing"
        elseif nextUnit and under <= limit then
            target = M.UndercutPrice(nextUnit)
            why = string.format("%d cheaper %s under the usual price: list just under the old price and let %s sell first",
                under, d.single and (under == 1 and "listing sits" or "listings sit") or (under == 1 and "unit sits" or "units sit"),
                under == 1 and "it" or "them")
            r.wait = under
        else
            target, why = M.UndercutPrice(entries[1].unit), "the price has dropped: just under the cheapest listing"
        end
    elseif lowestOther then
        target, why = M.UndercutPrice(lowestOther), "just under the cheapest other listing"
    elseif ref then
        target, why = M.RoundPrice(ref), "no other sellers: the usual price"
    end
    local cap = 1 + (s.resetMax or 0.30)
    if target and ref and target > ref * cap then
        target = M.RoundPrice(ref * cap)
        why = string.format("other sellers are far above the usual price: capped at %d%% over it", (cap - 1) * 100 + 0.5)
    end

    if target then
        if r.floor and target < r.floor then
            r.price, r.hold = r.floor, true
            r.why = be and "the market is below what you paid: hold, or list at your break-even and wait"
                or "cheaper listings are below the vendor price: sell to a vendor instead"
        else
            r.price, r.why = target, why
        end
    elseif r.floor then
        r.price = r.floor
        r.why = "no other sellers and no price data: listed at your floor"
    end
    return r
end

-- Lowest unit price at which selling what you hold of this item loses nothing: what
-- you paid plus deposits already lost on it, after the AH cut. nil if the scorecard
-- has no open purchase of it.
function M.BreakEven(itemID)
    local unit = AF.Ledger and AF.Ledger.UnitCost(itemID)
    if not unit then return nil end
    return unit / (1 - (AF.settings.cut or 0.05))
end

function M.RecordPurchase(itemID, qty, total)
    if AF.Ledger then AF.Ledger.Buy(itemID, qty, total) end
end

-- Searching ---------------------------------------------------------------------
-- Searches run one at a time through a queue (the server throttles queries), and each
-- one goes out as soon as the game's own throttle says it is ready for another.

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
        for _, r in ipairs(result and result.rows or {}) do
            r.itemKey, r.browses = result.itemKey, job.browses -- see M.Fresh
        end
        local ok, err = pcall(job.cb, result)
        if not ok then AF:Print("search callback error: " .. tostring(err)) end
    end
    C_Timer.After(0.05, pump)
end

local function Ready()
    return not AH.IsThrottledMessageSystemReady or AH.IsThrottledMessageSystemReady()
end

local SendBrowse, SendBrowseMore -- defined with the browse code below

-- Watching what else uses the auction house: the normal tabs, or another addon. The game
-- drops requests that collide, so the background price updates (Crafts.lua) hold off for
-- a few seconds after anything that wasn't sent from here.
local sending = false
local quietUntil = 0

-- Makes one of our own requests, so it isn't mistaken for somebody else's.
local function Send(fn, ...)
    sending = true
    local ok, err = pcall(fn, ...)
    sending = false
    return ok, err
end

-- Seconds the background updates should still wait (0 = go ahead).
function M.Quiet()
    return math.max(0, quietUntil - GetTime())
end

for name, seconds in pairs({
    SendSearchQuery = 4, SendSellSearchQuery = 4, SendBrowseQuery = 4, SearchForItemKeys = 4,
    RequestMoreBrowseResults = 4,
    PostItem = 4, PostCommodity = 4, CancelAuction = 4, PlaceBid = 4,
    StartCommoditiesPurchase = 30, -- a price is on screen, waiting for your click
    ConfirmCommoditiesPurchase = 4, CancelCommoditiesPurchase = 1,
}) do
    if AH[name] and hooksecurefunc then
        hooksecurefunc(AH, name, function()
            if not sending then quietUntil = GetTime() + seconds end
        end)
    end
end

-- Posting from the normal Sell tab or another addon also takes the item off the Deals list.
for _, name in ipairs({ "PostItem", "PostCommodity" }) do
    if AH[name] and hooksecurefunc then
        hooksecurefunc(AH, name, function(loc)
            local ok, itemID = pcall(C_Item.GetItemID, loc)
            if ok then AF:Traded(itemID) end
        end)
    end
end

-- The game sells a single item only while its listing is among the search results it holds,
-- and every browse (the scan's price checks and sweeps, the normal Browse tab, another addon)
-- throws those away. A bid placed after that is ignored without a word: no error, no answer.
-- So each listing remembers how many browses had gone out when it was looked up, and has to
-- be looked up again before it can be bought if there have been more since.
local browses = 0
local sent = {} -- the last few requests, whoever made them (for the purchase log below)
for name, browse in pairs({
    SendBrowseQuery = true, RequestMoreBrowseResults = true, SearchForItemKeys = true, SearchForFavorites = true,
    ReplicateItems = true,
    SendSearchQuery = false, SendSellSearchQuery = false, RefreshItemSearchResults = false,
    QueryOwnedAuctions = false, QueryBids = false,
}) do
    if AH[name] and hooksecurefunc then
        hooksecurefunc(AH, name, function()
            if browse then browses = browses + 1 end
            sent[#sent + 1] = { name, GetTime() }
            if #sent > 6 then table.remove(sent, 1) end
        end)
    end
end

-- Would the game take a bid on this listing (a row from a search) right now?
function M.Fresh(row)
    return row ~= nil and row.browses == browses
end

-- A purchase that is being priced, waiting for your Confirm click, or on its way.
local function PurchaseActive()
    local p = M.pending
    return p ~= nil and (p.state == "pricing" or p.state == "ready" or p.state == "sent")
end

pump = function()
    if current or #queue == 0 or not AF.ahOpen then return end
    local urgent = queue[1].urgent
    -- Nothing else goes out while you are buying: a request sent while the game is still
    -- busy with another one is dropped without a word, and a dropped purchase is the one
    -- that matters. Searches carry on as soon as the purchase is over. The one exception is
    -- looking up the very listing you are about to confirm.
    local p = PurchaseActive() and M.pending
    if p and not (urgent and p.state == "ready" and not p.commodity) then return end
    if not urgent and M.Held and M.Held() then -- the deal popup (Popup.lua) is about to be clicked
        C_Timer.After(0.25, pump)
        return
    end
    if not Ready() then
        -- the game says when it is ready again (event below); this is only a safety net
        C_Timer.After(0.25, pump)
        return
    end
    current = table.remove(queue, 1)
    local job = current
    if job.browse then
        SendBrowse(job)
        return
    elseif job.more then
        SendBrowseMore(job)
        return
    end
    job.browses = browses
    local ok, err = Send(AH.SendSearchQuery, job.key, Sorts(), true)
    if not ok then
        AF:Print("search error: " .. tostring(err))
        finish(nil)
        return
    end
    C_Timer.After(8, function()
        if current == job then finish(nil) end -- no answer: give up on this one
    end)
end

AF:RegisterEvent("AUCTION_HOUSE_THROTTLED_SYSTEM_READY", function() pump() end)

-- urgent: for what you are about to buy or sell. Goes ahead of everything that is waiting,
-- also while the rest is held back for the popup.
local function Enqueue(job, urgent)
    job.urgent = urgent
    table.insert(queue, urgent and 1 or #queue + 1, job)
    pump()
end

-- The game files gear under an item key that carries its item level and its random
-- suffix ("of the Bear"), and a search by the bare item id finds none of it. Browsing
-- returns the real keys, so every key seen there is remembered and used for searches.
M.itemKeys = {}     -- [itemID] = { { key = itemKey, min = lowest price }, ... } cheapest first
M.noKeys = {}       -- [itemID] = true: looked for keys by name this visit and found none
local MAX_VARIANTS = 8 -- versions of one piece of gear looked up per search (cheapest first)

-- Keys are saved between sessions, because learning them takes sweeping the whole gear part
-- of the auction house. Stored as "level:suffix,level:suffix" per item.
local function KeyBook()
    local realm = AF:RealmData()
    realm.keys = realm.keys or {}
    return realm.keys
end

-- { [corner] = { t = when it was last swept, rows } }
function M.Sweeps()
    local realm = AF:RealmData()
    realm.sweeps = realm.sweeps or {}
    return realm.sweeps
end

local function Remember(itemID, list)
    local d = AF.Ref.Get(itemID)
    if not d or (d.sold or 0) < 1 then return end -- never worth watching
    local gear = AF.Ref.IsGear(itemID)
    local book = KeyBook()
    local text = book[itemID] or ""
    for _, k in ipairs(list) do
        local level, suffix = k.key.itemLevel or 0, k.key.itemSuffix or 0
        if gear or level ~= 0 or suffix ~= 0 then
            local one = level .. ":" .. suffix
            if not ("," .. text .. ","):find("," .. one .. ",", 1, true) then
                text = text == "" and one or (text .. "," .. one)
            end
        end
    end
    if text ~= "" then book[itemID] = text end
end

-- Every key an item is known to be listed under, or nil for gear nobody has seen yet.
function M.KeysFor(itemID)
    local text = KeyBook()[itemID]
    if not text then
        if AF.Ref.IsGear(itemID) then return nil end
        return { { itemID = itemID, itemLevel = 0, itemSuffix = 0, battlePetSpeciesID = 0 } }
    end
    local keys = {}
    for level, suffix in text:gmatch("(%-?%d+):(%-?%d+)") do
        keys[#keys + 1] = { itemID = itemID, itemLevel = tonumber(level), itemSuffix = tonumber(suffix), battlePetSpeciesID = 0 }
    end
    return keys
end

-- Looks up several versions of one item and hands back all their listings as one list.
local function SearchVariants(itemID, known, callback, urgent)
    local n = math.min(#known, MAX_VARIANTS)
    local merged = { itemID = itemID, commodity = false, rows = {}, variants = #known }
    local i, any = 0, false
    local function step(res)
        if res then
            any = true
            for _, r in ipairs(res.rows) do merged.rows[#merged.rows + 1] = r end
        end
        i = i + 1
        if i > n then
            table.sort(merged.rows, function(a, b) return a.price < b.price end)
            callback(any and merged or nil)
            return
        end
        Enqueue({ key = known[i].key, cb = function(r) step(r or false) end }, urgent)
    end
    step(nil)
end

-- Like M.Search, for judging a possible deal: only versions listed under `line` are looked
-- up. The others can't matter beyond their lowest price, which the last browse already gave.
function M.SearchLow(itemID, line, callback, urgent)
    local known = M.itemKeys[itemID]
    local low, others = {}, {}
    for _, k in ipairs(known or {}) do
        local t = (k.min < line and #low < MAX_VARIANTS) and low or others
        t[#t + 1] = k
    end
    if #low == 0 or #others == 0 then return M.Search(itemID, callback, urgent) end
    SearchVariants(itemID, low, function(res)
        if res then
            res.variants = #known
            for _, k in ipairs(others) do
                if k.min < math.huge then
                    res.rows[#res.rows + 1] = { price = k.min, qty = 1, mine = k.mine, itemKey = k.key }
                end
            end
            table.sort(res.rows, function(a, b) return a.price < b.price end)
        end
        callback(res)
    end, urgent)
end

-- target: an itemID, or an itemKey table.
-- callback(result) gets { itemID, commodity, rows = {price, qty, mine, auctionID} } or nil on failure.
-- In every row `price` is the price of ONE and `qty` is how many are available at that
-- price (for single items: how many identical auctions the game grouped into the row).
-- For gear with several versions the rows of all of them come back together
-- (result.variants = how many versions exist) and each row carries its own itemKey.
-- urgent (optional): see Enqueue.
function M.Search(target, callback, urgent)
    if type(target) == "table" then
        Enqueue({ key = target, cb = callback }, urgent)
        return
    end
    local known = M.itemKeys[target]
    if known and #known > 1 then
        SearchVariants(target, known, callback, urgent)
        return
    end
    if not known and not M.noKeys[target] and M.CanBrowse() and AF.Ref.IsGear(target) then
        -- gear we have no key for yet: find its versions by name, then search them
        local name = GetItemInfo(target)
        if name then
            Enqueue({ browse = true, searchString = name, cb = function()
                if not M.itemKeys[target] then M.noKeys[target] = true end
                M.Search(target, callback, urgent)
            end }, urgent)
            return
        end
    end
    Enqueue({ key = known and known[1].key or AH.MakeItemKey(target), cb = callback }, urgent)
end

AF:RegisterEvent("COMMODITY_SEARCH_RESULTS_UPDATED", function(_, itemID)
    if current and current.key and current.key.itemID == itemID then finish(ReadCommodity(itemID)) end
end)

-- Is this answer for the search that is running? A bare key takes any answer for its
-- item; a key for one version of a piece of gear only takes that version's.
local function AnswersCurrent(itemKey)
    local key = current and current.key
    if not (key and itemKey) or key.itemID ~= itemKey.itemID then return false end
    local level, suffix = key.itemLevel or 0, key.itemSuffix or 0
    if level == 0 and suffix == 0 then return true end
    return level == (itemKey.itemLevel or 0) and suffix == (itemKey.itemSuffix or 0)
end

AF:RegisterEvent("ITEM_SEARCH_RESULTS_UPDATED", function(_, itemKey)
    if AnswersCurrent(itemKey) then finish(ReadItem(itemKey)) end
end)

-- Browsing ---------------------------------------------------------------------------
-- One browse query lists every item of a class with its lowest price, 50 or so per page.
-- The live scan uses it to look at a whole class in a few requests and then only looks
-- up, one by one, the few items whose lowest price is low enough to matter.

M.BROWSE_PAGE = 50 -- rows the game returns per page (used only to estimate the work)

local QUALITY_FILTERS
local function BrowseFilters()
    if not QUALITY_FILTERS then
        QUALITY_FILTERS = {}
        local F = Enum and Enum.AuctionHouseFilter
        if F then
            -- the same quality boxes the game's own search has ticked by default
            for _, name in ipairs({ "PoorQuality", "CommonQuality", "UncommonQuality", "RareQuality", "EpicQuality",
                "LegendaryQuality", "ArtifactQuality" }) do
                if F[name] ~= nil then QUALITY_FILTERS[#QUALITY_FILTERS + 1] = F[name] end
            end
        end
    end
    return QUALITY_FILTERS
end

-- Whether this client has the browse calls (and they haven't misbehaved this session).
function M.CanBrowse()
    return not M.browseBroken and AH.SendBrowseQuery ~= nil and AH.GetBrowseResults ~= nil
        and AH.HasFullBrowseResults ~= nil and AH.RequestMoreBrowseResults ~= nil
end

-- A browse comes back a page at a time. `browsing` is the one whose pages are still
-- arriving; `current` is only set while a request is actually in flight. Each further
-- page goes to the back of the queue, so a lookup you ask for (opening an item in Buy)
-- is served between two pages and never waits for a whole class to finish.
local browsing

-- why (on failure): "interrupted" when another browse had to take its place, since the
-- game keeps only one browse result at a time; nil when the game didn't answer.
local function BrowseEnd(job, ok, why)
    if browsing ~= job then return end
    browsing = nil
    if current == job or (current and current.job == job) then current = nil end
    if ok then
        -- remember the real key(s) of everything seen, cheapest version first
        for _, id in ipairs(job.items or {}) do M.itemKeys[id] = nil end -- asked about; may not be listed any more
        for id, list in pairs(job.keys) do
            table.sort(list, function(a, b) return a.min < b.min end)
            Remember(id, list)
            M.itemKeys[id] = list
            M.noKeys[id] = nil
        end
    end
    local done, err
    if ok then done, err = pcall(job.cb, job.prices, job.rows) else done, err = pcall(job.cb, nil, 0, why) end
    if not done then AF:Print("browse callback error: " .. tostring(err)) end
    C_Timer.After(0.05, pump)
end

local function BrowseWatchdog(job)
    local seq = job.seq
    C_Timer.After(8, function()
        if browsing == job and job.waiting and job.seq == seq then BrowseEnd(job, false) end -- no answer
    end)
end

SendBrowse = function(job)
    -- a browse that was between pages loses its place: whoever started it starts it again
    if browsing then BrowseEnd(browsing, false, "interrupted") end
    browsing, current = job, job
    job.seq, job.prices, job.keys, job.rows, job.waiting = 1, {}, {}, 0, true
    local ok
    if job.want then
        ok = Send(AH.SearchForItemKeys, job.want, Sorts())
    else
        local query = { searchString = job.searchString or "", sorts = Sorts(), filters = BrowseFilters() }
        if job.filter then query.itemClassFilters = { job.filter } end
        ok = Send(AH.SendBrowseQuery, query)
    end
    if not ok then BrowseEnd(job, false) return end
    BrowseWatchdog(job)
end

SendBrowseMore = function(step)
    local job = step.job
    if browsing ~= job then -- that browse is over; move on
        current = nil
        C_Timer.After(0, pump)
        return
    end
    job.seq, job.waiting = job.seq + 1, true
    local ok = Send(AH.RequestMoreBrowseResults)
    if not ok then BrowseEnd(job, false) return end
    BrowseWatchdog(job)
end

local function BrowseAdd(job, list)
    for _, r in ipairs(list or {}) do
        local id = r.itemKey and r.itemKey.itemID
        local price = r.minPrice
        if id then
            local known = job.keys[id]
            if not known then
                known = {}
                job.keys[id] = known
            end
            known[#known + 1] = { key = r.itemKey, min = (price and price > 0) and price or math.huge,
                mine = r.containsOwnerItem and true or false }
            if price and price > 0 then
                local old = job.prices[id]
                if not old or price < old then job.prices[id] = price end
            end
        end
        job.rows = job.rows + 1
    end
end

-- A page has arrived: finish, or line up the next page behind whatever else is waiting.
local function BrowsePage(job)
    job.waiting = false
    job.seq = job.seq + 1
    current = nil
    local ok, full = pcall(AH.HasFullBrowseResults)
    if not ok then BrowseEnd(job, false) return end
    if full then BrowseEnd(job, true) return end
    if job.dropped then BrowseEnd(job, false, "interrupted") return end
    table.insert(queue, job.urgent and 1 or #queue + 1, { more = true, job = job, urgent = job.urgent })
    C_Timer.After(0.05, pump)
end

-- filter: { classID, subClassID, inventoryType }, the last two optional.
-- callback(prices, rows): prices[itemID] = lowest listed price of one, for every matching
-- item that has listings; rows = how many rows the game returned.
-- On failure: callback(nil, 0, why), why = "interrupted" if another browse took its place.
function M.Browse(filter, callback)
    Enqueue({ browse = true, filter = filter, cb = callback })
end

-- The scan was stopped, or you are about to buy something: give up the pages still to come of
-- a sweep or price check, so nothing waits for them and they don't undo your lookup (see
-- M.Fresh). The scan does it again later. Looking gear up by name is part of a lookup: it stays.
function M.DropSweep()
    local job = browsing
    if not job or job.searchString then return end
    job.dropped = true
    if job.waiting then return end -- ends when the page on its way arrives
    for i = #queue, 1, -1 do
        if queue[i].job == job then table.remove(queue, i) end
    end
    BrowseEnd(job, false, "interrupted")
end

-- Whether the game can be asked for the lowest prices of a chosen list of items.
function M.CanSearchKeys()
    return M.CanBrowse() and not M.keysBroken and AH.SearchForItemKeys ~= nil
end

-- Lowest prices of up to 100 item keys in one request; same callback as M.Browse.
-- items: the itemIDs those keys belong to (all known keys of each).
function M.SearchKeys(keys, items, callback)
    Enqueue({ browse = true, want = keys, items = items, cb = callback })
end

AF:RegisterEvent("AUCTION_HOUSE_BROWSE_RESULTS_UPDATED", function()
    local job = browsing
    if not (job and job.waiting) then return end
    job.prices, job.keys, job.rows = {}, {}, 0
    local ok, list = pcall(AH.GetBrowseResults)
    if not ok then BrowseEnd(job, false) return end
    BrowseAdd(job, list)
    BrowsePage(job)
end)

AF:RegisterEvent("AUCTION_HOUSE_BROWSE_RESULTS_ADDED", function(_, added)
    local job = browsing
    if not (job and job.waiting) then return end
    BrowseAdd(job, added)
    BrowsePage(job)
end)

AF:RegisterEvent("AUCTION_HOUSE_BROWSE_FAILURE", function()
    if browsing and browsing.waiting then BrowseEnd(browsing, false) end
end)

function M.ResetBrowse() browsing = nil end

-- Can a purchase be sent this instant? Only when no search is in flight and the game's
-- throttle is ready; otherwise the game would silently drop it.
function M.CanSend()
    return current == nil and Ready()
end

-- True while a search is running or waiting; the live scan only searches when idle.
function M.Busy()
    return current ~= nil or #queue > 0
end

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
-- A batch (several listings of one item picked together) goes ready -> sent -> ready ->
-- sent ... once per listing: the game takes one purchase per real click, so each one
-- still needs its own click, but nothing has to be re-selected in between.

--
-- The game blocks a purchase (ADDON_ACTION_BLOCKED) when the click has done other things
-- first, such as redrawing a window. So in a click the call to the game comes before
-- everything that can wait: no redraw, no pcall and no other lookups ahead of it.

M.pending = nil

local function purchaseChanged()
    if AF.OnPurchaseState then AF:OnPurchaseState() end
    if not PurchaseActive() then C_Timer.After(0.05, pump) end -- let waiting searches go again
end

-- The last few purchases and everything the game said about them, kept in the saved data, so
-- that one that goes wrong can be looked into afterwards.
local LOG_SIZE = 12
local log, logAt, logUntil

local function StartLog(p)
    local realm = AF:RealmData()
    realm.buyLog = realm.buyLog or {}
    logAt, logUntil = GetTime(), math.huge
    log = { at = time(), item = p.itemID, qty = p.qty, price = p.total, from = p.from, said = {} }
    if not p.commodity then log.auction = p.auctionID end
    local before = {}
    for i, r in ipairs(sent) do before[i] = string.format("%s %.1fs", r[1], logAt - r[2]) end
    log.before = table.concat(before, ", ")
    realm.buyLog[#realm.buyLog + 1] = log
    if #realm.buyLog > LOG_SIZE then table.remove(realm.buyLog, 1) end
end

-- The part of the log that has to wait until the purchase has been sent.
local function LogListing(entry, auctionID)
    local ok, info = pcall(AH.GetAuctionInfoByID, auctionID)
    entry.known = ok and info ~= nil -- did the game know this listing?
end

local function EndLog(result)
    if log and not log.result then log.result, logUntil = result, GetTime() + 2 end
end

local ear = CreateFrame("Frame")
for _, event in ipairs({ "AUCTION_HOUSE_PURCHASE_COMPLETED", "AUCTION_HOUSE_SHOW_ERROR", "AUCTION_HOUSE_SHOW_NOTIFICATION",
    "AUCTION_HOUSE_THROTTLED_MESSAGE_SENT", "AUCTION_HOUSE_THROTTLED_MESSAGE_QUEUED",
    "AUCTION_HOUSE_THROTTLED_MESSAGE_DROPPED", "AUCTION_HOUSE_THROTTLED_MESSAGE_RESPONSE_RECEIVED",
    "COMMODITY_PRICE_UPDATED", "COMMODITY_PRICE_UNAVAILABLE", "COMMODITY_PURCHASE_SUCCEEDED", "COMMODITY_PURCHASE_FAILED",
    "ITEM_PURCHASED", "COMMODITY_PURCHASED", "AUCTION_CANCELED", "UI_ERROR_MESSAGE", "PLAYER_MONEY",
    "ADDON_ACTION_BLOCKED", "ADDON_ACTION_FORBIDDEN" }) do
    pcall(ear.RegisterEvent, ear, event)
end
ear:SetScript("OnEvent", function(_, event, a, b)
    if not log or GetTime() > logUntil or #log.said >= 30 then return end
    local line = string.format("%.1f %s", GetTime() - logAt, event)
    if a ~= nil then line = line .. " " .. tostring(a) end
    if b ~= nil then line = line .. " " .. tostring(b) end
    log.said[#log.said + 1] = line
    -- comes while the blocked call is still running, so this names the line that made it
    if event:find("^ADDON_ACTION") and debugstack and not log.stack then log.stack = debugstack(2, 10, 0) end
end)

local purchaseDone -- defined below

-- If the game doesn't answer, say so instead of sitting on "sent" for ever.
local function PurchaseWatchdog(p, state, seconds)
    p.seq = (p.seq or 0) + 1
    local seq = p.seq
    C_Timer.After(seconds or 8, function()
        if M.pending ~= p or p.state ~= state or p.seq ~= seq then return end
        if state == "pricing" then
            p.state, p.why = "failed", "The auction house didn't give a price. Try again."
            p.short = "the game didn't give a price."
            AF:Print(p.why)
            EndLog(p.why)
            purchaseChanged()
            return
        end
        local spent = (p.money or 0) - GetMoney()
        if spent == p.total then
            purchaseDone(true) -- paid for: only the answer went missing
        elseif spent ~= 0 then
            purchaseDone(false, "the auction house didn't answer, but your gold has changed. Check your mailbox before you try again.",
                "check your mailbox first.")
        elseif p.dropped then
            purchaseDone(false, "the auction house was busy and dropped the request. No gold was spent, so just try again.",
                "the auction house was busy.")
        else
            purchaseDone(false, "the auction house didn't answer. No gold was spent.", "the game didn't answer.")
        end
    end)
end

-- Something has browsed the auction house since this listing was looked up, so the game would
-- ignore a bid on it. Looks it up again; your next click can then buy it.
local function LookAgain(p)
    local row = p.row
    p.checking = true
    M.Search(row and row.itemKey or p.itemID, function(res)
        if M.pending ~= p or p.state ~= "ready" then return end
        p.checking = nil
        local byID = {}
        for _, r in ipairs(res and res.rows or {}) do byID[r.auctionID or 0] = r end
        for i, b in ipairs(p.batch or {}) do p.batch[i] = byID[b.auctionID] or b end
        local found = byID[p.auctionID]
        if not found and not p.batch then
            -- the same listing can come back under a new id: take the first at that price
            for _, r in ipairs(res and res.rows or {}) do
                if not r.mine and r.price == p.price then found = r break end
            end
        end
        if found then
            p.row, p.auctionID = found, found.auctionID
            AF:Print("Checked that listing again: it is still there. Click Confirm to buy it.")
        elseif res then
            p.state = "sent"
            purchaseDone(false, "that listing is gone.", "that listing is gone.")
            return
        else
            AF:Print("The auction house didn't answer. Click Confirm again.")
        end
        purchaseChanged()
    end, true)
    purchaseChanged()
end

-- Sets a purchase up in M.pending. Sends nothing and redraws nothing.
local function NewPurchase(result, qty, row, rows)
    if PurchaseActive() then
        AF:Print("Finish or cancel the current purchase first.")
        return
    end
    if result.commodity then
        if not M.CanSend() then
            AF:Print("The auction house is busy for a moment. Click Buy again.")
            return
        end
        M.pending = { commodity = true, itemID = result.itemID, from = result.from, qty = qty, state = "pricing" }
    else
        local list = rows or (row and { row }) or {}
        if #list == 0 then return end
        local batch, sum = {}, 0
        for _, r in ipairs(list) do
            batch[#batch + 1] = r
            sum = sum + r.price
        end
        local first = batch[1]
        M.pending = {
            -- a row is one or more identical auctions at this price EACH; a bid buys one of them
            commodity = false, itemID = result.itemID, from = result.from, qty = 1, row = first, auctionID = first.auctionID,
            unit = first.price, total = first.price, price = first.price, state = "ready",
            batch = #batch > 1 and batch or nil, index = 1, count = #batch, batchTotal = sum,
            bought = 0, spent = 0, missed = 0,
        }
    end
    M.pending.readyAt = GetTime()
    return M.pending
end

local function AskPrice(p)
    StartLog(p)
    PurchaseWatchdog(p, "pricing")
    AH.StartCommoditiesPurchase(p.itemID, p.qty)
end

-- Call from a click. For commodities this asks the server for a firm price;
-- for single items `row` is the listing to buy, or `rows` a list of listings to buy one
-- after another (one unit of each). Returns true if it started.
function M.BeginPurchase(result, qty, row, rows)
    local p = NewPurchase(result, qty, row, rows)
    if not p then return false end
    if p.commodity then AskPrice(p) end
    purchaseChanged()
    return true
end

-- Call from a click. The same, but a single item is bought at once, by this very click.
-- own(p) is told about the purchase before anything is sent, because the game can refuse it
-- while the call is still running. It must not redraw anything.
function M.BuyNow(result, qty, row, own)
    local p = NewPurchase(result, qty, row)
    if not p then return false end
    own(p)
    if p.commodity then
        AskPrice(p)
        purchaseChanged()
    else
        M.ConfirmPurchase()
    end
    return true
end

-- Call from a click on the Confirm button.
function M.ConfirmPurchase()
    local p = M.pending
    if not p or p.state ~= "ready" or p.checking then return end
    if not M.CanSend() then
        -- sending now would be dropped; the button is normally greyed out until this passes
        AF:Print("The auction house is busy for a moment. Click Confirm again.")
        return
    end
    if not p.commodity and not M.Fresh(p.row) then
        LookAgain(p)
        return
    end
    p.state, p.money, p.dropped = "sent", GetMoney(), nil
    PurchaseWatchdog(p, "sent")
    if p.commodity then
        AH.ConfirmCommoditiesPurchase(p.itemID, p.qty)
    else
        StartLog(p)
        local entry, auctionID = log, p.auctionID
        AH.PlaceBid(auctionID, p.price)
        LogListing(entry, auctionID)
    end
    purchaseChanged()
end

function M.CancelPurchase()
    local p = M.pending
    if p and p.commodity and p.state ~= "sent" and p.state ~= "done" and AH.CancelCommoditiesPurchase then
        AH.CancelCommoditiesPurchase()
        EndLog("cancelled")
    end
    M.pending = nil
    purchaseChanged()
end

-- why: what went wrong, for the chat window; short: the same in a few words, for the popup.
purchaseDone = function(success, why, short)
    local p = M.pending
    if not p or p.state ~= "sent" then return end
    if not success then
        why = why or "the auction house refused it, most likely because someone else was faster."
        p.short = short or "someone else was faster."
    end
    EndLog(success and "bought" or why)
    local link = select(2, GetItemInfo(p.itemID)) or ("item " .. p.itemID)
    if p.batch then
        -- one listing of a batch is settled: log it, then line up the next
        if success then
            p.bought, p.spent = p.bought + 1, p.spent + (p.total or 0)
            M.RecordPurchase(p.itemID, 1, p.total or 0)
        else
            p.missed = p.missed + 1
            AF:Print(string.format("Listing %d of %d (%s) wasn't bought: %s", p.index, p.count, AF.FormatMoney(p.total or 0), why))
        end
        if p.index < p.count then
            p.index = p.index + 1
            local nextOne = p.batch[p.index]
            p.row, p.auctionID = nextOne, nextOne.auctionID
            p.unit, p.total, p.price = nextOne.price, nextOne.price, nextOne.price
            p.state = "ready"
        else
            p.state = p.bought > 0 and "done" or "failed"
            p.why = "None of those listings could be bought. The last one: " .. (why or "")
            AF:Print(string.format("Bought %d of %d %s for %s.", p.bought, p.count, link, AF.FormatMoney(p.spent)))
        end
        purchaseChanged()
        return
    end
    if success then
        p.state = "done"
        M.RecordPurchase(p.itemID, p.qty, p.total or 0)
        AF:Print(string.format("Bought %dx %s for %s.", p.qty, link, AF.FormatMoney(p.total or 0)))
    else
        p.state = "failed"
        p.why = "Not bought: " .. why
        AF:Print(p.why)
    end
    purchaseChanged()
end

AF:RegisterEvent("COMMODITY_PRICE_UPDATED", function(_, unitPrice, totalPrice)
    local p = M.pending
    if p and p.commodity and p.state == "pricing" then
        p.unit, p.total, p.state = unitPrice, totalPrice, "ready"
        p.readyAt = GetTime()
        purchaseChanged()
    end
end)

AF:RegisterEvent("COMMODITY_PRICE_UNAVAILABLE", function()
    local p = M.pending
    if p and p.state == "pricing" then
        p.state, p.why, p.short = "failed", "That quantity isn't available any more.", "that many aren't available any more."
        AF:Print(p.why)
        EndLog(p.why)
        purchaseChanged()
    end
end)

AF:RegisterEvent("COMMODITY_PURCHASE_SUCCEEDED", function() purchaseDone(true) end)
AF:RegisterEvent("COMMODITY_PURCHASE_FAILED", function() purchaseDone(false) end)
AF:RegisterEvent("AUCTION_HOUSE_PURCHASE_COMPLETED", function()
    local p = M.pending
    if p and not p.commodity then purchaseDone(true) end
end)

-- The game's own "that didn't work" for auction actions (listing gone, not enough gold...).
-- It comes as an auction house error or only as the red text in the middle of the screen.
local function Refused(text)
    local p = M.pending
    if not p or p.commodity or p.state ~= "sent" then return end
    if not text or text == "" then purchaseDone(false) return end
    purchaseDone(false, "the auction house says \"" .. text .. "\"", text)
end
local REFUSALS = {}
for _, name in ipairs({ "ERR_ITEM_NOT_FOUND", "ERR_AUCTION_DATABASE_ERROR", "ERR_AUCTION_HIGHER_BID", "ERR_AUCTION_BID_OWN",
    "ERR_AUCTION_BID_INCREMENT", "ERR_AUCTION_MIN_BID", "ERR_NOT_ENOUGH_MONEY", "ERR_ITEM_MAX_COUNT",
    "ERR_AUCTION_HOUSE_BUSY", "ERR_AUCTION_HOUSE_UNAVAILABLE", "ERR_HAS_RESTRICTION", "ERR_RESTRICTED_ACCOUNT_TRIAL" }) do
    if _G[name] then REFUSALS[_G[name]] = true end
end
AF:RegisterEvent("AUCTION_HOUSE_SHOW_ERROR", function(_, code)
    local util = _G.AuctionHouseUtil
    Refused(util and util.GetErrorText and util.GetErrorText(code))
end)
AF:RegisterEvent("UI_ERROR_MESSAGE", function(_, _, text)
    if REFUSALS[text] then Refused(text) end
end)
for _, event in ipairs({ "ADDON_ACTION_BLOCKED", "ADDON_ACTION_FORBIDDEN" }) do
    AF:RegisterEvent(event, function(_, addon)
        local p = M.pending
        if addon ~= ADDON or not p then return end
        if p.state == "sent" then
            p.blocked = true
            purchaseDone(false, "the game blocked the request. No gold was spent.", "the game blocked the request.")
        elseif p.state == "pricing" then
            p.state, p.blocked = "failed", true
            p.why, p.short = "The game blocked the request for a price.", "the game blocked the request."
            AF:Print(p.why)
            EndLog(p.why)
            purchaseChanged()
        end
    end)
end
-- A request was dropped because the game was busy. Probably the purchase, as nothing else is
-- sent during one, but give the answer a moment in case it wasn't.
AF:RegisterEvent("AUCTION_HOUSE_THROTTLED_MESSAGE_DROPPED", function()
    local p = M.pending
    if p and (p.state == "sent" or p.state == "pricing") then
        p.dropped = true
        PurchaseWatchdog(p, p.state, 3)
    end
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
        local ma = AF.Ref.Price(a.itemID) or 0
        local mb = AF.Ref.Price(b.itemID) or 0
        if ma * a.count ~= mb * b.count then return ma * a.count > mb * b.count end
        return a.itemID < b.itemID
    end)
    return list
end

-- What the game charges to post `qty` of this bag item for `duration` (1..3). Paid when
-- you post, returned only if it sells. Every quote is remembered (Reference.lua) so the
-- buying rule can count deposits for items you don't hold yet.
function M.Deposit(entry, duration, qty)
    local ok, dep
    if entry.commodity then
        ok, dep = pcall(AH.CalculateCommodityDeposit, entry.itemID, duration, qty)
    else
        ok, dep = pcall(AH.CalculateItemDeposit, entry.loc, duration, qty)
    end
    if ok and type(dep) == "number" then
        AF.Ref.LearnDeposit(entry.itemID, duration, qty, dep)
        return dep
    end
    return nil
end

-- Call from a click. Items that aren't commodities are posted one per click, so the
-- price given is always the price of exactly what is listed.
function M.Post(entry, qty, unitPrice, duration)
    unitPrice = M.RoundPrice(unitPrice)
    if not entry.commodity then qty = 1 end
    local dep = M.Deposit(entry, duration, qty)
    if entry.commodity then
        AH.PostCommodity(entry.loc, duration, qty, unitPrice)
    else
        AH.PostItem(entry.loc, duration, 1, nil, unitPrice)
    end
    if AF.Ledger then AF.Ledger.Posted(entry.itemID, qty, unitPrice, duration, dep) end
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
                local unit = a.buyout -- always the price of one
                if not mine or unit < mine then mine = unit end
            end
            local other = M.LowestOther(res.rows)
            local u = M.undercut[itemID] or {}
            u.mine, u.other, u.commodity = mine, other, res.commodity
            u.entries = AF.Ref.Entries(res)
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
    local u = M.undercut[itemID]
    local sug = M.SuggestSellPrice(itemID, other, u and u.entries)
    local advice = sug.hold and ("hold: that's below your break-even " .. AF.FormatMoney(sug.floor))
        or ("suggested " .. AF.FormatMoney(sug.price))
    self:Print(string.format("|cffff4040Undercut!|r %s  yours %s  now lowest %s  (%s)",
        link or ("item " .. itemID), AF.FormatMoney(mine), AF.FormatMoney(other), advice))
    local sound = SOUNDKIT and (SOUNDKIT.RAID_WARNING or SOUNDKIT.UI_AUTO_QUEST_COMPLETE)
    if sound then PlaySound(sound) end
end

-- Call from a click. Cancelling forfeits the deposit, which the scorecard records.
function M.Cancel(auctionID)
    for _, a in ipairs(M.owned) do
        if a.auctionID == auctionID then
            if AF.Ledger then AF.Ledger.Cancelled(a.itemID) end
            break
        end
    end
    AH.CancelAuction(auctionID)
end

-- Lifecycle ----------------------------------------------------------------------------

local ticker
function M.OnOpen()
    wipe(queue)
    current = nil
    browses = browses + 1 -- listings from an earlier visit have to be looked up again
    M.ResetBrowse()
    M.noKeys = {}
    M.owned = {}
    M.initialCheck = true
    M.RefreshOwned() -- one check right after the auction house opens
    if ticker then ticker:Cancel() end
    local ticks = 0
    ticker = C_Timer.NewTicker(AF.settings.undercutInterval or 60, function()
        -- each check can take 25 lookups, so a running scan gets most of that time
        ticks = ticks + 1
        if AF.live.running and ticks % 5 ~= 0 then return end
        -- never in the middle of a purchase, or while the popup is waiting for your click
        if PurchaseActive() or (M.Held and M.Held()) then ticks = ticks - 1 return end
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
    EndLog("auction house closed")
end
