local ADDON, AF = ...

-- Reference prices, listing deposits and the buying rule.
--
-- Prices come from Data.lua, written outside the game by tools/update_prices.py
-- from auctionhouse.tk.gg's hourly feed of this auction house (the game does not
-- let addons reach the internet). Per item it holds:
--   ref     the usual price: median of the last 8 hourly lowest prices
--   paid    average price buyers paid in the last 24 hours
--   sold    units sold in the last 24 hours (the feed's estimate)
--   stable  whether the lowest price held steady over those 8 hours
--   single  whether it sells one per listing (not a stackable commodity)
--   week    average price buyers paid over the last 7 days (single items)
--
-- The rule (AF.Evaluate) is the only pattern that made money when replayed on this
-- house's own data: ONE listing far under a price that has been steady for hours,
-- on an item that sells every day, while the next listing is still at the old price.
-- When the next listings are cheap too, the price is simply falling, and buying
-- lost money about three times out of four.
--
-- A second rule accepts a smaller discount under stricter conditions (R.SecondLine).
-- The price paid over the week marks the weaker finds of the first rule: see v.thin.

local R = {}
AF.Ref = R

local GetInfo = (C_Item and C_Item.GetItemInfo) or GetItemInfo
local GetInstant = (C_Item and C_Item.GetItemInfoInstant) or GetItemInfoInstant

-- Price file ---------------------------------------------------------------------

local decoded = {}
local decodedFor

function R.Get(itemID)
    local d = _G.AuctionFlipperData
    if not d or type(d.items) ~= "table" then return nil end
    if decodedFor ~= d then decoded, decodedFor = {}, d end
    local e = decoded[itemID]
    if e == nil then
        local row = d.items[itemID]
        if row then
            -- depth and listed are nil in price files written before v2 of the updater
            e = { ref = row[1], paid = row[2], sold = row[3], ask = row[4], ask2 = row[5],
                  stable = row[6] == 1, single = row[7] == 1, listings = row[8],
                  depth = row[9], listed = row[10],
                  week = (row[11] or 0) > 0 and row[11] or nil } -- since v3 of the updater
        else
            e = false
        end
        decoded[itemID] = e
    end
    return e or nil
end

-- The usual price of an item, or nil.
function R.Price(itemID)
    local e = R.Get(itemID)
    return e and e.ref or nil
end

-- How many days of sales are behind the week's paid price (it grows to 7), 0 = none yet.
function R.WeekDays()
    local d = _G.AuctionFlipperData
    return d and d.days or 0
end

function R.WeekText()
    local n = R.WeekDays()
    return n == 1 and "last day" or string.format("last %d days", n)
end

-- Whether the price file says how thick each item's floor is (needed to look for resets).
function R.HasDepth()
    local d = _G.AuctionFlipperData
    return d ~= nil and (d.v or 1) >= 2
end

function R.HasData()
    local d = _G.AuctionFlipperData
    return d ~= nil and type(d.items) == "table" and (d.t or 0) > 0
end

-- Seconds since the feed took the snapshot the price file was built from.
function R.Age()
    local d = _G.AuctionFlipperData
    if not d or not d.t or d.t <= 0 then return nil end
    return math.max(0, time() - d.t)
end

function R.Fresh()
    local age = R.Age()
    return age ~= nil and age <= (AF.settings.maxDataHours or 3) * 3600
end

function R.AgeText()
    local age = R.Age()
    if not age then return "no price file" end
    if age < 5400 then return math.floor(age / 60 + 0.5) .. " min old" end
    if age < 172800 then return string.format("%.0f hours old", age / 3600) end
    return string.format("%.0f days old", age / 86400)
end

-- One line for status bars and footers, with the credit the feed asks for.
function R.SourceText()
    local d = _G.AuctionFlipperData
    if not R.HasData() then
        return "|cffff4040No price file. Run tools\\update_prices.py, then /reload.|r"
    end
    local color = R.Fresh() and "|cffc0c0c0" or "|cffff4040"
    return color .. "Prices: " .. (d.source or "auctionhouse.tk.gg") .. ", " .. R.AgeText()
        .. (R.Fresh() and "" or " - too old, run the updater and /reload") .. "|r"
end

function R.PrintData()
    local d = _G.AuctionFlipperData
    if not R.HasData() then
        AF:Print("No price file loaded. Run tools\\update_prices.py on your PC, then /reload.")
        return
    end
    AF:Print(string.format("Price file: %d items for %s from %s, %s (%s).", d.count or 0, d.house or "?",
        d.source or "?", R.AgeText(), R.Fresh() and "fresh" or "TOO OLD: no deals will be shown"))
    print(R.WeekDays() > 0 and string.format("  Prices buyers paid cover the %s%s.", R.WeekText(), R.WeekDays() < 7 and " (it grows to 7)" or "")
        or "  It has no paid prices for the week yet: run the current tools\\update_prices.py.")
    print("  The game only reads the file at login or /reload, so /reload after the updater runs.")
end

-- Item types -----------------------------------------------------------------------

local TYPE_BY_CLASS = {
    [0] = "consumable", [1] = "container", [2] = "weapon", [3] = "gem", [4] = "armor",
    [5] = "tradegoods", [7] = "tradegoods", [9] = "recipe", [11] = "container",
}
R.TYPES = {
    { key = "consumable", label = "Consumables" },
    { key = "tradegoods", label = "Trade goods" },
    { key = "recipe",     label = "Recipes" },
    { key = "container",  label = "Bags" },
    { key = "gem",        label = "Gems" },
    { key = "weapon",     label = "Weapons" },
    { key = "armor",      label = "Armor" },
    { key = "other",      label = "Other" },
}

-- Returns the filter group and the game's class id (nil if the game doesn't know the item).
function R.ItemType(itemID)
    local classID = select(6, GetInstant(itemID))
    if classID == nil then return "other", nil end
    return TYPE_BY_CLASS[classID] or "other", classID
