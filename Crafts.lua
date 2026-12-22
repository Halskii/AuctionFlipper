local ADDON, AF = ...
local R, M = AF.Ref, AF.Market

-- Crafting: what each recipe costs to make at auction house prices, and what is left
-- after selling the result.
--
--   recipes   read from the profession window (the game only lists them while it is open)
--             and saved per character, so each profession has to be opened once
--   prices    every time the auction house opens, the listings of every material (and of
--             the crafted items) are looked up one after another in the background; until
--             then, or for anything not looked up, the hourly price file is used
--   vendors   what a vendor charges is remembered when you visit one, and used when it is
--             cheaper than the auction house
--
-- A material's cost is what the needed quantity costs walking up the listings, so one
-- cheap unit in front doesn't make the whole craft look cheap.

local C = {}
AF.Craft = C

local GetInfo = (C_Item and C_Item.GetItemInfo) or GetItemInfo
local LIVE_MAX_AGE = 3600 -- a live lookup older than this gives way to a newer price file
local KEEP_ROWS = 12      -- price steps remembered per item

-- Saved data -------------------------------------------------------------------------

local function CharKey() return (UnitName and UnitName("player")) or "unknown" end

-- { [profession] = { name, t, recipes = { [recipeID] = recipe } } } for this character
function C.Book()
    local realm = AF:RealmData()
    realm.crafts = realm.crafts or {}
    local key = CharKey()
    realm.crafts[key] = realm.crafts[key] or {}
    return realm.crafts[key]
end

local function LivePrices()
    local realm = AF:RealmData()
    realm.craftPrices = realm.craftPrices or {}
    return realm.craftPrices
end

local function VendorPrices()
    AF.db.vendor = AF.db.vendor or {}
    return AF.db.vendor
end

-- Reading recipes ----------------------------------------------------------------------

