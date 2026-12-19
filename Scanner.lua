local ADDON, AF = ...
local R = AF.Ref

-- Finding deals: the live scan (one watched item after another, all the time) and the
-- full scan (the whole auction house at once, which the game allows every 15 minutes).
-- Both hand each item's listings to the same rule (AF.Evaluate in Reference.lua).
-- Nothing here buys anything: a find is only shown, and you click to buy.

local PET_CAGE_ID = 82800
local BATCH = 1500 -- listings processed per frame so the game never hangs

local GetInfo = (C_Item and C_Item.GetItemInfo) or GetItemInfo

AF.deals = {}   -- what the Deals view shows (filtered, sorted)
AF.bulkDeals = {} -- what the Bulk view shows: cheap groups of stackables
AF.finds = {}   -- [itemID] = every current find, before filters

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
AF.IsGear = R.IsGear

-- Judging one item's listings ------------------------------------------------------

-- Runs the rule on an item's listings and keeps the Deals list in step.
-- entries: other sellers' listings, cheapest first ({ unit, qty }).
-- Returns the verdict and whether this is a NEW find.
function AF:Consider(itemID, entries, source)
    local v = AF.Evaluate(itemID, entries)
    local old = self.finds[itemID]
    local finds = self:RealmData().ledger.finds
    if v.rejected then
        if old then
            self.finds[itemID] = nil
            -- it was a deal a moment ago and now it isn't: someone bought it (or we did)
            if not old.bought then finds.gone = (finds.gone or 0) + 1 end
            self.findsDirty = true
        end
        return v, false
    end
    local now = time()
    local isNew = not old or math.abs((old.buy or 0) - v.buy) > 0.5
    v.found = (old and not isNew) and old.found or now
    v.bought = (old and not isNew) and old.bought or nil
    v.seen = now
    v.source = source
    self.finds[itemID] = v
    self.findsDirty = true
    if isNew then finds.found = (finds.found or 0) + 1 end
    return v, isNew
end

-- Chat line and sound for a new find, but only for one the lists will actually show:
-- a find your filters hide stays quiet and is counted in the status line instead.
function AF:AlertFind(v)
    if not self:FindShown(v) then return end
    local _, link = GetInfo(v.itemID)
    local over = v.overBudget and "  |cffff9a33(over your per-buy limit)|r" or ""
    if v.reset then
        self:Print(string.format("|cffffd100Reset:|r buy %d x %s for %s and relist at %s each (+%d%% over the usual %s)  est. profit %s if it sells, %s if it has to go back at the usual price%s",
            v.qty, link or ("item " .. v.itemID), AF.FormatMoney(v.cost), AF.FormatMoney(v.exit),
            math.floor((v.raise or 0) * 100 + 0.5), AF.FormatMoney(v.ref), AF.FormatMoney(v.profit),
            AF.FormatMoney(v.worst or 0), over))
    elseif v.bulk then
        self:Print(string.format("|cff1eff00Bulk deal:|r %d x %s for %s (%s each, usual %s, next listing %s)  est. profit %s after cut and deposit%s",
            v.qty, link or ("item " .. v.itemID), AF.FormatMoney(v.cost), AF.FormatMoney(v.buy), AF.FormatMoney(v.ref),
            AF.FormatMoney(v.next), AF.FormatMoney(v.profit), over))
    else
        self:Print(string.format("|cff1eff00Deal:|r %s at %s (usual %s, next listing %s)  est. profit %s after cut and deposit%s",
            link or ("item " .. v.itemID), AF.FormatMoney(v.buy), AF.FormatMoney(v.ref), AF.FormatMoney(v.next),
            AF.FormatMoney(v.profit), over))
    end
    if self.settings.alertSound and not v.overBudget then
        local sound = SOUNDKIT and (SOUNDKIT.AUCTION_WINDOW_OPEN or SOUNDKIT.IG_MAINMENU_OPTION_CHECKBOX_ON)
        if sound and PlaySound then PlaySound(sound) end
    end
end

-- Turning finds into the list on screen ---------------------------------------------
-- Re-runnable at any time: the filters are read from settings each time.

