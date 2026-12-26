local ADDON, AF = ...

-- The scorecard's records: every purchase made through the Flipper tab, what the rule
-- expected, and what actually happened to it.
--
--   lots   one per purchase: what you paid, the planned resale, what has come back
--   posts  what you have listed and the deposit each listing cost
--
-- Sales and expiries are read from your auction house mail (the invoices attached to
-- "Auction successful" and the "Auction expired" subjects), so the numbers are what
-- the game actually paid you, not estimates. Open your mailbox to bring it up to date.

local L = {}
AF.Ledger = L

local GetInfo = (C_Item and C_Item.GetItemInfo) or GetItemInfo
local MAX_LOTS, MAX_POSTS = 400, 200

local function Store()
    return AF:RealmData().ledger
end

local function ItemName(itemID)
    return (GetInfo(itemID))
end

-- A lot's name may have been unknown when it was bought; fill it in when we can.
local function LotName(lot)
    if not lot.name then lot.name = ItemName(lot.itemID) end
    return lot.name
end

local function OpenLots(match)
    local out = {}
    for _, lot in ipairs(Store().lots) do
        if not lot.closed and lot.sold < lot.qty and match(lot) then out[#out + 1] = lot end
    end
    return out -- oldest first (lots are appended in time order)
end

local function Changed()
    if AF.OnLedgerChanged then AF:OnLedgerChanged() end
end

-- Buying -------------------------------------------------------------------------------

-- Called when a purchase made through the Buy view completes.
function L.Buy(itemID, qty, total)
    local st = Store()
    local plan = AF.lastVerdict and AF.lastVerdict[itemID]
    if plan and time() - (plan.at or 0) > 900 then plan = nil end
    st.n = (st.n or 0) + 1
    local lot = {
        id = st.n, itemID = itemID, name = ItemName(itemID), t = time(),
        qty = qty, cost = total, sold = 0, got = 0, depLost = 0, fails = 0,
    }
    if plan then
        lot.ref, lot.plan = plan.ref, plan.exit
        lot.reset = plan.reset or nil
        lot.thin, lot.second = plan.thin or nil, plan.second or nil
        lot.ok = not plan.rejected and not plan.overBudget
        if plan.exit then
            lot.planProfit = (plan.exit * (1 - (AF.settings.cut or 0.05)) - (plan.depositCost or 0)) * qty - total
        end
        if plan.rejected and plan.vetoes[1] then lot.why = plan.vetoes[1].text
        elseif plan.overBudget and plan.budget[1] then lot.why = plan.budget[1].text
        elseif plan.cutoff and qty > 0 and total / qty > plan.cutoff + 0.5 then
            -- a dearer listing than the one the rule picked
            lot.ok, lot.why = false, "paid more than the rule's limit of " .. AF.FormatMoney(plan.cutoff) .. " each"
        end
    end
    st.lots[#st.lots + 1] = lot
    while #st.lots > MAX_LOTS do table.remove(st.lots, 1) end
    local find = AF.finds and AF.finds[itemID]
    if find then st.finds.bought = (st.finds.bought or 0) + 1 end
    AF:Traded(itemID)
    Changed()
    return lot
end

-- What each unit you still hold of an item has cost you: purchase price plus deposits
-- already lost on it. nil when there is no open purchase of it.
function L.UnitCost(itemID)
    local cost, units = 0, 0
    for _, lot in ipairs(OpenLots(function(l) return l.itemID == itemID end)) do
        local left = lot.qty - lot.sold
        cost = cost + lot.cost * left / lot.qty + (lot.depLost or 0)
        units = units + left
    end
    if units <= 0 then return nil end
    return cost / units
end

-- Posting, cancelling ------------------------------------------------------------------

function L.Posted(itemID, qty, unitPrice, duration, deposit)
    local st = Store()
    st.posts[#st.posts + 1] = { itemID = itemID, name = ItemName(itemID), qty = qty, price = unitPrice,
        dur = duration, dep = deposit, t = time() }
    while #st.posts > MAX_POSTS do table.remove(st.posts, 1) end
    for _, lot in ipairs(OpenLots(function(l) return l.itemID == itemID end)) do
        lot.listed = unitPrice
    end
    AF:Traded(itemID)
    Changed()
end

-- Removes and returns the oldest remembered listing matching `match`.
local function TakePost(match)
    local posts = Store().posts
    for i, p in ipairs(posts) do
        if match(p) then return table.remove(posts, i) end
    end
end

-- A listing ended without selling: its deposit is gone.
local function DepositLost(post, itemID, name)
    local dep = post and post.dep
    if not dep and itemID then dep = AF.Ref.Deposit(itemID, AF.settings.postDuration) end
    dep = dep or 0
    local lot = OpenLots(function(l)
        if itemID then return l.itemID == itemID end
        return LotName(l) == name
    end)[1]
    if lot then
        lot.depLost = (lot.depLost or 0) + dep
        lot.fails = (lot.fails or 0) + 1
        lot.listed = nil
    end
    local st = Store()
    st.depLost = (st.depLost or 0) + dep
    Changed()
end

function L.Cancelled(itemID)
    DepositLost(TakePost(function(p) return p.itemID == itemID end), itemID)
end

-- Mail ---------------------------------------------------------------------------------------

local function Sale(name, count, net)
    TakePost(function(p) return p.name == name or (not p.name and ItemName(p.itemID) == name) end)
    local lots = OpenLots(function(l) return LotName(l) == name end)
    local st = Store()
    if #lots == 0 then
        st.otherSales = (st.otherSales or 0) + net -- sold something the addon didn't buy
        return
    end
    -- oldest purchases are sold first; one invoice can close more than one lot
    local left, perUnit = count, net / math.max(1, count)
    for _, lot in ipairs(lots) do
        if left <= 0 then break end
        local take = math.min(left, lot.qty - lot.sold)
        lot.sold = lot.sold + take
        lot.got = lot.got + perUnit * take
        left = left - take
        if lot.sold >= lot.qty then
            lot.closed = time()
            lot.listed = nil
        end
    end
end

local expiredPattern
local function ExpiredName(subject)
    if not subject then return nil end
    if expiredPattern == nil then
        local fmt = _G.AUCTION_EXPIRED_MAIL_SUBJECT
        if type(fmt) == "string" and fmt:find("%%s") then
            expiredPattern = "^" .. fmt:gsub("([%^%$%(%)%.%[%]%*%+%-%?])", "%%%1"):gsub("%%s", "(.+)") .. "$"
        else
            expiredPattern = false
        end
    end
    return expiredPattern and subject:match(expiredPattern) or nil
end

-- Mail has no ids, so each one is recognised by what it says and when it expires
-- (to the hour, with an hour's slack either side).
local function SeenBefore(seen, base, hour)
    for h = hour - 1, hour + 1 do
        if seen[base .. "|" .. h] then return true end
    end
    return false
end

function L.ScanMail()
    if not (GetInboxNumItems and GetInboxHeaderInfo) then return end
    local st = Store()
    local seen = st.seen
    local now = time()
    local changed = false
    local nth = {}
    for i = 1, GetInboxNumItems() do
        local _, _, _, subject, _, _, daysLeft = GetInboxHeaderInfo(i)
        local hour = math.floor((now + (daysLeft or 0) * 86400) / 3600 + 0.5)
        local base, apply
        local invoiceType, itemName, _, bid, _, deposit, consignment, _, _, _, count
        if GetInboxInvoiceInfo then
            invoiceType, itemName, _, bid, _, deposit, consignment, _, _, _, count = GetInboxInvoiceInfo(i)
        end
        if invoiceType == "seller" and itemName then
            local net = (bid or 0) - (consignment or 0)
            base = "S|" .. itemName .. "|" .. (bid or 0) .. "|" .. (consignment or 0)
            apply = function() Sale(itemName, (type(count) == "number" and count > 0) and count or 1, net) end
        else
            local name = ExpiredName(subject)
            if name then
                base = "E|" .. name
                apply = function() DepositLost(TakePost(function(p) return p.name == name end), nil, name) end
            end
        end
        if base then
            -- identical mails in one inbox (two of the same item at the same price) are told apart by order
            local key = base .. "|" .. hour
            nth[key] = (nth[key] or 0) + 1
            base = base .. "#" .. nth[key]
            if not SeenBefore(seen, base, hour) then
                seen[base .. "|" .. hour] = now
                apply()
                changed = true
            end
        end
    end
    -- forget mail older than the 30 days it can exist for
    for key, t in pairs(seen) do
        if now - t > 35 * 86400 then seen[key] = nil end
    end
    if changed then Changed() end
end

local mailQueued = false
local function QueueMail()
    if mailQueued then return end
    mailQueued = true
    C_Timer.After(0.5, function()
        mailQueued = false
        local ok, err = pcall(L.ScanMail)
        if not ok then AF:Print("Couldn't read auction mail: " .. tostring(err)) end
    end)
end
AF:RegisterEvent("MAIL_INBOX_UPDATE", QueueMail)
AF:RegisterEvent("MAIL_SHOW", QueueMail)

-- Reading it back ---------------------------------------------------------------------------

-- Profit of a lot so far: what came back, minus what it cost and the deposits lost.
function L.LotProfit(lot)
    local costSold = lot.cost * lot.sold / lot.qty
    return lot.got - costSold - (lot.depLost or 0)
end

-- "sold" | "part" | "listed" | "held"
function L.LotState(lot)
    if lot.closed or lot.sold >= lot.qty then return "sold" end
    if lot.sold > 0 then return "part" end
    if lot.listed then return "listed" end
    return "held"
end

function L.Summary()
    local st = Store()
    local s = { lots = #st.lots, spent = 0, closed = 0, wins = 0, losses = 0, realized = 0, open = 0, openCost = 0,
                depLost = 0, planned = 0, plannedN = 0, againstAdvice = 0, finds = st.finds,
                otherDepLost = 0 }
    local lotDep = 0
    for _, lot in ipairs(st.lots) do
        s.spent = s.spent + lot.cost
        lotDep = lotDep + (lot.depLost or 0)
        if lot.ok == false then s.againstAdvice = s.againstAdvice + 1 end
        if lot.closed or lot.sold >= lot.qty then
            local p = L.LotProfit(lot)
            s.closed = s.closed + 1
            s.realized = s.realized + p
            if p >= 0 then s.wins = s.wins + 1 else s.losses = s.losses + 1 end
            if lot.planProfit then
                s.planned = s.planned + lot.planProfit
                s.plannedN = s.plannedN + 1
            end
        else
            s.open = s.open + 1
            s.openCost = s.openCost + lot.cost * (lot.qty - lot.sold) / lot.qty + (lot.depLost or 0)
            if lot.sold > 0 then s.realized = s.realized + (lot.got - lot.cost * lot.sold / lot.qty) end
        end
    end
    s.depLost = lotDep
    s.otherDepLost = math.max(0, (st.depLost or 0) - lotDep)
    return s
end

-- { [itemID] = profit } for every item whose finished flips made money overall.
function L.Winners()
    local sum = {}
    for _, lot in ipairs(Store().lots) do
        if lot.closed or lot.sold >= lot.qty then
            sum[lot.itemID] = (sum[lot.itemID] or 0) + L.LotProfit(lot)
        end
    end
    for itemID, profit in pairs(sum) do
        if profit <= 0 then sum[itemID] = nil end
    end
    return sum
end

-- Newest first.
function L.Lots()
    local lots = Store().lots
    local out = {}
    for i = #lots, 1, -1 do out[#out + 1] = lots[i] end
    return out
end

-- Drop one purchase from the scorecard (you used it, vendored it, traded it away...).
function L.Remove(lot)
    local lots = Store().lots
    for i, l in ipairs(lots) do
        if l == lot then
            table.remove(lots, i)
            Changed()
            return
        end
    end
end

function L.Reset()
    local r = AF:RealmData()
    r.ledger = nil
    AF:RealmData()
    Changed()
end