end

-- The corner of the auction house an item is listed in: its class and subclass, and for gear
-- the slot. wide = the class only. Returns a name for it and the game's filter for browsing it.
function R.Chunk(itemID, wide)
    local _, _, _, _, _, classID, subClassID = GetInstant(itemID)
    if classID == nil then return nil end
    if wide or subClassID == nil then return tostring(classID), { classID = classID } end
    local slot
    if (classID == 2 or classID == 4) and C_Item and C_Item.GetItemInventoryTypeByID then
        slot = C_Item.GetItemInventoryTypeByID(itemID)
    end
    return classID .. ":" .. subClassID .. (slot and (":" .. slot) or ""),
        { classID = classID, subClassID = subClassID, inventoryType = slot }
end

-- How many items of each corner the price file holds: a guide to how long sweeping it takes.
local chunkCounts, chunkCountsFor, chunkCountsWide
function R.ChunkCounts(wide)
    local d = _G.AuctionFlipperData
    wide = wide and true or false
    if chunkCountsFor ~= d or chunkCountsWide ~= wide or not chunkCounts then
        chunkCounts, chunkCountsFor, chunkCountsWide = {}, d, wide
        for itemID in pairs(d and d.items or {}) do
            local key = R.Chunk(itemID, wide)
            if key then chunkCounts[key] = (chunkCounts[key] or 0) + 1 end
        end
    end
    return chunkCounts
end

function R.IsGear(itemID)
    local _, classID = R.ItemType(itemID)
    return classID == 2 or classID == 4
end

-- Deposits ---------------------------------------------------------------------------
-- A deposit is paid when you post and comes back only if the auction sells. Forever's
-- formula isn't published, so nothing is assumed for good: every deposit the game quotes
-- (when you pick an item in Sell, and from a probe when the auction house opens) is
-- remembered per item, and the share of the vendor price it works out to is remembered
-- per duration. Until the game has quoted something, a cautious guess is used.

local DEFAULT_RATE = { 0.15, 0.30, 0.60 } -- share of the vendor price for 2h / 8h / 24h
local PROBE_ITEMS = { 2589, 2592, 4306, 2770, 2318, 2447, 765, 2835, 2840 } -- common stackables