-- Would this find be on screen with the current filters? Returns true, or false and
-- which filter hides it ("budget", "price", "rarity" or "type"). The chat alert and the
-- lists both go by this, so they can't disagree.
function AF:FindShown(v)
    local s = self.settings
    if not v.bulk then
        -- cheap groups of stackables (Bulk view) are only filtered by your gold limit
        local group = R.ItemType(v.itemID)
        if not PassesRarity(s, v.itemID) then return false, "rarity" end
        if s.itemTypes and s.itemTypes[group] == false then return false, "type" end
        if (s.maxPrice or 0) > 0 and (v.cost or 0) > s.maxPrice then return false, "price" end
    end
    if s.affordOnly and v.overBudget then return false, "budget" end
    return true
end

local HIDDEN_ORDER = { "price", "budget", "rarity", "type" }
local HIDDEN_LABEL = {
    price = "over your max price", budget = "over your gold limit",
    rarity = "a rarity you unticked", type = "an item type you unticked",
}

-- "2 hidden by your filters: 1 over your max price, 1 over your gold limit", or "".
function AF:HiddenText(hidden)
    hidden = hidden or self.hidden or {}
    local n, parts = 0, {}
    for _, key in ipairs(HIDDEN_ORDER) do
        if (hidden[key] or 0) > 0 then
            n = n + hidden[key]
            parts[#parts + 1] = hidden[key] .. " " .. HIDDEN_LABEL[key]
        end
    end
    if n == 0 then return "" end
    return string.format("|cffff9a33%d deal%s hidden by your filters|r (%s)", n, n == 1 and "" or "s", table.concat(parts, ", "))
end

function AF:Reanalyze()
    local s = self.settings
    local deals, bulk = {}, {}
    local now = time()
    local maxAge = (s.findMinutes or 20) * 60
    local hidden, hiddenBulk = {}, {}
    for itemID, v in pairs(self.finds) do
        if now - (v.seen or 0) > maxAge then
            self.finds[itemID] = nil -- not confirmed for a while: don't show stale prices
        else
            local shown, why = self:FindShown(v)
            if shown then
                local list = v.bulk and bulk or deals
                list[#list + 1] = v
            else
                local t = v.bulk and hiddenBulk or hidden
                t[why] = (t[why] or 0) + 1
            end
        end
    end
    local function byProfit(a, b)
        if a.profit ~= b.profit then return a.profit > b.profit end
        return a.itemID < b.itemID
    end
    table.sort(deals, byProfit)
    table.sort(bulk, byProfit)
    self.deals, self.bulkDeals = deals, bulk
    self.hidden, self.hiddenBulkBy = hidden, hiddenBulk
    self.hiddenBudget, self.hiddenBulk = hidden.budget or 0, hiddenBulk.budget or 0
    self.findsDirty = false
    self:UpdateStatus()
    if self.RefreshUI then self:RefreshUI() end
end

function AF:UpdateStatus()
    local parts = {}
    local live = self.live
    if self.scanning then return end -- the full scan writes its own progress
    if live and live.running then
        if live.paused then
            parts[#parts + 1] = "|cffffd100Live scan paused|r (" .. live.paused .. ")"
        else
            parts[#parts + 1] = string.format("|cff1eff00%s|r pass %d: %s%s",
                live.kind == "bulk" and "Trade goods scan" or "Live scan", live.pass, live.note or "starting",
                live.lastPass and string.format(" (last pass took %ds)", math.floor(live.lastPass + 0.5)) or "")
        end
    elseif not R.HasData() then
        parts[#parts + 1] = "No price file yet"
    elseif not R.Fresh() then
        parts[#parts + 1] = "Price file too old to trust"
    else
        parts[#parts + 1] = "Press Start live scan (or Scan AH for one full sweep)"
    end
    parts[#parts + 1] = string.format("%d deal%s", #self.deals, #self.deals == 1 and "" or "s")
    if #self.bulkDeals > 0 then parts[#parts + 1] = #self.bulkDeals .. " bulk" end
    local hiddenText = self:HiddenText()
    if hiddenText ~= "" then parts[#parts + 1] = hiddenText end
    parts[#parts + 1] = R.SourceText()
    self:SetStatus(table.concat(parts, "  -  "))
end

-- Live scan ----------------------------------------------------------------------------
-- Searches the watch list one item at a time through the same throttled queue as
-- everything else, and only when that queue is idle, so your own lookups always go first.

-- live.kind is "single" (Deals: one-per-listing items) or "bulk" (Bulk: stackable trade goods).
AF.live = { running = false, list = {}, pass = 0, kind = "single" }

local function LiveBlocked()
    local M = AF.Market
    if not AF.ahOpen then return "auction house closed" end
    if not (AF.tabPanel and AF.tabPanel:IsShown()) then return "open the Flipper tab to continue" end
    local p = M.pending
    if p and p.state ~= "done" and p.state ~= "failed" then return "finishing your purchase" end
    -- while you are looking at an item to buy, nothing competes with your lookup or purchase
    local buy = AF.tabPanel.currentView == "buy" and AF.tabPanel.views.buy
    if buy and buy.target then return "while you are in Buy" end
    return nil
end

local function ClassName(classID)
    local get = (C_Item and C_Item.GetItemClassInfo) or GetItemClassInfo
    local name = get and get(classID)
    return name or ("class " .. tostring(classID))
end

-- Lays out one pass over the watch list.
-- Fast path: one browse per item class lists the lowest price of everything in it, a
-- page of ~50 items per request, and then only the items that are low enough get their
-- own lookup. A class is browsed only when that takes fewer requests than looking its
-- watched items up one by one. Without the browse calls, everything goes one by one.
function AF:LivePlan()
    local live = self.live
    local M = AF.Market
    -- with class sweeps the whole list is watched; one by one, only the best watchMax
    local list = R.Watchlist(live.kind, M.CanBrowse())
    live.list = list
    live.pass = live.pass + 1
    live.passStart = GetTime()
    live.requests = 0

    local todo, watched, byClass, order = {}, {}, {}, {}
    live.always = {} -- looked up every pass whatever its lowest price (reset candidates)
    for _, e in ipairs(list) do
        watched[e.itemID] = true
        if e.reset then live.always[e.itemID] = true end
        local _, classID = R.ItemType(e.itemID)
        local group = byClass[classID]
        if not group then
            group = {}
            byClass[classID] = group
            order[#order + 1] = classID
        end
        group[#group + 1] = e.itemID
    end
    -- what is on screen is always re-checked, even if it has left the watch list
    for itemID, v in pairs(self.finds) do
        if not watched[itemID] and (v.bulk and true or false) == (live.kind == "bulk") then
            todo[#todo + 1] = { itemID = itemID, cand = true }
        end
    end
    table.sort(order, function(a, b)
        if #byClass[a] ~= #byClass[b] then return #byClass[a] > #byClass[b] end
        return a < b
    end)
    local counts = M.CanBrowse() and R.ClassCounts() or nil
    for _, classID in ipairs(order) do
        local items = byClass[classID]
        local known = counts and (counts[classID] or 0) or 0
        if counts and math.ceil(known / M.BROWSE_PAGE) + 1 < #items then
            todo[#todo + 1] = { browse = true, classID = classID, items = items, known = known }
        else
            for _, itemID in ipairs(items) do todo[#todo + 1] = { itemID = itemID } end
        end
    end
    live.todo = todo
end

-- A class has been browsed: queue a lookup for everything in it that is low enough.
function AF:LiveSwept(job, prices, rows, why)
    local live = self.live
    local M = AF.Market
    local s = self.settings
    if not prices and why == "interrupted" then
        -- another lookup needed the game's browse list: nothing is wrong, do this class again
        table.insert(live.todo, 1, job)
        return
    end
    local function fallback(why)
        if not M.browseBroken then
            M.browseBroken = true
            self:Print("The fast sweep " .. why .. ", so the scan goes item by item from here on (slower, same results).")
        end
        for i = #job.items, 1, -1 do table.insert(live.todo, 1, { itemID = job.items[i] }) end
    end
    if not prices then return fallback("got no answer from the game") end
    if rows == 0 and job.known >= 20 then return fallback("came back empty") end

    local discount = live.kind == "bulk" and (s.bulkDiscount or 0.20) or (s.minDiscount or 0.25)
    local ahead, probes = {}, {}
    for _, itemID in ipairs(job.items) do
        local price, d = prices[itemID], R.Get(itemID)
        if self.finds[itemID] or (price and live.always and live.always[itemID])
            or (price and d and price <= d.ref * (1 - discount)) then
            ahead[#ahead + 1] = { itemID = itemID, cand = true }
        elseif price and not M.browseChecked and #probes < 3 then
            -- once per session: look a few ordinary items up directly to make sure the
            -- browse prices mean what we think they mean
            probes[#probes + 1] = { itemID = itemID, cand = true, probe = price }
        end
    end
    if #probes > 0 then
        M.browseChecked = true
        live.probe = { n = 0, bad = 0, want = #probes }
        for _, p in ipairs(probes) do ahead[#ahead + 1] = p end
    end
    for i = #ahead, 1, -1 do table.insert(live.todo, 1, ahead[i]) end
end

-- Compares one browse price with the item's real cheapest listing.
function AF:LiveProbe(job, res)
    local live = self.live
    local p = live.probe
    if not p then return end
    local lowest = res.rows[1] and res.rows[1].price
    p.n = p.n + 1
    if not lowest or math.abs(lowest - job.probe) > job.probe * 0.02 then p.bad = p.bad + 1 end
    if p.n >= p.want then
        live.probe = nil
        if p.bad >= math.min(2, p.want) then
            AF.Market.browseBroken = true
            self:Print("The fast sweep's prices didn't match the real listings, so the scan goes item by item from here on (slower, same results).")
            live.todo = {} -- start the pass again, one by one
        end
    end
end

function AF:LiveStep()
    local live = self.live
    if not live.running then return end
    local M = AF.Market
    local token = live.token
    local function again(delay)
        C_Timer.After(delay, function()
            if live.running and live.token == token then AF:LiveStep() end
        end)
    end

    local blocked = LiveBlocked()
    if blocked then
        if live.paused ~= blocked then
            live.paused = blocked
            self:UpdateStatus()
        end
        if not self.ahOpen then self:StopLive(true) return end
        return again(1)
    end
    if live.paused then
        live.paused = nil
        self:UpdateStatus()
    end
    if M.Busy() then return again(0.2) end

    if not live.todo or #live.todo == 0 then
        if live.todo and live.passStart then live.lastPass = GetTime() - live.passStart end
        -- a new pass: rebuilt so gold, filters and a fresher price file are picked up
        self:LivePlan()
        if #live.todo == 0 then
            self:StopLive(true)
            self:Print("Scan stopped: nothing to watch with the current filters and gold.")
            return
        end
    end

    local job = table.remove(live.todo, 1)
    live.requests = (live.requests or 0) + 1
    live.current = job -- so a scan put on hold mid-request can do this one again
    if job.browse then
        live.note = "sweeping " .. ClassName(job.classID)
        self:UpdateStatus()
        M.Browse(job.classID, function(prices, rows, why)
            if not (live.running and live.token == token) then return end
            live.current = nil
            self:LiveSwept(job, prices, rows, why)
            again(0)
        end)
        return
    end

    local note = job.cand and "checking a low price" or string.format("one by one, %d to go", #live.todo + 1)
    if note ~= live.note and (job.cand or #live.todo % 5 == 0 or not live.note or not live.note:find("^one by one")) then
        live.note = note
        self:UpdateStatus()
    end
    M.Search(job.itemID, function(res)
        if not (live.running and live.token == token) then return end
        live.current = nil
        if res then
            if job.probe then self:LiveProbe(job, res) end
            local v, isNew = AF:Consider(job.itemID, R.Entries(res), "live")
            if isNew then AF:AlertFind(v) end
        end
        if AF.findsDirty then AF:Reanalyze() end
        again(0)
    end)
end

-- resume (optional): a scan put on hold by AF:HoldLive, to carry on from where it was
function AF:StartLive(kind, resume)
    kind = kind or "single"
    if self.live.running then
        if self.live.kind == kind then return end
        self:StopLive(true) -- switching between the two lists
    end
    if not self.ahOpen then
        self:Print("Open the auction house first.")
        return
    end
    if not R.HasData() then
        self:Print("No price file. Run tools\\update_prices.py on your PC, then /reload.")
        return
    end
    if not R.Fresh() then
        self:Print("The price file is " .. R.AgeText() .. ". Run tools\\update_prices.py, then /reload. "
            .. "Old prices are how gold gets lost, so the scan won't run on them.")
        return
    end
    local list = R.Watchlist(kind, AF.Market.CanBrowse())
    if #list == 0 then
        if kind == "bulk" then
            self:Print("Nothing to watch: no stackable trade good in the price file has a steady price and enough daily sales.")
        else
            self:Print("Nothing to watch: no item passes the filters at your current gold. "
                .. "Untick \"Only what I can afford\" to see what more gold would allow.")
        end
        return
    end
    local live = self.live
    live.running, live.list, live.pass, live.paused, live.kind = true, list, 0, nil, kind
    live.todo, live.note, live.lastPass, live.probe, live.current = nil, nil, nil, nil, nil
    live.token = (live.token or 0) + 1
    local name = kind == "bulk" and "Trade goods scan" or "Live scan"
    if resume and resume.todo and #resume.todo > 0 then
        -- carry on with what was left of the pass
        live.todo, live.pass, live.lastPass = resume.todo, resume.pass or 1, resume.lastPass
        live.passStart = nil -- this pass was interrupted, so its time isn't worth reporting
        live.always = {}
        for _, e in ipairs(list) do
            if e.reset then live.always[e.itemID] = true end
        end
        self:Print(string.format("%s picked up where it left off (pass %d).", name, live.pass))
    else
        self:Print(string.format("%s started: watching %d items%s.", name, #list,
            AF.Market.CanBrowse() and ", a whole item class per sweep" or ", one by one"))
    end
    self:UpdateStatus()
    if self.RefreshUI then self:RefreshUI() end
    self:LiveStep()
end

-- The auction house is closing with a scan running: keep its place for a short while
-- (a trip to the mailbox), so reopening carries on instead of starting over.
function AF:HoldLive()
    local live = self.live
    if not live.running then return end
    local todo = live.todo or {}
    if live.current then table.insert(todo, 1, live.current) end -- redo what was in flight
    self.liveHold = {
        kind = live.kind, todo = todo, pass = live.pass, lastPass = live.lastPass, at = GetTime(),
        tab = self.tabPanel and self.tabPanel:IsShown() or false,
        view = self.tabPanel and self.tabPanel.currentView or "deals",
    }
    local minutes = self.settings.resumeMinutes or 2
    if minutes > 0 then
        self:Print(string.format("%s on hold: reopen the auction house within %s minute%s and it carries on.",
            live.kind == "bulk" and "Trade goods scan" or "Live scan", tostring(minutes), minutes == 1 and "" or "s"))
    end
end

-- The auction house is open again: carry on if it was closed only briefly.
function AF:ResumeLive()
    local hold = self.liveHold
    self.liveHold = nil
    if not hold then return end
    if GetTime() - hold.at > (self.settings.resumeMinutes or 2) * 60 then return end
    -- a moment's wait so the auction house finishes selecting its own first tab
    C_Timer.After(0.3, function()
        if not AF.ahOpen or AF.live.running then return end
        if hold.tab then
            AF:ShowTab()
            AF.tabPanel:ShowView(hold.view == "buy" and (hold.kind == "bulk" and "bulk" or "deals") or hold.view)
        end
        AF:StartLive(hold.kind, hold)
    end)
end

function AF:StopLive(quiet)
    local live = self.live
    if not live.running then return end
    live.running, live.paused = false, nil
    live.token = (live.token or 0) + 1
    if not quiet then self:Print((live.kind == "bulk" and "Trade goods scan" or "Live scan") .. " stopped.") end
    self:UpdateStatus()
    if self.RefreshUI then self:RefreshUI() end
end

-- Starts the scan of `kind`, or stops it if that one is already running.
function AF:ToggleLive(kind)
    kind = kind or "single"
    if self.live.running and self.live.kind == kind then self:StopLive() else self:StartLive(kind) end
end

-- "Why isn't this a deal?" ------------------------------------------------------------------
-- /flip why <shift-click an item>: what the price file says about it, its live listings,
-- and every reason the rule says no (or the sum if it says yes). Changes nothing.

function AF:Why(text)
    local itemID = tonumber(text) or tonumber((text or ""):match("item:(%d+)"))
    if not itemID then
        self:Print("Usage: /flip why, then shift-click an item (or type its item id).")
        return
    end
    local fm = AF.FormatMoney
    local name, link = GetInfo(itemID)
    self:Print("Checking " .. (link or name or ("item " .. itemID)) .. ":")
    local d = R.Get(itemID)
    if not d then
        print("  The price file has nothing for it (it wasn't listed at the last hourly update).")
        return
    end
    print(string.format("  Price file (%s): usual price %s, %s; buyers paid %s; %d sold in the last day.", R.AgeText(), fm(d.ref),
        d.stable and "steady over the last 8 hours" or "|cffff9a33not steady over the last 8 hours|r",
        (d.paid or 0) > 0 and (fm(d.paid) .. " on average") or "nothing", d.sold or 0))
    if not self.ahOpen then
        print("  Open the auction house to check its live listings.")
        return
    end
    AF.Market.Search(itemID, function(res)
        if not res then
            print("  The game didn't answer the search.")
            return
        end
        local entries = R.Entries(res)
        print(string.format("  Live: %d price%s from other sellers%s.", #entries, #entries == 1 and "" or "s",
            (res.variants or 0) > 1 and (", across " .. res.variants .. " versions of the item") or ""))
        for i = 1, math.min(4, #entries) do
            local e = entries[i]
            local version = (res.variants or 0) > 1 and e.row and e.row.link and e.row.link:match("%[(.-)%]")
            print(string.format("    %s  x%d%s", fm(e.unit), e.qty, version and ("  " .. version) or ""))
        end
        local v = AF.Evaluate(itemID, entries)
        if v.rejected then
            for _, x in ipairs(v.vetoes) do print("  |cffff4040No:|r " .. x.text) end
            if v.resetWhy then print("  |cffff4040Not a reset either:|r " .. v.resetWhy) end
        elseif v.reset then
            print(string.format("  |cffffd100Reset:|r buy all %d for %s, relist at %s each (+%d%% over usual): %s if it sells, %s if it goes back at the usual price.",
                v.qty, fm(v.cost), fm(v.exit), math.floor((v.raise or 0) * 100 + 0.5), fm(v.profit), fm(v.worst or 0)))
        else
            print(string.format("  |cff1eff00Yes:|r buy %s for %s, relist at %s each: profit %s (%d%%) after the cut and deposit.",
                v.bulk and ("all " .. v.qty) or "the cheapest", fm(v.cost), fm(v.exit), fm(v.profit),
                math.floor((v.roi or 0) * 100 + 0.5)))
        end
        for _, b in ipairs(v.budget or {}) do print("  |cffff9a33Your limit:|r " .. b.text) end
    end)
end

-- Full scan ------------------------------------------------------------------------------

function AF:StartScan()
    if not self.ahOpen then
        self:Print("Open the auction house first.")
        return
    end
    if not (C_AuctionHouse and C_AuctionHouse.ReplicateItems) then
        self:Print("This client has no full-scan API (C_AuctionHouse.ReplicateItems). Use the live scan.")
        return
    end
    if self.scanning then
        self:Print("A scan is already running.")
        return
    end
    if not R.Fresh() then
        self:Print("The price file is " .. R.AgeText() .. ". Run tools\\update_prices.py, then /reload.")
        return
    end
    self.scanning = true
    self.scanStarted = GetTime()
    self:SetStatus("Requesting auction data...")
    -- The server rate-limits full scans (roughly one every 15 minutes).
    C_AuctionHouse.ReplicateItems()
    C_Timer.After(20, function()
        if AF.scanning and GetTime() - (AF.scanStarted or 0) >= 19 and not AF.scanReading then
            AF.scanning = false
            AF:Print("The full scan got no answer (the game allows one every 15 minutes). The live scan is not affected.")
            AF:UpdateStatus()
        end
    end)
end

AF:RegisterEvent("REPLICATE_ITEM_LIST_UPDATE", function(self)
    if not self.scanning or self.scanReading then return end
    self:ProcessReplicate()
end)

function AF:ProcessReplicate()
    local total = C_AuctionHouse.GetNumReplicateItems()
    if not total or total == 0 then
        self.scanning = false
        self:SetStatus("Scan returned no listings (still on cooldown?). Try again in a few minutes.")
        return
    end

    self.scanReading = true
    local byItem = {}
    local index = 0

    local function step()
        if not self.scanning then self.scanReading = false return end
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
            self.scanReading = false
            self:FinishScan(byItem, total)
        end
    end
    step()
end

local function ByUnit(a, b) return a.unit < b.unit end

function AF:FinishScan(byItem, totalListings)
    local items, found = 0, 0
    for itemID, entries in pairs(byItem) do
        items = items + 1
        -- only items the price file knows can ever pass, so skip the rest cheaply
        if R.Get(itemID) then
            table.sort(entries, ByUnit)
            local v, isNew = self:Consider(itemID, entries, "scan")
            if isNew then found = found + 1 end
        end
    end
    self.scanning = false
    self.lastScanTime = time()
    self:Reanalyze()
    self:Print(string.format("Scan done: %d listings, %d items, %d new deal%s. Your own listings are included in a full scan, so check each one in Buy.",
        totalListings, items, found, found == 1 and "" or "s"))
end

-- Item names and vendor prices arrive asynchronously; refresh once they do.
local refreshQueued = false
AF:RegisterEvent("GET_ITEM_INFO_RECEIVED", function(self)
    if not refreshQueued then
        refreshQueued = true
        C_Timer.After(0.5, function()
            refreshQueued = false
            if AF.RefreshUI then AF:RefreshUI() end
        end)
    end
end)
