local ADDON, AF = ...
_G.AuctionFlipper = AF

AF.name = ADDON
AF.version = "0.5.3"

-- All money values are stored in copper (1g = 10000c).
AF.defaults = {
    cut = 0.05,             -- auction house cut taken from sales
    -- The buying rule (Reference.lua). Tested on this auction house's own price feed.
    minDiscount = 0.25,     -- a listing must be this far under the usual price to count
    holdShare = 0.90,       -- the NEXT listing must still be at least this share of the usual price
    maxCheap = 3,           -- more listings than this under the usual price = the price is falling
    minSold = 5,            -- units sold in the last day needed before an item is trusted
    -- The second buying rule: a smaller discount is enough on an item that sells faster, when
    -- the next listing is closer to the usual price and buyers really paid that much this week
    secondRule = true,
    secondDiscount = 0.20,  -- a listing must be this far under the usual price AND the paid price
    secondHold = 0.95,      -- the next listing must still be at least this share of the usual price
    secondSold = 10,        -- units sold in the last day
    paidCheck = false,      -- true: hide first-rule deals that aren't minDiscount under the paid price
    minProfit = 500,        -- minimum profit per buy after the cut and deposit (5 silver)
    minROI = 0.15,          -- minimum return on the gold spent (15%)
    failPosts = 1,          -- failed postings assumed per flip: that many deposits count as a cost
    maxItemShare = 0.25,    -- one buy may use at most this share of your gold
    maxDataHours = 3,       -- refuse to call anything a deal when the price file is older than this
    includeGear = false,    -- weapons/armor: random-stat versions share one price, few listings sell
    -- Bulk view: stackable trade goods bought as a whole cheap group
    bulkDiscount = 0.20,    -- the cheapest units must be this far under the usual price
    bulkShare = 0.10,       -- the cheap group may be at most this share of a day's sales
    bulkMinSold = 100,      -- units sold in the last day needed before a stackable is trusted
    bulkAll = false,        -- watch every stackable, not only trade goods
    -- Resets: buy a thin floor of a stackable and relist it above the usual price
    resets = false,         -- look for them in the Bulk view
    resetShare = 0.03,      -- the floor bought may be at most this share of a day's sales
    resetMax = 0.30,        -- never plan to sell more than this far above the usual price
    watchMax = 500,         -- most items the live scan cycles through
    findMinutes = 20,       -- a deal not re-seen for this long is dropped from the list
    resumeMinutes = 2,      -- reopen the auction house within this long and a running scan carries on (0 = off)
    maxPrice = 0,           -- hide deals above this buy price (0 = no limit)
    affordOnly = true,      -- hide deals over your per-buy limit or your gold
    tooltip = true,         -- add the usual price to item tooltips
    undercut = 100,         -- undercut amount in copper (never more than 1% of the price)
    undercutCheck = true,   -- watch your active auctions for undercuts while the AH is open
    undercutInterval = 60,  -- seconds between undercut checks (while the Flipper tab is open)
    postDuration = 2,       -- 1 = 2h, 2 = 8h, 3 = 24h (Forever's auction lengths)
    autoOpen = false,       -- open the Flipper tab whenever the auction house opens
    alertSound = true,      -- play a sound when the live scan finds a deal
    popup = false,          -- pop up big deals with a Buy button while a scan runs (Popup.lua)
    popupProfit = 10000,    -- the profit a deal needs to pop up (copper)
    ahScale = 1,            -- size of the auction house window (1 = normal)
    -- Crafts (Crafts.lua)
    craftInfo = true,       -- show craft cost and profit in the profession window
    craftOnlyProfit = false, -- Crafts view: hide what loses money
}

function AF:Print(...)
    print("|cff33ccffAuctionFlipper|r:", ...)
end

local function CopyDefaults(dst, src)
    for k, v in pairs(src) do
        if dst[k] == nil then dst[k] = v end
    end
end

function AF:RealmKey()
    local realm = (GetNormalizedRealmName and GetNormalizedRealmName()) or GetRealmName() or "unknown"
    return realm
end

function AF:InitDB()
    AuctionFlipperDB = AuctionFlipperDB or {}
    local db = AuctionFlipperDB
    db.settings = db.settings or {}
    CopyDefaults(db.settings, self.defaults)
    -- v2: auto-open now defaults to off (it used to default to on)
    if (db.version or 1) < 2 then
        db.settings.autoOpen = false
        db.version = 2
    end
    -- v3: "hide falling markets" became "hide rejected" (all safety checks)
    if db.version < 3 then
        db.settings.hideRejected = true
        db.settings.hideDeclining = nil
        db.version = 3
    end
    -- v4: minimums re-scaled for Forever's economy (most items sell for silver, not gold)
    if db.version < 4 then
        db.settings.affordOnly = true
        db.version = 4
    end
    -- v5: new pricing (hourly price file instead of TSM and scan history). Old tuning
    -- values and the per-item scan history are dropped; your tab and UI settings stay.
    if db.version < 5 then
        local s = db.settings
        s.minProfit, s.minROI, s.maxItemShare = self.defaults.minProfit, self.defaults.minROI, self.defaults.maxItemShare
        for _, k in ipairs({ "minProfitShare", "minProfitFloor", "minUnitProfit", "steepDrop", "minSamples",
            "historySize", "dataDays", "marketFlips", "vendorFlips", "useTSM", "tsmSource", "tsmMinSource",
            "tsmMaxItemID", "tsmSaleSource", "minSaleRate", "hideRejected", "keepLiquid", "maxDays", "targetDays",
            "sellShare", "tsmSaleAvgSource", "tsmSoldSource", "tsmHistSource", "tsmRecentSource" }) do
            s[k] = nil
        end
        for _, r in pairs(db.realms or {}) do
            r.items, r.lastScan = nil, nil
        end
        db.version = 5
    end
    -- rarity filter: which item qualities (0 poor .. 5 legendary) are shown
    if type(db.settings.rarity) ~= "table" then db.settings.rarity = {} end
    for q = 0, 5 do
        if db.settings.rarity[q] == nil then db.settings.rarity[q] = true end
    end
    -- item type filter (all on by default; keys match Reference.lua)
    if type(db.settings.itemTypes) ~= "table" then db.settings.itemTypes = {} end
    for _, key in ipairs({ "consumable", "tradegoods", "weapon", "armor", "recipe", "container", "gem", "other" }) do
        if db.settings.itemTypes[key] == nil then db.settings.itemTypes[key] = true end
    end
    db.realms = db.realms or {}
    self.db = db
    self.settings = db.settings
end

-- Everything saved for the auction house you use.
function AF:RealmData()
    local key = self:RealmKey()
    local r = self.db.realms[key]
    if not r then
        r = {}
        self.db.realms[key] = r
    end
    r.cost = r.cost or {}       -- legacy: what you paid for items bought before v0.2
    r.deposit = r.deposit or { items = {}, rates = {} } -- deposits the game has quoted us
    r.ledger = r.ledger or { lots = {}, posts = {}, seen = {}, finds = { found = 0, bought = 0, gone = 0 }, n = 0 }
    return r
end

function AF.FormatMoney(copper)
    if not copper then return "-" end
    local neg = copper < 0
    copper = math.abs(math.floor(copper + 0.5))
    local g = math.floor(copper / 10000)
    local s = math.floor((copper % 10000) / 100)
    local c = copper % 100
    local out
    if g > 0 then
        out = string.format("|cffffd700%d|rg |cffc7c7cf%02d|rs", g, s)
    elseif s > 0 then
        out = string.format("|cffc7c7cf%d|rs |cffeda55f%02d|rc", s, c)
    else
        out = string.format("|cffeda55f%d|rc", c)
    end
    return (neg and "-" or "") .. out
end

-- The same with coin icons. Every coin below the first is always shown with two digits, so
-- right-aligned prices line up coin under coin. size = icon size (default 14).
local COINS = {
    { 10000, "Gold" }, { 100, "Silver" }, { 1, "Copper" },
}
function AF.FormatCoins(copper, size)
    if not copper then return "-" end
    size = size or 14
    local left = math.abs(math.floor(copper + 0.5))
    local parts = {}
    for _, coin in ipairs(COINS) do
        local n = math.floor(left / coin[1])
        left = left - n * coin[1]
        if n > 0 or #parts > 0 or coin[1] == 1 then
            parts[#parts + 1] = string.format(#parts > 0 and "%02d|TInterface\\MoneyFrame\\UI-%sIcon:%d:%d:2:0|t"
                or "%d|TInterface\\MoneyFrame\\UI-%sIcon:%d:%d:2:0|t", n, coin[2], size, size)
        end
    end
    return (copper < 0 and "-" or "") .. table.concat(parts, "  ")
end

AF.events = {}
local frame = CreateFrame("Frame")
AF.eventFrame = frame

function AF:RegisterEvent(event, handler)
    self.events[event] = handler
    -- an unknown event name raises an error; don't let one bad name break loading
    pcall(frame.RegisterEvent, frame, event)
end

frame:SetScript("OnEvent", function(_, event, ...)
    local h = AF.events[event]
    if h then h(AF, ...) end
end)

AF:RegisterEvent("ADDON_LOADED", function(self, name)
    if name ~= ADDON then return end
    self:InitDB()
    if self.SetupTooltip then self:SetupTooltip() end
    self:Print("v" .. self.version .. " loaded. Type /flip to open, /flip help for commands.")
end)

AF:RegisterEvent("AUCTION_HOUSE_SHOW", function(self)
    self.ahOpen = true
    if self.OnAuctionHouseShow then self:OnAuctionHouseShow() end
end)

AF:RegisterEvent("AUCTION_HOUSE_CLOSED", function(self)
    self.ahOpen = false
    self.scanning = false
    if self.OnAuctionHouseClosed then self:OnAuctionHouseClosed() end
end)

-- Slash commands ---------------------------------------------------------

local GOLD = 10000
local numericSettings = {
    cut = { scale = 0.01, label = "AH cut (%)" },
    minDiscount = { scale = 0.01, label = "% under the usual price a listing must be" },
    holdShare = { scale = 0.01, label = "% of the usual price the next listing must still be at" },
    maxCheap = { scale = 1, label = "most listings allowed under the usual price" },
    minSold = { scale = 1, label = "units sold in the last day needed to trust an item" },
    secondDiscount = { scale = 0.01, label = "Second rule: % under both the usual and the paid price" },
    secondHold = { scale = 0.01, label = "Second rule: % of the usual price the next listing must still be at" },
    secondSold = { scale = 1, label = "Second rule: units sold in the last day" },
    bulkDiscount = { scale = 0.01, label = "Bulk: % under the usual price the cheapest units must be" },
    bulkShare = { scale = 0.01, label = "Bulk: cheap group may be at most this % of a day's sales" },
    bulkMinSold = { scale = 1, label = "Bulk: units sold in the last day needed to trust a stackable" },
    resetShare = { scale = 0.01, label = "Resets: floor bought may be at most this % of a day's sales" },
    resetMax = { scale = 0.01, label = "Resets: never plan to sell more than this % above the usual price" },
    minProfit = { scale = GOLD, label = "min profit per buy after cut and deposit (gold)" },
    popupProfit = { scale = GOLD, label = "profit a deal needs to appear in the popup (gold)" },
    minROI = { scale = 0.01, label = "min return on the gold spent (%)" },
    failPosts = { scale = 1, label = "failed postings assumed per flip (deposits counted as cost)" },
    maxItemShare = { scale = 0.01, label = "max % of your gold in one buy" },
    maxDataHours = { scale = 1, label = "price file older than this many hours = no deals" },
    watchMax = { scale = 1, label = "items the live scan cycles through" },
    findMinutes = { scale = 1, label = "minutes before an unconfirmed deal is dropped" },
    resumeMinutes = { scale = 1, label = "minutes a running scan is kept when you close the auction house (0 = off)" },
    maxPrice = { scale = GOLD, label = "max buy price (gold, 0 = none)" },
    undercut = { scale = 1, label = "undercut amount (copper)" },
    undercutInterval = { scale = 1, label = "seconds between undercut checks" },
    postDuration = { scale = 1, label = "post duration used for deposits and posting: 1=2h 2=8h 3=24h" },
}
local boolSettings = { "includeGear", "bulkAll", "resets", "tooltip", "autoOpen", "undercutCheck", "affordOnly",
    "alertSound", "craftInfo", "popup", "secondRule", "paidCheck" }

local function ShowConfig()
    local s = AF.settings
    AF:Print("Settings:")
    local keys = {}
    for key in pairs(numericSettings) do keys[#keys + 1] = key end
    table.sort(keys)
    for _, key in ipairs(keys) do
        local info = numericSettings[key]
        print(string.format("  %s = %s   (%s)", key, tostring((s[key] or 0) / info.scale), info.label))
    end
    for _, key in ipairs(boolSettings) do
        print(string.format("  %s = %s", key, tostring(s[key])))
    end
    print("  Change with: /flip set <name> <value>")
end

local function ShowHelp()
    AF:Print("Commands:")
    print("  /flip            open/close the Flipper tab (or a window if the AH is closed)")
    print("  /flip live       start or stop the live scan (auction house must be open)")
    print("  /flip bulk       open the Bulk view (cheap groups of trade goods)")
    print("  /flip crafts     open the Crafts view (what your recipes cost to make and what they earn)")
    print("  /flip scan       one full auction house scan (the game allows one every 15 minutes)")
    print("  /flip why <item> why an item is or isn't a deal right now (shift-click the item after typing /flip why)")
    print("  /flip data       how old the price file is and what it holds")
    print("  /flip deposit    what the addon knows about listing deposits")
    print("  /flip score      open the scorecard")
    print("  /flip score reset   clear the scorecard")
    print("  /flip check      check your active auctions for undercuts now")
    print("  /flip scale 1.2  make the auction house window bigger (0.6 to 1.6, 1 = normal)")
    print("  /flip config     show settings")
    print("  /flip set <name> <value>   change a setting")
end

SLASH_AUCTIONFLIPPER1 = "/flip"
SLASH_AUCTIONFLIPPER2 = "/af"
SlashCmdList["AUCTIONFLIPPER"] = function(raw)
    raw = (raw or ""):gsub("^%s+", ""):gsub("%s+$", "")
    local msg = raw:lower()
    local cmd, rest = msg:match("^(%S+)%s*(.*)$")
    local _, rawRest = raw:match("^(%S+)%s*(.*)$") -- same text, original case
    if not cmd or cmd == "" or cmd == "show" or cmd == "toggle" then
        AF:ToggleUI()
    elseif cmd == "live" then
        AF:ToggleLive()
    elseif cmd == "bulk" then
        AF:OpenView("bulk")
    elseif cmd == "crafts" or cmd == "craft" then
        AF:OpenView("crafts")
    elseif cmd == "why" then
        AF:Why(rawRest)
    elseif cmd == "scan" then
        AF:StartScan()
    elseif cmd == "data" then
        AF.Ref.PrintData()
    elseif cmd == "deposit" then
        AF.Ref.PrintDeposit()
    elseif cmd == "score" or cmd == "scorecard" then
        if rest == "reset" then
            AF.Ledger.Reset()
            AF:Print("Scorecard cleared.")
            if AF.RefreshUI then AF:RefreshUI() end
        else
            AF:OpenView("scorecard")
        end
    elseif cmd == "scale" then
        local n = tonumber(rest)
        if not n then
            AF:Print("Auction house size is " .. (AF.settings.ahScale or 1) .. ". Use /flip scale 1.2 (0.6 to 1.6).")
        else
            AF:SetAHScale(n)
        end
    elseif cmd == "config" then
        ShowConfig()
    elseif cmd == "check" then
        AF.Market.CheckUndercuts(true)
    elseif cmd == "set" then
        local key, value
        for k in pairs(numericSettings) do
            if rest:match("^" .. k:lower() .. "%s") then key = k end
        end
        for _, k in ipairs(boolSettings) do
            if rest:match("^" .. k:lower() .. "%s") then key = k end
        end
        if not key then
            AF:Print("Unknown setting. Try /flip config")
            return
        end
        value = rawRest:match("^%S+%s+(%S+)$")
        if not value then AF:Print("Missing value") return end
        if numericSettings[key] then
            local n = tonumber(value)
            if not n then AF:Print("Value must be a number") return end
            AF.settings[key] = n * numericSettings[key].scale
        else
            AF.settings[key] = (value == "true" or value == "on" or value == "1" or value == "yes")
        end
        AF:Print(key .. " updated.")
        if AF.Reanalyze then AF:Reanalyze() end
    else
        ShowHelp()
    end
end