local function Median(list)
    local t = {}
    for i = 1, #list do t[i] = list[i] end
    table.sort(t)
    local n = #t
    if n == 0 then return nil end
    if n % 2 == 1 then return t[(n + 1) / 2] end
    return (t[n / 2] + t[n / 2 + 1]) / 2
end

-- Remember what the game charges: `total` copper for `qty` of itemID at `duration` (1..3).
function R.LearnDeposit(itemID, duration, qty, total)
    if type(total) ~= "number" or total < 0 or not qty or qty <= 0 or not duration then return end
    local dep = AF:RealmData().deposit
    local per = total / qty
    dep.items[itemID] = dep.items[itemID] or {}
    dep.items[itemID][duration] = per
    local vendor = select(11, GetInfo(itemID))
    if vendor and vendor > 0 and total > 0 then
        local list = dep.rates[duration]
        if not list then
            list = {}
            dep.rates[duration] = list
        end
        list[#list + 1] = per / vendor
        while #list > 15 do table.remove(list, 1) end
    end
end

function R.DepositRate(duration)
    local list = AF:RealmData().deposit.rates[duration]
    local m = list and Median(list)
    if m then return m, true end
    return DEFAULT_RATE[duration] or DEFAULT_RATE[2], false
end

-- Deposit for ONE unit of itemID at `duration`.
-- Returns copper, kind: "exact" (the game quoted it for this item), "measured" (vendor
-- price x the rate measured in game), "guess" (vendor price x the built-in rate), or
-- nil, "unknown" while the game hasn't loaded the item's vendor price yet.
function R.Deposit(itemID, duration)
    duration = duration or AF.settings.postDuration or 2
    local known = AF:RealmData().deposit.items[itemID]
    if known and known[duration] then return known[duration], "exact" end
    local vendor = select(11, GetInfo(itemID))
    if vendor == nil then
        if C_Item and C_Item.RequestLoadItemDataByID then C_Item.RequestLoadItemDataByID(itemID) end
        return nil, "unknown"
    end
    local rate, measured = R.DepositRate(duration)
    return vendor * rate, measured and "measured" or "guess" -- may be a fraction of a copper per unit
end

-- Ask the game what posting some common stackables would cost, to measure the rate.
-- Safe to call any time the auction house is open; errors are swallowed.
function R.Calibrate()
    local AH = C_AuctionHouse
    if not (AF.ahOpen and AH and AH.CalculateCommodityDeposit) then return end
    local got = 0
    for _, id in ipairs(PROBE_ITEMS) do
        local vendor = select(11, GetInfo(id))
        if vendor == nil then
            if C_Item and C_Item.RequestLoadItemDataByID then C_Item.RequestLoadItemDataByID(id) end
        elseif vendor > 0 then
            for duration = 1, 3 do
                local ok, total = pcall(AH.CalculateCommodityDeposit, id, duration, 200)
                if ok and type(total) == "number" and total > 0 then
                    R.LearnDeposit(id, duration, 200, total)
                    got = got + 1
                end
            end
        end
        if got >= 9 then break end
    end
    return got
end

function R.PrintDeposit()
    AF:Print("Listing deposits (paid when you post, returned only if it sells):")
    local names = { "2h", "8h", "24h" }
    for duration = 1, 3 do
        local rate, measured = R.DepositRate(duration)
        print(string.format("  %s: %.1f%% of the vendor price per unit  (%s)", names[duration], rate * 100,
            measured and "measured in game" or "built-in guess, not yet measured"))
    end
    local n = 0
    for _ in pairs(AF:RealmData().deposit.items) do n = n + 1 end
    print(string.format("  Exact deposits remembered for %d items. Pick an item in Sell to add it.", n))
    print(string.format("  Each flip counts %d lost deposit(s) as a cost (/flip set failPosts).", AF.settings.failPosts or 1))
end

-- The buying rule ----------------------------------------------------------------------

-- Your own limits, kept apart from the rule so the Deals list can show or hide them
-- and so they can be re-checked whenever your gold changes.
function R.ApplyBudget(v)
    local s = AF.settings
    v.budget = {}
    local gold = GetMoney and GetMoney() or 0
    local cost = v.cost or 0
    if cost > gold then
        v.budget[1] = { text = "costs more gold than you have" }
    elseif cost > gold * (s.maxItemShare or 0.25) then
        v.budget[1] = { text = string.format("costs %d%% of your gold (your limit is %d%% per buy)",
            math.floor(cost / math.max(1, gold) * 100 + 0.5), math.floor((s.maxItemShare or 0.25) * 100 + 0.5)) }
    end
    v.overBudget = #v.budget > 0
    return v
end

-- How much sits under the old price, and where the old price starts.
-- Single items: every auction counts, and more than a few means the price is falling.
-- Stackables: units count, and the limit is a share of what sells in a day, because a
-- cheap lot has to be bought out whole (anything left stays in front of your listing)
-- and then resold.
-- Returns units under, their total cost, the dearest of them, the first entry at the
-- old price, and the limit.
function R.UnderLine(d, entries)
    local s = AF.settings
    local line = d.ref * (s.holdShare or 0.9)
    local under, cost, top, nextEntry = 0, 0, nil, nil
    for i = 1, #entries do
        local e = entries[i]
        if e.unit < line then
            local n = math.max(1, e.qty or 1)
            under, cost, top = under + n, cost + n * e.unit, e.unit
        else
            nextEntry = e
            break
        end
    end
    local limit
    if d.single then
        limit = s.maxCheap or 3
    else
        limit = math.max(1, math.floor((d.sold or 0) * (s.bulkShare or 0.10)))
    end
    return under, cost, top, nextEntry, limit
end

-- The second rule's price limit for a single item: the most a listing may cost to pass with
-- the smaller discount. nil and the reason when the item doesn't qualify.
function R.SecondLine(d)
    local s = AF.settings
    if not s.secondRule then return nil end
    local need = s.secondSold or 10
    if (d.sold or 0) < need then return nil, string.format("%d sold in the last day, needs %d", d.sold or 0, need) end
    if not d.week then return nil, "no paid prices on file" end
    local share = 1 - (s.secondDiscount or 0.20)
    if d.week < d.ref then
        return d.week * share, string.format("buyers paid only %s in the %s", AF.FormatMoney(d.week), R.WeekText())
    end
    return d.ref * share, nil
end

-- One line on how solid a find is, or nil: a warning when it is thin, or which rule it passed.
function R.MarkText(v)
    if v.bulk or v.reset then return nil end
    if v.thin then
        local under = math.floor((v.weekUnder or 0) * 100 + 0.5)
        return string.format("|cffff9a33Thin:|r %s what buyers paid in the %s (%s)",
            under > 0 and ("only " .. under .. "% under") or "not under", R.WeekText(), AF.FormatMoney(v.week))
    end
    if v.second then
        return string.format("|cff1eff00%d%% rule:|r sells fast, and %d%% under what buyers paid in the %s",
            math.floor((AF.settings.secondDiscount or 0.20) * 100 + 0.5),
            math.floor((v.weekUnder or 0) * 100 + 0.5), R.WeekText())
    end
end

-- The most a listing may cost to be worth a closer look, whichever rule it falls under.
function R.DealLine(d, bulk)
    local s = AF.settings
    if bulk then return d.ref * (1 - (s.bulkDiscount or 0.20)) end
    return math.max(d.ref * (1 - (s.minDiscount or 0.25)), (R.SecondLine(d)) or 0)
end

-- entries: listings from OTHER sellers, cheapest first: { unit = copper for ONE, qty = how
-- many are available at that price }
-- Returns a verdict table:
--   rejected    true when a rule says no (see vetoes, each { text = "why" })
--   overBudget  true when only your own gold limits say no
--   bulk        true for a stackable: the buy is the whole cheap group, not one listing
--   buy, qty, cost      unit price (the average, for a group), units, total to pay
--   top                 (bulk) the dearest unit price in the group: buy everything up to it
--   ref, paid, sold     from the price file
--   next                unit price of the first listing still at the usual price
--   under, limit        how much sits under the usual price, and how much is allowed
--   week                average price paid over the last days, or nil
--   weekUnder           how far the price is under that (0.25 = 25%; negative = above it)
--   thin                passed the first rule, but isn't that far under what buyers paid:
--                       in the replay such finds made about half as much per gold spent
--   second              true when it was judged by the second rule
--   exit                the price to relist at
--   deposit, depositKind, depositCost   per-unit deposit and the part counted as a cost
--   profitUnit, profit, roi             after the AH cut and the deposit cost
--   cutoff              highest unit price at which this would still be a buy
function AF.Evaluate(itemID, entries, opts)
    local s = AF.settings
    local cut = s.cut or 0.05
    local v = { itemID = itemID, vetoes = {}, budget = {} }
    local function veto(text) v.vetoes[#v.vetoes + 1] = { text = text } end

    local d = R.Get(itemID)
    local low = entries and entries[1]
    local bulk = d ~= nil and not d.single
    v.bulk = bulk or nil
    if low then
        v.buy = low.unit
        v.qty = bulk and math.max(1, low.qty or 1) or 1
        v.cost = v.buy * v.qty
    end
    if not d then
        veto(R.HasData() and "the price file has no history for this item" or "no price file loaded")
        v.rejected = true
        return v
    end
    v.ref, v.paid, v.sold, v.stable, v.single = d.ref, d.paid, d.sold, d.stable, d.single

    if not R.Fresh() then
        veto("the price file is " .. R.AgeText() .. ": run the updater, then /reload")
    end
    if not bulk and not s.includeGear and R.IsGear(itemID) then
        veto("gear: versions with different stats share one price, and about 1 in 10 listed sells")
    end
    if not d.stable then
        veto("its lowest price moved around in the last 8 hours, so there is no usual price to compare with")
    end
    local minSold = bulk and (s.bulkMinSold or 100) or (s.minSold or 5)
    if (d.sold or 0) < minSold then
        veto(string.format("%d sold in the last day (needs %d)", d.sold or 0, minSold))
    end
    if not low then
        veto("no listings from other sellers")
        v.rejected = true
        return v
    end

    local discount = bulk and (s.bulkDiscount or 0.20) or (s.minDiscount or 0.25)
    local dealLine = d.ref * (1 - discount)
    local secondLine, secondWhy
    if not bulk then
        secondLine, secondWhy = R.SecondLine(d)
        if low.unit > dealLine and secondLine and low.unit <= secondLine then
            v.second, dealLine = true, secondLine
        end
        v.week = d.week
        if d.week then
            v.weekUnder = 1 - low.unit / d.week
            v.thin = not v.second and low.unit > d.week * (1 - discount) or nil
        end
    end
    local under, underCost, top, nextEntry, limit = R.UnderLine(d, entries)
    v.under, v.limit, v.next = under, limit, nextEntry and nextEntry.unit or nil

    if low.unit > dealLine then
        local pct = math.floor((1 - low.unit / d.ref) * 100 + 0.5)
        if pct > 0 then
            local more = ""
            if not bulk and secondWhy and low.unit <= d.ref * (1 - (s.secondDiscount or 0.20)) then
                more = string.format("; the %d%% rule doesn't apply: %s",
                    math.floor((s.secondDiscount or 0.20) * 100 + 0.5), secondWhy)
            end
            veto(string.format("cheapest is only %d%% under the usual price (needs %d%%)%s", pct,
                math.floor(discount * 100 + 0.5), more))
        else
            veto("nothing is listed under the usual price")
        end
    elseif not nextEntry then
        veto("every listing is under the usual price: nothing shows the old price still holds")
    elseif under > limit then
        if bulk then
            veto(string.format("%d units are under the usual price, more than %d%% of a day's sales (%d): too many to resell, so the price is falling",
                under, math.floor((s.bulkShare or 0.10) * 100 + 0.5), limit))
        else
            veto(string.format("%d listings are under the usual price: it is falling, not a one-off", under))
        end
    elseif v.second then
        local after = nextEntry.unit -- the next price up, whichever side of the 90% line it is on
        for i = 2, #entries do
            if entries[i].unit > low.unit then after = entries[i].unit break end
        end
        if after < d.ref * (s.secondHold or 0.95) then
            veto(string.format("at %d%% under, the next price has to be at %d%% of the usual price or more; it is at %d%%",
                math.floor((1 - low.unit / d.ref) * 100 + 0.5), math.floor((s.secondHold or 0.95) * 100 + 0.5),
                math.floor(after / d.ref * 100)))
        end
    end
    if v.thin and s.paidCheck then
        veto(string.format("only %d%% under what buyers paid in the %s (paidCheck needs %d%%)",
            math.max(0, math.floor(v.weekUnder * 100 + 0.5)), R.WeekText(), math.floor(discount * 100 + 0.5)))
    end

    -- A stackable is bought as the whole group under the old price: anything left
    -- behind would sit in front of your own listing.
    if bulk and under > 0 then
        v.qty, v.cost, v.top = under, underCost, top
        v.buy = underCost / under
    end

    -- What it can be relisted for: just under the next listing, never above the usual
    -- price, and never much above what buyers actually paid in the last day.
    local exit = d.ref
    if nextEntry then exit = math.min(exit, AF.Market.UndercutPrice(nextEntry.unit)) end
    if (d.paid or 0) > 0 then exit = math.min(exit, d.paid * 1.05) end
    exit = AF.Market.RoundPrice(exit)
    v.exit = exit

    -- Deposit: you get it back when the auction sells, so the cost is the postings that fail.
    local duration = (opts and opts.duration) or s.postDuration or 2
    local dep, kind = R.Deposit(itemID, duration)
    v.deposit, v.depositKind = dep or 0, kind
    v.depositCost = (dep or 0) * (s.failPosts or 1)

    v.profitUnit = exit * (1 - cut) - v.buy - v.depositCost
    v.profit = v.profitUnit * v.qty
    v.roi = v.buy > 0 and v.profitUnit / v.buy or 0
    if bulk then
        v.cutoff = top or 0
    else
        local roiCutoff = (exit * (1 - cut) - v.depositCost) / (1 + (s.minROI or 0.15))
        v.cutoff = math.max(0, math.min(dealLine, roiCutoff))
    end

    if v.profit < (s.minProfit or 0) then
        veto(string.format("profit %s after the cut and deposit is under your minimum %s",
            AF.FormatMoney(v.profit), AF.FormatMoney(s.minProfit or 0)))
    end
    if v.roi < (s.minROI or 0.15) then
        veto(string.format("return %d%% is under your minimum %d%%", math.floor(v.roi * 100 + 0.5),
            math.floor((s.minROI or 0.15) * 100 + 0.5)))
    end

    v.rejected = #v.vetoes > 0
    if bulk and v.rejected and s.resets then
        -- not a cheap group; is it a floor thin enough to buy out and relist higher?
        local r = R.EvaluateReset(itemID, entries, d, opts)
        if not r.rejected then return r end
        v.resetWhy = r.vetoes[1] and r.vetoes[1].text
    end
    R.ApplyBudget(v)
    return v
end

-- A reset: buy the whole floor of a stackable up to a gap in the listings, and relist it
-- just under the next price, above the usual price. Unlike the rules above it does not
-- buy anything cheap; it bets that the price stays up long enough to sell.
--
-- What this house's own history says about that bet (one day, 40 times a trade good's
-- floor jumped 15% or more after six steady hours): the price was still 10%+ up for the
-- next three hours about half the time, but while it was up, units sold at roughly a
-- fifth of the normal rate, and new listings arrive about twice as fast as things sell.
-- So only a small quantity can be sold before someone lists under you, which is why the
-- group is limited to a few percent of a day's sales (resetShare), and why the verdict
-- also carries what it costs if the stock has to go back out at the usual price.
--
-- Returns a verdict like AF.Evaluate's, with reset = true, raise (share above the usual
-- price) and worst (the result if it is sold back at the usual price).
function R.EvaluateReset(itemID, entries, d, opts)
    local s = AF.settings
    local cut = s.cut or 0.05
    local v = { itemID = itemID, vetoes = {}, budget = {}, bulk = true, reset = true,
                ref = d.ref, paid = d.paid, sold = d.sold, stable = d.stable, single = false }
    local function veto(text) v.vetoes[#v.vetoes + 1] = { text = text } end
    local low = entries and entries[1]
    if low then
        v.buy, v.qty = low.unit, math.max(1, low.qty or 1)
        v.cost = v.buy * v.qty
    end
    if not R.Fresh() then veto("the price file is " .. R.AgeText() .. ": run the updater, then /reload") end
    if not d.stable then veto("its price has been moving, so there is no usual price to raise it from") end
    if (d.sold or 0) < (s.bulkMinSold or 100) then
        veto(string.format("%d sold in the last day (needs %d)", d.sold or 0, s.bulkMinSold or 100))
    end
    if not low then veto("no listings from other sellers") end
    if #v.vetoes > 0 then
        v.rejected = true
        return v
    end

    local share = s.resetShare or 0.03
    local limit = math.max(1, math.floor((d.sold or 0) * share))
    local cap = d.ref * (1 + (s.resetMax or 0.30)) -- never plan to sell above this
    local duration = (opts and opts.duration) or s.postDuration or 2
    local dep, kind = R.Deposit(itemID, duration)
    local depCost = (dep or 0) * (s.failPosts or 1)
    v.limit = limit

    local best
    local qty, cost = 0, 0
    for i = 1, #entries do
        local e = entries[i]
        if e.unit >= cap then break end
        local n = math.max(1, e.qty or 1)
        qty, cost = qty + n, cost + n * e.unit
        if qty > limit then break end
        local nextEntry = entries[i + 1]
        local exit = cap
        if nextEntry then exit = math.min(cap, AF.Market.UndercutPrice(nextEntry.unit)) end
        exit = AF.Market.RoundPrice(exit)
        local avg = cost / qty
        local unitProfit = exit * (1 - cut) - avg - depCost
        local profit = unitProfit * qty
        if unitProfit / avg >= (s.minROI or 0.15) and profit >= (s.minProfit or 0)
            and (not best or profit > best.profit) then
            best = { qty = qty, cost = cost, avg = avg, top = e.unit, next = nextEntry and nextEntry.unit or nil,
                     exit = exit, unitProfit = unitProfit, profit = profit }
        end
    end
    if not best then
        local pct = tostring(math.floor(share * 1000 + 0.5) / 10)
        if (low.qty or 1) > limit then
            veto(string.format("the cheapest price alone has %d units, more than %s%% of a day's sales (%d): too many to resell above the usual price",
                low.qty or 1, pct, limit))
        else
            veto(string.format("no gap in the listings: buying up to %d units (%s%% of a day's sales) never leaves a next price that pays %d%% after the cut and deposit",
                limit, pct, math.floor((s.minROI or 0.15) * 100 + 0.5)))
        end
        v.rejected = true
        return v
    end

    v.qty, v.cost, v.buy, v.top, v.under = best.qty, best.cost, best.avg, best.top, best.qty
    v.next, v.exit, v.cutoff = best.next, best.exit, best.top
    v.deposit, v.depositKind, v.depositCost = dep or 0, kind, depCost
    v.profitUnit, v.profit, v.roi = best.unitProfit, best.profit, best.unitProfit / best.avg
    v.raise = best.exit / d.ref - 1
    -- if the price doesn't hold: one posting lost, then sold at the usual price
    v.worst = (math.min(d.ref, best.exit) * (1 - cut) - best.avg - math.max(depCost, dep or 0)) * best.qty
    v.rejected = false
    R.ApplyBudget(v)
    return v
end

-- Listings from a search result (Market.Search) as rule entries, yours left out.
function R.Entries(res)
    local entries = {}
    for _, r in ipairs(res and res.rows or {}) do
        if not r.mine then
            local qty = math.max(1, r.qty or 1)
            -- the game's price is per item in both kinds of result; qty is how many at that price
            entries[#entries + 1] = { unit = r.price, qty = qty, row = r, commodity = res.commodity and true or false }
        end
    end
    table.sort(entries, function(a, b) return a.unit < b.unit end)
    return entries
end

-- The live scan's watch lists ----------------------------------------------------------------
-- Every item the rule could ever say yes to, best prospects first: items you have already
-- made money on (most profit first), then items the hourly snapshot showed with a low
-- listing, then by price and sales.
--   kind "single" (default): one-per-listing items (recipes, bags, ...) for the Deals view
--   kind "bulk": stackable trade goods (ore, herbs, cloth, leather ...) for the Bulk view,
--                or every stackable when the "other stackables" box is ticked

-- noCap: skip the watchMax limit (the class sweeps cost the same however long the list is)
function R.Watchlist(kind, noCap)
    local s = AF.settings
    local d = _G.AuctionFlipperData
    local list = {}
    if not R.HasData() then return list end
    local bulk = kind == "bulk"
    local cut = s.cut or 0.05
    local discount = bulk and (s.bulkDiscount or 0.20) or (s.minDiscount or 0.25)
    local margin = (1 - cut) - (1 - discount)
    local minSold = bulk and (s.bulkMinSold or 100) or (s.minSold or 5)
    local gold = GetMoney and GetMoney() or 0
    local budget = gold * (s.maxItemShare or 0.25)
    local maxPrice = s.maxPrice or 0

    local wins = AF.Ledger and AF.Ledger.Winners() or {}
    for itemID, row in pairs(d.items) do
        local ref, sold = row[1], row[3]
        local added = false
        if row[6] == 1 and sold >= minSold and (row[7] == 1) ~= bulk then
            local group, classID = R.ItemType(itemID)
            local ok = classID ~= nil
            local isReset = false
            if bulk then
                -- the most a perfect find could make: the day's share, bought at the deal line
                local units = math.max(1, math.floor(sold * (s.bulkShare or 0.10)))
                if ok and not s.bulkAll and group ~= "tradegoods" then ok = false end
                -- a reset candidate: the floor (units within 5% of the lowest price) is thin
                -- enough to buy out; its listings are looked at every pass
                if ok and s.resets and row[9] and row[9] <= math.max(1, math.floor(sold * (s.resetShare or 0.03)))
                    and not (s.affordOnly and row[9] * row[4] > gold) then
                    isReset = true
                end
                if ok and not isReset and margin * ref * units < (s.minProfit or 0) then ok = false end
            else
                if ok and margin * ref < (s.minProfit or 0) then ok = false end
                if ok and not s.includeGear and (classID == 2 or classID == 4) then ok = false end
                if ok and s.itemTypes and s.itemTypes[group] == false then ok = false end
                -- a find is at most (1 - discount) x usual; skip what you couldn't buy even at half price
                if ok and s.affordOnly and ref * 0.5 > budget then ok = false end
                if ok and maxPrice > 0 and ref * 0.5 > maxPrice then ok = false end
            end
            if ok then
                local hot = row[4] <= R.DealLine(R.Get(itemID), bulk)
                added = true
                list[#list + 1] = { itemID = itemID, hot = hot, reset = isReset or nil, win = wins[itemID],
                    score = ref * (bulk and sold or math.min(sold, 24)) }
            end
        end
        -- a proven item is watched even on a slow day; the buying rule still has the last word
        if wins[itemID] and not added and (row[7] == 1) ~= bulk
            and (bulk or not s.itemTypes or s.itemTypes[(R.ItemType(itemID))] ~= false) then
            list[#list + 1] = { itemID = itemID, hot = false, win = wins[itemID], score = 0 }
        end
    end
    table.sort(list, function(a, b)
        if (a.win or 0) ~= (b.win or 0) then return (a.win or 0) > (b.win or 0) end
        if a.hot ~= b.hot then return a.hot end
        if a.score ~= b.score then return a.score > b.score end
        return a.itemID < b.itemID
    end)
    if not noCap then
        local max = s.watchMax or 500
        for i = #list, max + 1, -1 do list[i] = nil end
    end
    return list
end
