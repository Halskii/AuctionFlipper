local ADDON, AF = ...
_G.AuctionFlipper = AF

AF.name = ADDON
AF.version = "0.1.0"

-- All money values are stored in copper (1g = 10000c).
AF.defaults = {
    cut = 0.05,             -- auction house cut taken from sales
    minProfit = 10000,      -- minimum profit per flip, at most (1g); scaled down for small bankrolls
    minProfitShare = 0.005, -- ...to 0.5% of your capital
    minProfitFloor = 100,   -- ...but never below 1 silver
    minUnitProfit = 50,     -- minimum profit per unit to count as a deal (50 copper)
    steepDrop = 0.20,       -- market this far below its 2-month average = falling, rejected
    minROI = 0.15,          -- minimum return on investment (15%)
    minSamples = 3,         -- scans of history needed before trusting a market value
    maxPrice = 0,           -- skip listings above this unit price (0 = no limit)
    historySize = 14,       -- scans kept per item
    includeGear = false,    -- weapons/armor vary by stats, so off by default
    marketFlips = true,     -- buy below market value, relist higher
    vendorFlips = true,     -- buy below vendor sell price
    tooltip = true,         -- add market info to item tooltips
    undercut = 100,         -- undercut amount in copper (never more than 1% of the price)
    undercutCheck = true,   -- watch your active auctions for undercuts while the AH is open
    undercutInterval = 60,  -- seconds between undercut checks (while the Flipper tab is open)
    postDuration = 2,       -- 1 = 2h, 2 = 8h, 3 = 24h (Forever's auction lengths)
    autoOpen = false,       -- open the Flipper tab whenever the auction house opens
    useTSM = true,          -- use TradeSkillMaster prices (needs TSM addon + desktop app)
    tsmSource = "DBMarket", -- TSM price source used as the market value
    tsmMinSource = "DBMinBuyout",       -- TSM price source used as "current lowest price" in quick mode
    tsmMaxItemID = 330000,  -- highest item ID checked by the TSM quick scan
    tsmSaleSource = "DBRegionSaleRate", -- TSM price source used to check an item actually sells
    minSaleRate = 0.05,     -- skip market flips whose TSM sale rate is below this (0 = off)
    ahScale = 1,            -- size of the auction house window (1 = normal)
    affordOnly = true,      -- Picks: apply your gold limits (untick to see what more gold would allow)
    hideRejected = true,    -- Picks: hide items that fail a safety check
    -- Capital protection (Picks, Buy view, Buyouts)
    maxItemShare = 0.20,    -- at most this share of your capital (gold + flip stock at cost) in one item
    keepLiquid = 0.50,      -- always keep this share of your capital as gold
    maxDays = 14,           -- reject anything expected to take longer than this to sell
    targetDays = 3,         -- buy at most this many days of your expected sales
    sellShare = 0.40,       -- share of an item's daily sales you expect to get (others sell too)
    tsmSaleAvgSource = "DBRegionSaleAvg", -- TSM price source for what items actually sell for
    tsmSoldSource = "DBRegionSoldPerDay", -- TSM price source for how many sell per day (Picks)
    tsmHistSource = "DBHistorical",       -- TSM price source for the long-run average (Picks)
    tsmRecentSource = "DBRecent",         -- TSM price source for the most recent value (Picks trend)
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
        if db.settings.minProfit == 100000 then db.settings.minProfit = 10000 end
        if db.settings.minUnitProfit == 1000 then db.settings.minUnitProfit = 50 end
        db.settings.affordOnly = true
        db.version = 4
    end
    -- rarity filter: which item qualities (0 poor .. 5 legendary) are shown
    if type(db.settings.rarity) ~= "table" then db.settings.rarity = {} end
    for q = 0, 5 do
        if db.settings.rarity[q] == nil then db.settings.rarity[q] = true end
    end
    -- Picks item type filter (all on by default; keys are the group names in Picks.lua)
    if type(db.settings.itemTypes) ~= "table" then db.settings.itemTypes = {} end
    for _, key in ipairs({ "consumable", "tradegoods", "weapon", "armor", "recipe", "container", "gem", "other" }) do
        if db.settings.itemTypes[key] == nil then db.settings.itemTypes[key] = true end
    end
    db.realms = db.realms or {}
    self.db = db
    self.settings = db.settings
end

function AF:RealmData()
    local key = self:RealmKey()
    local r = self.db.realms[key]
    if not r then
        r = { items = {}, lastScan = 0 }
        self.db.realms[key] = r
    end
    r.cost = r.cost or {} -- [itemID] = { qty, total } what you paid for items bought via the tab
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
    minProfit = { scale = GOLD, label = "min profit per flip (gold); scaled down to 0.5% of your capital, at least 1s" },
    minUnitProfit = { scale = GOLD, label = "min profit per unit to count as a deal (gold)" },
    steepDrop = { scale = 0.01, label = "% below its 2-month average that counts as falling" },
    minROI = { scale = 0.01, label = "min ROI (%)" },
    minSamples = { scale = 1, label = "min scans of history" },
    maxPrice = { scale = GOLD, label = "max unit price (gold, 0 = none)" },
    minSaleRate = { scale = 0.01, label = "min TSM sale rate (%), 0 = off" },
    tsmMaxItemID = { scale = 1, label = "highest item ID the quick scan checks" },
    undercut = { scale = 1, label = "undercut amount (copper)" },
    undercutInterval = { scale = 1, label = "seconds between undercut checks" },
    postDuration = { scale = 1, label = "default post duration: 1=2h 2=8h 3=24h" },
    maxItemShare = { scale = 0.01, label = "max % of your capital in one item" },
    keepLiquid = { scale = 0.01, label = "% of your capital always kept as gold" },
    maxDays = { scale = 1, label = "reject items slower than this many days to sell" },
    targetDays = { scale = 1, label = "buy at most this many days of your sales" },
    sellShare = { scale = 0.01, label = "% of an item's daily sales you expect to get" },
}
local boolSettings = { "includeGear", "marketFlips", "vendorFlips", "tooltip", "useTSM", "autoOpen", "undercutCheck",
    "hideRejected", "affordOnly" }
local stringSettings = { "tsmSource", "tsmSaleSource", "tsmMinSource", "tsmSoldSource", "tsmHistSource", "tsmRecentSource",
    "tsmSaleAvgSource" }

local function ShowConfig()
    local s = AF.settings
    AF:Print("Settings:")
    for key, info in pairs(numericSettings) do
        print(string.format("  %s = %s   (%s)", key, tostring(s[key] / info.scale), info.label))
    end
    for _, key in ipairs(boolSettings) do
        print(string.format("  %s = %s", key, tostring(s[key])))
    end
    for _, key in ipairs(stringSettings) do
        print(string.format("  %s = %s", key, tostring(s[key])))
    end
    print("  Change with: /flip set <name> <value>")
end

local function ShowHelp()
    AF:Print("Commands:")
    print("  /flip            open/close the Flipper tab (or a window if the AH is closed)")
    print("  /flip picks      suggested flips, ranked by sell speed, price stability, supply and margin")
    print("  /flip scan       full auction house scan (auction house must be open)")
    print("  /flip scale 1.2  make the auction house window bigger (0.6 to 1.6, 1 = normal)")
    print("  /flip config     show settings")
    print("  /flip check      check your active auctions for undercuts now")
    print("  /flip quick      instant deal list from TSM's data (no auction house scan needed)")
    print("  /flip tsm        check the TradeSkillMaster connection")
    print("  /flip set <name> <value>   change a setting")
    print("  /flip reset      wipe price history for this realm")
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
    elseif cmd == "picks" or cmd == "suggest" then
        AF:OpenPicks()
    elseif cmd == "scan" then
        AF:StartScan()
    elseif cmd == "scale" then
        local n = tonumber(rest)
        if not n then
            AF:Print("Auction house size is " .. (AF.settings.ahScale or 1) .. ". Use /flip scale 1.2 (0.6 to 1.6).")
        else
            AF:SetAHScale(n)
        end
    elseif cmd == "config" then
        ShowConfig()
    elseif cmd == "tsm" then
        AF:CheckTSM()
    elseif cmd == "check" then
        AF.Market.CheckUndercuts(true)
    elseif cmd == "quick" then
        AF:QuickScan(true)
    elseif cmd == "set" then
        local key, value
        for k in pairs(numericSettings) do
            if rest:match("^" .. k:lower() .. "%s") then key = k end
        end
        for _, k in ipairs(boolSettings) do
            if rest:match("^" .. k:lower() .. "%s") then key = k end
        end
        for _, k in ipairs(stringSettings) do
            if rest:match("^" .. k:lower() .. "%s") then key = k end
        end
        if not key then
            AF:Print("Unknown setting. Try /flip config")
            return
        end
        value = rawRest:match("^%S+%s+(%S+)$")
        if not value then AF:Print("Missing value") return end
        if tContains(stringSettings, key) then
            AF.settings[key] = value
        elseif numericSettings[key] then
            local n = tonumber(value)
            if not n then AF:Print("Value must be a number") return end
            AF.settings[key] = n * numericSettings[key].scale
        else
            AF.settings[key] = (value == "true" or value == "on" or value == "1" or value == "yes")
        end
        AF:Print(key .. " updated. Re-analyzing last scan.")
        if AF.lastScan then
            for _, a in pairs(AF.lastScan.agg) do a.tsm = nil end -- TSM source may have changed
        end
        if AF.Reanalyze then AF:Reanalyze() end
    elseif cmd == "reset" then
        AF:RealmData().items = {}
        AF.deals = {}
        AF.allDeals = {}
        AF.picks = nil
        AF.picksAll = nil
        AF.lastScan = nil
        if AF.RefreshUI then AF:RefreshUI() end
        AF:Print("Price history cleared for this realm.")
    else
        ShowHelp()
    end
end