-- recipe = { id, name, out = itemID or nil, n = how many it makes, prof,
--            mats = { { qty = 5, ids = { itemID, ... } } } }   (several ids = any one will do)
function C.ReadRecipe(recipeID, info)
    local T = C_TradeSkillUI
    info = info or T.GetRecipeInfo(recipeID)
    local s = T.GetRecipeSchematic(recipeID, false)
    if not (info and s) then return nil end
    local basic = Enum and Enum.CraftingReagentType and Enum.CraftingReagentType.Basic or 1
    local mats = {}
    for _, slot in ipairs(s.reagentSlotSchematics or {}) do
        if slot.reagentType == basic and (slot.quantityRequired or 0) > 0 then
            local ids = {}
            for _, reagent in ipairs(slot.reagents or {}) do
                if reagent.itemID then ids[#ids + 1] = reagent.itemID end
            end
            if #ids > 0 then mats[#mats + 1] = { qty = slot.quantityRequired, ids = ids } end
        end
    end
    if #mats == 0 then return nil end
    local lo = math.max(1, s.quantityMin or 1)
    local hi = math.max(lo, s.quantityMax or lo)
    return { id = recipeID, name = info.name, out = s.outputItemID, n = (lo + hi) / 2, mats = mats }
end

-- Saves every recipe you know in the profession that is open. Returns how many.
function C.ReadProfession()
    local T = C_TradeSkillUI
    if not (T and T.GetRecipeInfo and T.GetRecipeSchematic and AF.db) then return 0 end
    if T.IsTradeSkillReady and not T.IsTradeSkillReady() then return 0 end
    if T.IsDataSourceChanging and T.IsDataSourceChanging() then return 0 end
    -- someone else's recipes (a chat link, the guild, an NPC) are not yours
    for _, fn in ipairs({ "IsTradeSkillLinked", "IsTradeSkillGuild", "IsNPCCrafting" }) do
        if T[fn] and T[fn]() then return 0 end
    end
    local base = T.GetBaseProfessionInfo and T.GetBaseProfessionInfo() or {}
    local key = base.professionID or base.professionName
    if not key or key == 0 then return 0 end

    local all = T.GetAllRecipeIDs and T.GetAllRecipeIDs()
    if all and #all == 0 then all = nil end
    local ids = all or (T.GetFilteredRecipeIDs and T.GetFilteredRecipeIDs()) or {}
    local recipes, n = {}, 0
    for _, id in ipairs(ids) do
        local info = T.GetRecipeInfo(id)
        if info and info.learned then
            local r = C.ReadRecipe(id, info)
            if r then
                recipes[id], n = r, n + 1
            end
        end
    end
    if n == 0 then return 0 end
    local book = C.Book()
    local old = book[key]
    if not all and old then
        -- only the filtered list was available: never forget a recipe a filter hid
        for id, r in pairs(old.recipes) do recipes[id] = recipes[id] or r end
    end
    book[key] = { name = base.professionName or tostring(key), t = time(), recipes = recipes }
    if not old then
        AF:Print(string.format("%s: %d recipes saved. Their materials are priced every time you open the auction house.",
            book[key].name, n))
    end
    return n
end

-- A flat list of this character's recipes.
function C.Recipes()
    local list = {}
    for _, prof in pairs(C.Book()) do
        for _, r in pairs(prof.recipes) do
            r.prof = prof.name
            list[#list + 1] = r
        end
    end
    return list
end

-- Vendor prices ------------------------------------------------------------------------

local function MerchantItem(i)
    if C_MerchantFrame and C_MerchantFrame.GetItemInfo then
        local d = C_MerchantFrame.GetItemInfo(i)
        if d then return d.price, d.stackCount, d.numAvailable, d.hasExtendedCost end
        return nil
    end
    local _, _, price, stack, available, _, _, extended = GetMerchantItemInfo(i)
    return price, stack, available, extended
end

function C.ReadMerchant()
    if not (AF.db and GetMerchantNumItems and GetMerchantItemID) then return end
    local vendor = VendorPrices()
    for i = 1, GetMerchantNumItems() do
        local id = GetMerchantItemID(i)
        local price, stack, available, extended = MerchantItem(i)
        -- limited stock can't be counted on, so only what a vendor always has is kept
        if id and price and price > 0 and available == -1 and not extended then
            vendor[id] = price / math.max(1, stack or 1)
        end
    end
end

-- What a vendor charges for one, or nil. Auctionator keeps the same kind of list, so if
-- it is installed it fills in vendors you visited before this addon was watching.
function C.VendorCost(itemID)
    local own = VendorPrices()[itemID]
    if own then return own end
    local api = _G.Auctionator and _G.Auctionator.API and _G.Auctionator.API.v1
    if api and api.GetVendorPriceByItemID then
        local ok, price = pcall(api.GetVendorPriceByItemID, "AuctionFlipper", itemID)
        if ok and type(price) == "number" and price > 0 then return price end
    end
    return nil
end

-- Prices --------------------------------------------------------------------------------

-- Remembers an item's live listings (other sellers', cheapest first: { unit, qty }).
function C.Note(itemID, entries)
    local rows = {}
    for i = 1, math.min(#entries, KEEP_ROWS) do
        rows[i] = { entries[i].unit, entries[i].qty }
    end
    LivePrices()[itemID] = { t = time(), rows = rows }
end

-- The live listings of an item if they are still the best information there is.
local function Live(itemID)
    local e = LivePrices()[itemID]
    if not e then return nil end
    if time() - e.t <= LIVE_MAX_AGE then return e end
    local d = _G.AuctionFlipperData
    if R.Get(itemID) and d and (d.t or 0) > e.t then return nil end
    return e
end

-- What `qty` of an item costs right now.
-- Returns copper (nil = no price known) and { source = "live"|"file"|"vendor", t, short }.
-- short = fewer are listed than the recipe needs; the rest is counted at the dearest price.
function C.Cost(itemID, qty)
    local cost, how
    local e = Live(itemID)
    if e and #e.rows > 0 then
        local need, sum = qty, 0
        for _, row in ipairs(e.rows) do
            local take = math.min(need, row[2])
            sum, need = sum + take * row[1], need - take
            if need <= 0 then break end
        end
        if need > 0 then sum = sum + need * e.rows[#e.rows][1] end
        cost, how = sum, { source = "live", t = e.t, short = need > 0 or nil }
    else
        local ref = R.Price(itemID)
        if ref then
            cost, how = ref * qty, { source = "file", t = _G.AuctionFlipperData.t, short = e and true or nil }
        end
    end
    local vendor = C.VendorCost(itemID)
    if vendor and (not cost or vendor * qty <= cost) then
        cost, how = vendor * qty, { source = "vendor" }
    end
    return cost, how or {}
end

local function Bound(itemID)
    local bind = select(14, GetInfo(itemID))
    return bind == 1 or bind == 4 -- picked up bound, or a quest item
end

-- What one of a crafted item can be listed for: just under the cheapest other listing,
-- but not far above what buyers paid in the last day. nil if it can't be sold there or
-- nothing is known about it.
function C.SalePrice(itemID)
    if Bound(itemID) then return nil, { bound = true } end
    local d = R.Get(itemID)
    local e = Live(itemID)
    local price, how
    if e and #e.rows > 0 then
        price, how = M.UndercutPrice(e.rows[1][1]), { source = "live", t = e.t }
    elseif d then
        price, how = d.ref, { source = "file", t = _G.AuctionFlipperData.t }
    else
        return nil, {}
    end
    if d and (d.paid or 0) > 0 and price > d.paid * 1.05 then
        price, how.capped = d.paid * 1.05, true
    end
    return M.RoundPrice(price), how
end

-- The whole sum for one craft. Fields:
--   cost              all materials (nil if any has no price; `missing` lists those)
--   mats              { itemID, qty, cost, how } per material
--   sale, saleHow     price of ONE crafted item on the auction house
--   deposit, cut      per craft
--   net               what one craft brings in after the cut and deposit
--   vendor            true when a vendor pays more than the auction house would leave you
--   profit, roi, sold, t (time of the oldest price used)
function C.Evaluate(r)
    local s = AF.settings
    local v = { recipe = r, itemID = r.out, n = r.n or 1, mats = {}, missing = {} }
    local total = 0
    local function seen(how)
        if how.t and (not v.t or how.t < v.t) then v.t = how.t end
        if how.source == "file" then v.fromFile = true end
    end
    for _, mat in ipairs(r.mats) do
        local best
        for _, id in ipairs(mat.ids) do
            local cost, how = C.Cost(id, mat.qty)
            if cost and (not best or cost < best.cost) then
                best = { itemID = id, qty = mat.qty, cost = cost, how = how }
            end
        end
        if best then
            total = total + best.cost
            seen(best.how)
            if best.how.short then v.short = true end
        else
            best = { itemID = mat.ids[1], qty = mat.qty, how = {} }
            v.missing[#v.missing + 1] = best.itemID
        end
        v.mats[#v.mats + 1] = best
    end
    if #v.missing == 0 then v.cost = total end
    if not r.out then return v end -- an enchant: nothing to sell, only a cost

    local d = R.Get(r.out)
    v.sold = d and d.sold or nil
    local sale, how = C.SalePrice(r.out)
    v.saleHow, v.bound = how, how.bound
    if sale then
        seen(how)
        v.sale = sale
        v.cut = sale * (s.cut or 0.05) * v.n
        v.deposit = (R.Deposit(r.out) or 0) * (s.failPosts or 1) * v.n
        v.net = sale * v.n - v.cut - v.deposit
    end
    local vendor = (select(11, GetInfo(r.out)) or 0) * v.n
    if vendor > 0 and vendor > (v.net or 0) then
        v.net, v.vendor = vendor, true
    end
    if v.net and v.cost then
        v.profit = v.net - v.cost
        v.roi = v.cost > 0 and v.profit / v.cost or 0
    end
    return v
end

-- Every recipe of this character, best profit first; ones without a full price last.
function C.List(onlyProfit)
    local list = {}
    for _, r in ipairs(C.Recipes()) do
        local v = C.Evaluate(r)
        if not onlyProfit or (v.profit and v.profit > 0) then list[#list + 1] = v end
    end
    table.sort(list, function(a, b)
        if (a.profit ~= nil) ~= (b.profit ~= nil) then return a.profit ~= nil end
        if a.profit and a.profit ~= b.profit then return a.profit > b.profit end
        return a.recipe.id < b.recipe.id
    end)
    return list
end

-- Updating prices when the auction house opens --------------------------------------------
-- One lookup at a time through the same queue as everything else. It steps aside while
-- you (or another addon) use the auction house, because the game drops requests that
-- collide with one another.

C.update = { running = false }

-- Items to look up: materials first, then what the recipes make.
function C.Wanted(force)
    local list, seen, live = {}, {}, LivePrices()
    local fresh = (AF.settings.craftMinutes or 5) * 60
    local function add(id)
        if not id or seen[id] then return end
        seen[id] = true
        local e = live[id]
        if not force and e and time() - e.t < fresh then return end
        -- gear can only be looked up under a key learned from browsing; browsing here would
        -- wipe the results you are looking at, so gear without one uses the price file
        if R.IsGear(id) and not M.itemKeys[id] then return end
        if GetInfo(id) == nil and C_Item and C_Item.RequestLoadItemDataByID then C_Item.RequestLoadItemDataByID(id) end
        list[#list + 1] = id
    end
    local recipes = C.Recipes()
    table.sort(recipes, function(a, b) return a.id < b.id end)
    for _, r in ipairs(recipes) do
        for _, mat in ipairs(r.mats) do
            for _, id in ipairs(mat.ids) do add(id) end
        end
    end
    for _, r in ipairs(recipes) do add(r.out) end
    return list
end

local function Waiting()
    if AF.scanning then return true end
    if M.Quiet() > 0 then return true end
    local p = AF.tabPanel
    local buy = p and p:IsShown() and p.currentView == "buy" and p.views.buy
    return buy and buy.target and true or false
end

function C.Changed()
    for _, p in ipairs(AF.panels or {}) do
        local v = p.views and p.views.crafts
        if v and v:IsVisible() then v:Refresh() end
    end
    if C.UpdateWindowInfo then C.UpdateWindowInfo() end
end

function C.StopUpdate()
    local u = C.update
    u.running = false
    u.token = (u.token or 0) + 1
end

local function FinishUpdate(why)
    local u = C.update
    C.StopUpdate()
    C.Changed()
    if why then AF:Print(why) return end
    local good = C.List(true)
    local text = string.format("Crafting prices updated (%d item%s). ", u.done, u.done == 1 and "" or "s")
    if #good == 0 then
        text = text .. "Nothing you can craft makes a profit right now."
    else
        local best = good[1]
        local _, link = GetInfo(best.itemID)
        text = text .. string.format("%d craft%s a profit, best: %s %s. /flip crafts", #good, #good == 1 and " makes" or "s make",
            link or best.recipe.name or "?", AF.FormatMoney(best.profit))
    end
    AF:Print(text)
end

local function Step()
    local u = C.update
    if not u.running then return end
    local token = u.token
    local function again(delay)
        C_Timer.After(delay, function()
            if u.running and u.token == token then Step() end
        end)
    end
    if not AF.ahOpen then C.StopUpdate() return end
    if Waiting() then return again(1) end
    -- a live scan keeps the queue busy all the time, so take turns with it instead
    if M.Busy() and not AF.live.running then return again(0.2) end
    local id = table.remove(u.todo, 1)
    if not id then return FinishUpdate() end
    if Bound(id) then
        u.total = u.total - 1
        return again(0)
    end
    M.Search(id, function(res)
        if not (u.running and u.token == token) then return end
        if res then
            u.failed, u.done = 0, u.done + 1
            C.Note(id, R.Entries(res))
            C.Changed()
        else
            u.total, u.failed = u.total - 1, u.failed + 1
            if u.failed >= 3 then
                return FinishUpdate("The auction house stopped answering, so some crafting prices weren't updated. Those use the last known price.")
            end
        end
        again(0.1)
    end)
end

-- force: look everything up again, even prices only a few minutes old
function C.StartUpdate(force)
    local u = C.update
    if u.running or not AF.ahOpen then return false end
    local todo = C.Wanted(force)
    if #todo == 0 then return false end
    u.running, u.todo, u.total, u.done, u.failed = true, todo, #todo, 0, 0
    u.token = (u.token or 0) + 1
    C.Changed()
    Step()
    return true
end

function C.OnOpen()
    if not AF.settings.craftUpdate then return end
    -- a moment for the auction house to settle and the undercut check to go first
    C_Timer.After(2, function()
        if AF.ahOpen then C.StartUpdate(false) end
    end)
end

-- Text ------------------------------------------------------------------------------------

local function Ago(t)
    local d = math.max(0, time() - t)
    if d < 90 then return "just now" end
    if d < 5400 then return math.floor(d / 60 + 0.5) .. "m ago" end
    if d < 172800 then return math.floor(d / 3600 + 0.5) .. "h ago" end
    return math.floor(d / 86400 + 0.5) .. "d ago"
end

local function Signed(copper)
    if copper >= 0 then return "|cff1eff00" .. AF.FormatMoney(copper) .. "|r" end
    -- FormatMoney colours each coin, which would hide the red: strip those
    return "|cffff4040" .. AF.FormatMoney(copper):gsub("|c%x%x%x%x%x%x%x%x", ""):gsub("|r", "") .. "|r"
end

local function SourceText(how)
    local text
    if how.source == "live" then text = "live, " .. Ago(how.t)
    elseif how.source == "file" then text = "hourly price, " .. Ago(how.t)
    elseif how.source == "vendor" then text = "vendor"
    else return "no price" end
    if how.short then text = text .. ", not enough listed" end
    return text
end

local function ItemName(id)
    local name = GetInfo(id)
    if not name and C_Item and C_Item.RequestLoadItemDataByID then C_Item.RequestLoadItemDataByID(id) end
    return name or ("item:" .. id)
end

-- The full sum, added to GameTooltip.
function C.AddTooltip(v)
    local tip = GameTooltip
    local function line(a, b, r, g, bl) tip:AddDoubleLine(a, b, 1, 1, 1, r or 1, g or 1, bl or 1) end
    tip:AddLine("Materials for one craft", 1, 0.82, 0)
    for _, m in ipairs(v.mats) do
        line(string.format("%d x %s  |cff9d9d9d(%s)|r", m.qty, ItemName(m.itemID), SourceText(m.how)),
            m.cost and AF.FormatMoney(m.cost) or "|cffff4040?|r")
    end
    line("Craft cost", v.cost and AF.FormatMoney(v.cost) or "|cffff4040unknown|r")
    if not v.itemID then
        tip:AddLine("Makes no item, so there is nothing to price a sale with.", 0.7, 0.7, 0.7, true)
        return
    end
    tip:AddLine(" ")
    if v.sale then
        line(string.format("Sells at%s  |cff9d9d9d(%s)|r", v.n ~= 1 and string.format(" (makes %s)", tostring(v.n)) or "",
            SourceText(v.saleHow)), AF.FormatMoney(v.sale) .. (v.n ~= 1 and " each" or ""))
        if v.saleHow.capped then
            tip:AddLine("  Listings are higher, but buyers paid less than that in the last day.", 0.7, 0.7, 0.7, true)
        end
        line("AH cut", "-" .. AF.FormatMoney(v.cut), 1, 0.6, 0.6)
        line("Lost deposit", "-" .. AF.FormatMoney(v.deposit), 1, 0.6, 0.6)
    elseif v.bound then
        tip:AddLine("Binds when made: it can't be auctioned.", 0.7, 0.7, 0.7, true)
    else
        tip:AddLine("No auction house price known for the crafted item.", 0.7, 0.7, 0.7, true)
    end
    if v.vendor then line(v.sale and "A vendor pays more" or "A vendor pays", AF.FormatMoney(v.net), 1, 0.82, 0) end
    if v.profit then line("Profit", Signed(v.profit)) end
    if v.sold then line("Sold in the last day", tostring(v.sold)) end
end

-- In the profession window ------------------------------------------------------------------

local info -- our block under the reagents

local function Form()
    local f = _G.ProfessionsFrame
    return f and f.CraftingPage and f.CraftingPage.SchematicForm
end

local function DrawInfo()
    local form = Form()
    if not (info and form) then return end
    local ri = AF.settings.craftInfo and form.GetRecipeInfo and form:GetRecipeInfo()
    local r = ri and C.ReadRecipe(ri.recipeID, ri)
    if not r then info:Hide() return end
    local v = C.Evaluate(r)
    info.verdict = v

    local lines = { "|cff33ccffFlipper|r  Craft cost: " .. (v.cost and AF.FormatMoney(v.cost)
        or ("|cffff4040no price for " .. ItemName(v.missing[1]) .. "|r")) }
    if v.itemID then
        if v.vendor then
            lines[#lines + 1] = "Sell to a vendor: " .. AF.FormatMoney(v.net)
        elseif v.sale then
            lines[#lines + 1] = "Sells at: " .. AF.FormatMoney(v.sale) .. (v.n ~= 1 and " each" or "")
                .. (v.sold and ("  |cff9d9d9d" .. v.sold .. " sold/day|r") or "")
        else
            lines[#lines + 1] = "Sells at: |cff9d9d9d" .. (v.bound and "can't be auctioned" or "no price known") .. "|r"
        end
        if v.profit then lines[#lines + 1] = (v.vendor and "Profit: " or "Profit after cut and deposit: ") .. Signed(v.profit) end
    end
    if v.t then
        lines[#lines + 1] = "|cff9d9d9d" .. (v.fromFile and "Some hourly prices, oldest " or "Live prices, ") .. Ago(v.t) .. "|r"
    end
    info.text:SetText(table.concat(lines, "\n"))
    info:SetSize(300, math.max(16, info.text:GetStringHeight() or 16))

    -- under the reagents, or under Auctionator's lines when those are there
    info:ClearAllPoints()
    local other = _G.AuctionatorCraftingInfoProfessionsFrame
    if other and other:IsShown() and other:GetParent() == form then
        info:SetPoint("TOPLEFT", other, "BOTTOMLEFT", 0, -6)
    else
        local lowest = form.Reagents
        local function below(f)
            if f and f:IsShown() and f:GetBottom() and lowest:GetBottom() and f:GetBottom() < lowest:GetBottom() then lowest = f end
        end
        below(form.OptionalReagents)
        for _, f in ipairs(form.extraSlotFrames or {}) do below(f) end
        info:SetPoint("LEFT", form.Reagents, "LEFT", 0, 0)
        info:SetPoint("TOP", lowest, "BOTTOM", 0, -6)
    end
    info:Show()
end

local drawQueued = false
function C.UpdateWindowInfo()
    if not info or drawQueued then return end
    drawQueued = true
    -- next frame: the window (and Auctionator) have finished laying the recipe out by then
    C_Timer.After(0, function()
        drawQueued = false
        if info:GetParent():IsVisible() then
            local ok, err = pcall(DrawInfo)
            if not ok then
                info:Hide()
                if not C.warned then
                    C.warned = true
                    AF:Print("Couldn't show the craft cost: " .. tostring(err))
                end
            end
        end
    end)
end

local function HookWindow()
    local form = Form()
    if info or not (form and form.Reagents and form.Init) then return end
    info = CreateFrame("Frame", nil, form)
    info:SetFrameLevel(form:GetFrameLevel() + 20)
    info:Hide()
    info.text = info:CreateFontString(nil, "OVERLAY", "GameFontNormal")
    info.text:SetPoint("TOPLEFT")
    info.text:SetJustifyH("LEFT")
    info.text:SetSpacing(2)
    info:EnableMouse(true)
    info:SetScript("OnEnter", function(self)
        if not self.verdict then return end
        GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
        C.AddTooltip(self.verdict)
        GameTooltip:Show()
    end)
    info:SetScript("OnLeave", function() GameTooltip:Hide() end)
    hooksecurefunc(form, "Init", C.UpdateWindowInfo)
    C.UpdateWindowInfo()
end

local readQueued = false
local function QueueRead()
    if readQueued then return end
    readQueued = true
    C_Timer.After(0.5, function()
        readQueued = false
        HookWindow()
        local ok, err = pcall(C.ReadProfession)
        if not ok and not C.warnedRead then
            C.warnedRead = true
            AF:Print("Couldn't read your recipes: " .. tostring(err))
        end
        C.Changed()
    end)
end
AF:RegisterEvent("TRADE_SKILL_SHOW", QueueRead)
AF:RegisterEvent("TRADE_SKILL_LIST_UPDATE", QueueRead)
AF:RegisterEvent("MERCHANT_SHOW", C.ReadMerchant)
AF:RegisterEvent("MERCHANT_UPDATE", C.ReadMerchant)

-- Crafts view ----------------------------------------------------------------------------------

local ROW_H, HEADER_Y, ROWS_Y, FOOTER_H = 22, -36, -52, 24
local COLS = {
    { key = "age",    label = "Prices",     w = 62 },
    { key = "sold",   label = "Sold/day",   w = 56 },
    { key = "roi",    label = "Return",     w = 50 },
    { key = "profit", label = "Profit",     w = 86 },
    { key = "sale",   label = "Sells at",   w = 86 },
    { key = "cost",   label = "Craft cost", w = 86 },
}
do
    local off = 8
    for _, c in ipairs(COLS) do
        c.off = off
        off = off + c.w + 6
    end
    COLS.itemRightOff = off
end

function AF:BuildCraftsView(p, v)
    v.offset, v.rows = 0, {}

    local update = CreateFrame("Button", nil, v, "UIPanelButtonTemplate")
    update:SetSize(150, 22)
    update:SetPoint("TOPLEFT", 8, -6)
    update:SetText("Update prices now")
    update:SetScript("OnClick", function()
        if not AF.ahOpen then AF:Print("Open the auction house first.") return end
        if not C.StartUpdate(true) and not C.update.running then
            AF:Print("No recipes saved yet. Open your profession window once.")
        end
    end)
    v.updateButton = update

    local only = CreateFrame("CheckButton", nil, v, "UICheckButtonTemplate")
    only:SetSize(22, 22)
    only:SetPoint("LEFT", update, "RIGHT", 12, 0)
    local label = only:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    label:SetPoint("LEFT", only, "RIGHT", 0, 1)
    label:SetText("Only what makes a profit")
    only:SetScript("OnClick", function(self)
        AF.settings.craftOnlyProfit = self:GetChecked() and true or false
        v.offset = 0
        v:Refresh()
    end)
    v.onlyCheck = only

    v.progress = v:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    v.progress:SetPoint("LEFT", label, "RIGHT", 16, 0)

    for _, col in ipairs(COLS) do
        local h = v:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
        h:SetPoint("TOPRIGHT", v, "TOPRIGHT", -col.off, HEADER_Y)
        h:SetWidth(col.w)
        h:SetJustifyH("RIGHT")
        h:SetText(col.label)
    end
    local ih = v:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    ih:SetPoint("TOPLEFT", v, "TOPLEFT", 28, HEADER_Y)
    ih:SetText("Craft")

    v.footer = v:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
    v.footer:SetPoint("BOTTOMLEFT", 10, 8)
    v.footer:SetPoint("BOTTOMRIGHT", -10, 8)
    v.footer:SetJustifyH("LEFT")
    v.footer:SetWordWrap(false)

    v.empty = v:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
    v.empty:SetPoint("TOPLEFT", 40, ROWS_Y - 30)
    v.empty:SetPoint("TOPRIGHT", -40, ROWS_Y - 30)
    v.empty:SetJustifyH("CENTER")
    v.empty:SetWordWrap(true)
    v.empty:SetSpacing(4)

    local function makeRow(i)
        local row = CreateFrame("Button", nil, v)
        row:SetHeight(ROW_H)
        row:SetPoint("TOPLEFT", v, "TOPLEFT", 6, ROWS_Y - (i - 1) * ROW_H)
        row:SetPoint("TOPRIGHT", v, "TOPRIGHT", -6, ROWS_Y - (i - 1) * ROW_H)
        row:RegisterForClicks("LeftButtonUp")
        local hl = row:CreateTexture(nil, "HIGHLIGHT")
        hl:SetAllPoints()
        hl:SetColorTexture(1, 1, 1, 0.12)
        row.icon = row:CreateTexture(nil, "ARTWORK")
        row.icon:SetSize(18, 18)
        row.icon:SetPoint("LEFT", 2, 0)
        row.cells = {}
        for _, col in ipairs(COLS) do
            local fs = row:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
            fs:SetPoint("RIGHT", row, "RIGHT", -(col.off - 6), 0)
            fs:SetWidth(col.w)
            fs:SetJustifyH("RIGHT")
            fs:SetWordWrap(false)
            row.cells[col.key] = fs
        end
        local item = row:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
        item:SetPoint("LEFT", row, "LEFT", 26, 0)
        item:SetPoint("RIGHT", row, "RIGHT", -(COLS.itemRightOff - 6), 0)
        item:SetJustifyH("LEFT")
        item:SetWordWrap(false)
        row.cells.item = item

        row:SetScript("OnClick", function(btn)
            local d = btn.verdict
            if not (d and d.itemID) then return end
            local name, link = GetInfo(d.itemID)
            if IsShiftKeyDown() and link and HandleModifiedItemClick then
                HandleModifiedItemClick(link)
            elseif IsControlKeyDown() and name then
                AF:SearchAH(name)
            end
        end)
        row:SetScript("OnEnter", function(btn)
            local d = btn.verdict
            if not d then return end
            GameTooltip:SetOwner(btn, "ANCHOR_RIGHT")
            if d.itemID then
                GameTooltip:SetItemByID(d.itemID)
                GameTooltip:AddLine(" ")
            else
                GameTooltip:AddLine(d.recipe.name or "?", 1, 1, 1)
            end
            C.AddTooltip(d)
            if d.itemID then
                GameTooltip:AddLine(" ")
                GameTooltip:AddLine("Ctrl-click: normal auction house search", 0.6, 0.8, 1)
                GameTooltip:AddLine("Shift-click: link in chat", 0.6, 0.8, 1)
            end
            GameTooltip:Show()
        end)
        row:SetScript("OnLeave", function() GameTooltip:Hide() end)
        return row
    end

    v:EnableMouseWheel(true)
    v:SetScript("OnMouseWheel", function(self, delta)
        self.offset = math.max(0, self.offset - delta * 3) -- Refresh keeps it inside the list
        self:Refresh()
    end)
    v:SetScript("OnSizeChanged", function(self) if self:IsVisible() then self:Refresh() end end)

    function v:Refresh()
        local s = AF.settings
        local u = C.update
        self.onlyCheck:SetChecked(s.craftOnlyProfit and true or false)
        self.updateButton:SetEnabled(not u.running)
        self.progress:SetText(u.running and string.format("|cffffd100Updating prices: %d of %d|r", u.done, u.total) or "")

        local n = math.max(1, math.min(40, math.floor((self:GetHeight() + ROWS_Y - FOOTER_H) / ROW_H)))
        for i = #self.rows + 1, n do self.rows[i] = makeRow(i) end
        local list = C.List(s.craftOnlyProfit)
        self.offset = math.min(self.offset, math.max(0, #list - n))
        for i, row in ipairs(self.rows) do
            local d = i <= n and list[self.offset + i] or nil
            row.verdict = d
            if d then
                local name, icon, quality
                if d.itemID then
                    local _
                    name = ItemName(d.itemID)
                    _, _, quality, _, _, _, _, _, _, icon = GetInfo(d.itemID)
                else
                    name = d.recipe.name or "?"
                end
                if quality and ITEM_QUALITY_COLORS and ITEM_QUALITY_COLORS[quality] then
                    name = ITEM_QUALITY_COLORS[quality].hex .. name .. "|r"
                end
                if d.n ~= 1 then name = name .. " x" .. d.n end
                row.icon:SetTexture(icon or 134400)
                row.cells.item:SetText(name)
                row.cells.cost:SetText(d.cost and AF.FormatMoney(d.cost) or "|cffff9a33no price|r")
                row.cells.sale:SetText(d.vendor and "|cffffd100vendor|r" or d.sale and AF.FormatMoney(d.sale) or "|cff9d9d9d-|r")
                row.cells.profit:SetText(d.profit and Signed(d.profit) or "|cff9d9d9d-|r")
                row.cells.roi:SetText(d.roi and string.format("%d%%", math.floor(d.roi * 100 + 0.5)) or "|cff9d9d9d-|r")
                row.cells.sold:SetText(d.sold and tostring(d.sold) or "|cff9d9d9d-|r")
                row.cells.age:SetText(d.t and Ago(d.t) or "|cff9d9d9d-|r")
                row:Show()
            else
                row:Hide()
            end
        end

        if #list > 0 then
            self.empty:SetText("")
            self.footer:SetText(string.format("%d-%d of %d  -  profit is after the %d%% cut and lost deposits; hover a row for the full sum",
                self.offset + 1, math.min(#list, self.offset + n), #list, math.floor((s.cut or 0.05) * 100 + 0.5)))
        else
            self.footer:SetText("")
            self.empty:SetText(#C.Recipes() > 0 and "Nothing you can craft makes a profit at these prices."
                or "No recipes saved for this character yet.\n|cffc0c0c0Open each of your profession windows once; after that their materials are priced every time you open the auction house.|r")
        end
    end

    v:SetScript("OnShow", function(self) self:Refresh() end)
end
