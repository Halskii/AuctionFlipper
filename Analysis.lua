local ADDON, AF = ...

-- Pure logic (no WoW API calls) so it can be unit tested outside the game.

function AF.Median(t)
    local n = #t
    if n == 0 then return nil end
    local c = {}
    for i = 1, n do c[i] = t[i] end
    table.sort(c)
    if n % 2 == 1 then return c[(n + 1) / 2] end
    return (c[n / 2] + c[n / 2 + 1]) / 2
end

-- entries: array of { unit = copper per item, qty = stack count }
-- Sorts entries cheapest-first in place and returns summary stats:
--   min      cheapest unit price
--   market   unit price at the 25th percentile of quantity (robust to a lone
--            lowball listing and to a few absurdly priced ones)
--   totalQty total quantity listed
function AF.Summarize(entries)
    if #entries == 0 then return nil end
    table.sort(entries, function(a, b) return a.unit < b.unit end)
    local total = 0
    for i = 1, #entries do total = total + entries[i].qty end
    local target = math.max(1, total * 0.25)
    local acc, market = 0, entries[1].unit
    for i = 1, #entries do
        acc = acc + entries[i].qty
        market = entries[i].unit
        if acc >= target then break end
    end
    return { min = entries[1].unit, market = market, totalQty = total }
end

-- Record a scan's market value into an item's history (ring of recent values).
-- Each item keeps its last market values (hist.v) with the time of each scan
-- (hist.ts). Values saved before times were recorded only know the newest one's
-- time (hist.t); the rest count as too old for any data window.
local function alignTimes(hist, field, times)
    hist[times] = hist[times] or {}
    local v, ts = hist[field] or {}, hist[times]
    if #ts ~= #v then
        for i = 1, #v do ts[i] = 0 end
        for i = #v + 1, #ts do ts[i] = nil end
        if #v > 0 and hist.t then ts[#v] = hist.t end
    end
end

function AF.PushHistory(hist, value, now, size)
    hist.v = hist.v or {}
    alignTimes(hist, "v", "ts")
    hist.v[#hist.v + 1] = value
    hist.ts[#hist.v] = now
    while #hist.v > size do
        table.remove(hist.v, 1)
        table.remove(hist.ts, 1)
    end
    hist.t = now
end

-- Supply (listed quantity) per scan, same idea: hist.q with times in hist.qt.
function AF.PushSupply(hist, qty, now, size)
    hist.q = hist.q or {}
    alignTimes(hist, "q", "qt")
    hist.q[#hist.q + 1] = qty
    hist.qt[#hist.q] = now
    while #hist.q > size do
        table.remove(hist.q, 1)
        table.remove(hist.qt, 1)
    end
end

-- The values from the last `days` days. nil or 60+ = all of them (history is
-- pruned after 60 days anyway), so the default changes nothing.
function AF.Recent(hist, field, times, days, now)
    local v = hist and hist[field]
    if not v or #v == 0 then return {} end
    if not days or days >= 60 then return v end
    alignTimes(hist, field, times)
    local since = (now or time()) - days * 86400
    local out = {}
    for i = 1, #v do
        if (hist[times][i] or 0) >= since then out[#out + 1] = v[i] end
    end
    return out
end

-- Median market value from your scans inside the data window (/flip set datadays).
function AF.HistoryValue(hist)
    local days = AF.settings and AF.settings.dataDays
    local v = AF.Recent(hist, "v", "ts", days)
    if #v == 0 then return nil, 0 end
    return AF.Median(v), #v
end

-- Decide whether an item is worth flipping.
-- agg:  { entries = sorted array, min = , totalQty = }
-- ref:  { mv = historical market value or nil, samples = n, vendor = sell price or nil }
-- s:    settings table
-- Returns a deal table or nil.
function AF.Evaluate(agg, ref, s)
    local best

    local function consider(kind, refPrice, cutRate, source)
        local net = refPrice * (1 - cutRate)
        local maxBuy = net / (1 + s.minROI)
        if s.maxPrice and s.maxPrice > 0 and maxBuy > s.maxPrice then
            maxBuy = s.maxPrice
        end
        local units, profit = 0, 0
        for i = 1, #agg.entries do
            local e = agg.entries[i]
            if e.unit > maxBuy then break end
            units = units + e.qty
            profit = profit + (net - e.unit) * e.qty
        end
        if units == 0 then return end
        local unitProfit = net - agg.min
        if unitProfit < s.minUnitProfit or profit < s.minProfit then return end

        -- Only worth flipping if it actually sells. The lookup is lazy because
        -- it is comparatively slow and most items never reach this point.
        local saleRate
        if kind == "market" and ref.saleRateFn then
            saleRate = ref.saleRateFn()
            if saleRate and s.minSaleRate and s.minSaleRate > 0 and saleRate < s.minSaleRate then
                return
            end
        end

        local deal = {
            kind = kind,
            source = source or kind,
            saleRate = saleRate,
            buy = agg.min,
            ref = refPrice,
            net = net,
            unitProfit = unitProfit,
            roi = unitProfit / agg.min,
            units = units,
            profit = profit,
        }
        if not best or deal.profit > best.profit then best = deal end
    end

    if s.marketFlips then
        -- Reference value: our own scan history once it has enough samples,
        -- TSM's value if we have it. With both, trust the lower (safer) one.
        local mv, source
        if ref.mv and ref.samples >= s.minSamples then
            mv, source = ref.mv, "history"
        end
        if ref.tsm and ref.tsm > 0 and (not mv or ref.tsm < mv) then
            mv, source = ref.tsm, "tsm"
        end
        if mv then consider("market", mv, s.cut, source) end
    end
    if s.vendorFlips and ref.vendor and ref.vendor > 0 then
        consider("vendor", ref.vendor, 0)
    end
    return best
end

-- Pick scoring ------------------------------------------------------------------
-- A deal only makes money if the item actually sells at the price you expect.
-- ScorePick rates a deal 0-100 from five things:
--   sell speed  (27%)  how many sell per day / what share of listings sell
--   stability   (20%)  how steady the price has been (robust spread of past scans,
--                      or market vs long-run average), plus a spike penalty
--   saturation  (18%)  days of supply sitting on the AH, listings piled on the floor
--   trend       (15%)  which way the market is heading: price direction (slope over
--                      our scans and TSM's recent/market/historical values) and
--                      whether listings are piling up or draining
--   margin      (20%)  ROI blended with absolute profit per unit
-- Anything we have no data for is left out of the average instead of guessed, and
-- the confidence tag says how many of the four market signals were available.
--
-- m = {
--   kind = "market"|"vendor", roi, unitProfit, ref,
--   soldPerDay, saleRate,            -- TSM (nil when unavailable)
--   hist = { past market values },   -- our own scans (nil when < 3)
--   supplyHist = { past listing counts },
--   histAvg, marketNow,              -- TSM long-run average (~2 months) and market value (~2 weeks)
--   supply, supplyLive, supplyMedian, floorCount,
-- }

local function clamp01(x)
    if x < 0 then return 0 elseif x > 1 then return 1 end
    return x
end

local function round(x) return math.floor(x + 0.5) end

local function fmtRate(x)
    if x >= 10 then return tostring(round(x)) end
    return string.format("%.1f", x)
end

-- Trend of a series, robust to outliers. Returns
--   slope  median of the slopes between every pair of points (Theil-Sen), per step
--   tau    how one-directional the series is, -1 (always falling) .. 0 (up and
--          down) .. +1 (always rising): the share of point pairs where the later
--          one is higher minus the share where it is lower (Mann-Kendall). Pairs
--          within `tol` of each other count as a tie.
local function theilSen(v, tol)
    local slopes, up, down, pairsN = {}, 0, 0, 0
    for i = 1, #v - 1 do
        for j = i + 1, #v do
            local d = v[j] - v[i]
            slopes[#slopes + 1] = d / (j - i)
            pairsN = pairsN + 1
            if d > tol then up = up + 1 elseif d < -tol then down = down + 1 end
        end
    end
    return AF.Median(slopes) or 0, pairsN > 0 and (up - down) / pairsN or 0
end

function AF.ScorePick(m)
    local parts, reasons, info = {}, {}, {}
    local function say(tone, text) reasons[#reasons + 1] = { tone = tone, text = text } end
    local vendor = (m.kind == "vendor")

    -- 1. Sell speed -------------------------------------------------------
    if vendor then
        parts.vel = 1
        say("good", "sells to a vendor, no auction wait")
    else
        local total, weight = 0, 0
        if m.soldPerDay then
            total = total + 0.65 * clamp01(math.log(1 + m.soldPerDay) / math.log(26))
            weight = weight + 0.65
        end
        if m.saleRate then
            total = total + 0.35 * clamp01(m.saleRate / 0.4)
            weight = weight + 0.35
        end
        if weight > 0 then parts.vel = total / weight end
        if m.soldPerDay then
            say(m.soldPerDay >= 5 and "good" or (m.soldPerDay >= 1 and "ok" or "warn"),
                fmtRate(m.soldPerDay) .. "/day sold")
        elseif m.saleRate then
            say(m.saleRate >= 0.25 and "good" or (m.saleRate >= 0.1 and "ok" or "warn"),
                string.format("%d%% sale rate", round(m.saleRate * 100)))
        else
            say("warn", "no sales data")
        end
    end

    -- 2. Price stability ----------------------------------------------------
    local spiked = false
    if vendor then
        parts.stab = 1
    else
        local stab, base
        if m.hist and #m.hist >= 3 then
            local med = AF.Median(m.hist)
            if med and med > 0 then
                local devs = {}
                for i = 1, #m.hist do devs[i] = math.abs(m.hist[i] - med) end
                -- median absolute deviation scaled to a standard deviation: a single
                -- freak scan can't make a steady item look volatile
                local sigma = 1.4826 * (AF.Median(devs) or 0) / med
                info.sigma = sigma
                stab = 1 - clamp01(sigma / 0.35)
                base = med
                local pct = round(sigma * 100)
                if sigma < 0.10 then
                    say("good", "stable price (+/-" .. pct .. "%)")
                elseif sigma < 0.25 then
                    say("ok", "choppy price (+/-" .. pct .. "%)")
                else
                    say("bad", "volatile price (+/-" .. pct .. "%)")
                end
            end
        end
        if not stab and m.histAvg and m.histAvg > 0 and m.marketNow then
            local dev = math.abs(m.marketNow - m.histAvg) / m.histAvg
            info.sigma = dev
            stab = 1 - clamp01(dev / 0.5)
            base = m.histAvg
            if dev < 0.15 then
                say("good", "near its long-run average")
            else
                say("warn", string.format("market %d%% %s its long-run average", round(dev * 100),
                    m.marketNow > m.histAvg and "above" or "below"))
            end
        end
        if stab and base and m.ref > base * 1.25 then
            stab = stab * 0.7
            spiked = true
            say("bad", string.format("sell price %d%% above its usual level (spike risk)", round((m.ref / base - 1) * 100)))
        end
        parts.stab = stab
        if not stab then say("warn", "no price history yet") end
    end

    -- 3. Saturation -----------------------------------------------------------
    if vendor then
        parts.sat = 1
    else
        local sat
        local tag = m.supplyLive == false and " (last scan)" or ""
        if m.supply and m.soldPerDay and m.soldPerDay > 0 then
            local days = m.supply / m.soldPerDay
            info.supplyDays = days
            sat = 1 - clamp01(math.log(math.max(days, 1)) / math.log(30))
            say(days <= 3 and "good" or (days <= 10 and "ok" or "bad"),
                (days < 1 and "<1 day" or (round(days) .. " days")) .. " of supply listed" .. tag)
        elseif m.supply and m.supplyMedian and m.supplyMedian > 0 then
            local ratio = m.supply / m.supplyMedian
            info.supplyRatio = ratio
            sat = 1 - clamp01((ratio - 1) / 2)
            if ratio > 1.3 then
                say("warn", string.format("%.1fx the usual number of listings%s", ratio, tag))
            end
        end
        if m.floorCount then
            local crowd = clamp01((m.floorCount - 1) / 9)
            if crowd > 0.3 then
                say("warn", m.floorCount .. " listings crowd the lowest price")
            end
            sat = (sat or 0.7) * (1 - 0.4 * crowd)
        end
        parts.sat = sat
    end

    -- 4. Market trend -----------------------------------------------------------
    -- Stability says how much the price bounces; trend says which way it's heading.
    -- A flip is only as good as the price you can sell at later, so a falling market
    -- (or one filling up with listings) is marked down and a rising one is rewarded.
    --   price direction: Theil-Sen slope over our scans (median of all pairwise
    --     slopes, so one odd scan can't tilt it), as total change over the window;
    --     with no history, TSM's current market vs its long-run average
    --   supply direction: recent listing counts vs earlier ones
    if vendor then
        parts.trend = 1
    else
        local priceScore, supplyScore

        -- Evidence 1: our own scans (needs 5+). Theil-Sen change over the window,
        -- and tau = how one-directional the series is (-1 always falling .. 0 up and down).
        local scanChange, tau
        if m.hist and #m.hist >= 5 then
            local med = AF.Median(m.hist)
            if med and med > 0 then
                local slope
                slope, tau = theilSen(m.hist, med * 0.01)
                scanChange = slope * (#m.hist - 1) / med
                info.tau = tau
            end
        end
        local scanDecline = scanChange ~= nil and scanChange <= -0.10 and tau <= -0.5

        -- Evidence 2: TSM's market value (about the last 2 weeks) vs its historical
        -- price (about 2 months). TSM's "recent" value isn't used: on a deal it is just
        -- the cheap listing itself, so every deal would look like a falling market.
        -- A steep drop is vetoed in AF.Assess; milder ones are priced in there.
        local tsmChange
        if m.marketNow and m.histAvg and m.marketNow > 0 and m.histAvg > 0 then
            tsmChange = m.marketNow / m.histAvg - 1
        end
        local ladderRise = (scanChange == nil) and tsmChange ~= nil and tsmChange >= 0.10

        local change = scanChange or tsmChange
        local declining = scanDecline or false
        info.declining = declining

        if change then
            info.trend = change
            local pct = round(math.abs(change) * 100)
            -- flat = 60%, -30% over the window = 0, +20% = 100%
            priceScore = clamp01(0.6 + 2 * change)
            -- a rise that is really a spike is not a good sign
            if spiked and priceScore > 0.5 then priceScore = 0.5 end
            if declining then
                -- Falling, and falling steadily (not just a dip between swings):
                -- you'd be buying something that keeps getting cheaper.
                priceScore = 0
                say("bad", "consistently falling (-" .. pct .. "% over " .. #m.hist .. " scans)")
            elseif scanChange and change >= 0.08 then
                say("good", "price rising (+" .. pct .. "% over " .. #m.hist .. " scans)")
            elseif ladderRise then
                say("good", "market +" .. pct .. "% vs its 2-month average")
            elseif scanChange == nil and change <= -0.08 then
                say("warn", "market -" .. pct .. "% vs its 2-month average (priced in)")
            elseif scanChange and change <= -0.20 then
                say("bad", "price falling (-" .. pct .. "% over " .. #m.hist .. " scans)")
            elseif scanChange and change <= -0.08 then
                say("warn", "price drifting down (-" .. pct .. "%)")
            end
            -- Up and down with no sustained direction can still be flipped (buy the
            -- dips): ease the volatility penalty instead of leaving it fully on.
            local swinging = tau and math.abs(tau) < 0.3
            if not declining and swinging and parts.stab and parts.stab < 0.75 then
                parts.stab = parts.stab + (1 - parts.stab) * 0.3
                say("ok", "swings up and down, no sustained decline")
            end
        end

        if m.supplyHist and #m.supplyHist >= 4 then
            local n = #m.supplyHist
            local recent, older = {}, {}
            for i = 1, n do
                if i > n - 2 then recent[#recent + 1] = m.supplyHist[i] else older[#older + 1] = m.supplyHist[i] end
            end
            local r, o = AF.Median(recent), AF.Median(older)
            if r and o and o > 0 then
                local sc = r / o - 1
                info.supplyTrend = sc
                -- flat = 60%, +60% more listings = 0, 40% fewer = 100%
                supplyScore = clamp01(0.6 - sc)
                if sc >= 0.4 then
                    say("warn", "listings growing (+" .. round(sc * 100) .. "%)")
                elseif sc <= -0.25 then
                    say("good", "listings shrinking (" .. round(sc * 100) .. "%)")
                end
            end
        end

        if priceScore and supplyScore then
            parts.trend = 0.7 * priceScore + 0.3 * supplyScore
        else
            parts.trend = priceScore or supplyScore
        end
    end

    -- 5. Margin ---------------------------------------------------------------
    local roiScore = clamp01(m.roi / 0.8)
    -- 10 silver per unit scores 0, 500 gold per unit scores 1 (log scale)
    local absScore = clamp01(math.log(math.max(m.unitProfit, 1000) / 1000) / math.log(5000))
    parts.margin = 0.6 * roiScore + 0.4 * absScore
    say(m.roi >= 0.4 and "good" or "ok", round(m.roi * 100) .. "% ROI")
    if m.roi > 3 then
        parts.margin = parts.margin * 0.7
        say("warn", "price gap is huge, verify the listing")
    end

    -- Combine -------------------------------------------------------------------
    local order = { { "vel", 0.27 }, { "stab", 0.20 }, { "sat", 0.18 }, { "trend", 0.15 }, { "margin", 0.20 } }
    local sum, wsum, known = 0, 0, 0
    for _, e in ipairs(order) do
        local v = parts[e[1]]
        if v ~= nil then
            sum = sum + v * e[2]
            wsum = wsum + e[2]
            if e[1] ~= "margin" then known = known + 1 end
        end
    end
    local score = wsum > 0 and sum / wsum or 0
    if parts.vel == nil then score = score * 0.7 end -- can't show it sells at all
    return {
        score = score * 100,
        parts = parts,
        reasons = reasons,
        confidence = known >= 3 and "high" or (known == 2 and "medium" or "low"),
        sigma = info.sigma,
        trend = info.trend,
        supplyTrend = info.supplyTrend,
        declining = info.declining or false,
        spiked = spiked,
        tau = info.tau,
        supplyDays = info.supplyDays,
        supplyRatio = info.supplyRatio,
    }
end

-- Purchase assessment --------------------------------------------------------------------
-- Decides whether a purchase is safe, how many to buy and what it would really make.
-- Protecting your gold comes first, so every step leans conservative:
--   1. Exit price: the LOWEST of your scans' median, TSM market value, TSM sale average
--      (what it actually sells for), TSM historical, and the cheapest listing you'd be
--      competing with after you buy - minus your undercut.
--   2. Downside gate: only listings that still break even if the price falls to a bad
--      case (20th percentile of your scans, or the exit price minus its volatility, at
--      least 10%) are bought.
--   3. Risk-scaled hurdle: required ROI = your min ROI + half the volatility (max +25%)
--      + 1% per day it should take to sell (max +20%).
--   4. Sizing: at most targetDays of your realistic share of sales, at most maxItemShare
--      of your capital (gold + flip stock you hold, at cost) in one item, and never
--      spending below keepLiquid of that capital in cash.
--   5. Costs: the AH cut, your undercut, and the deposits lost on postings that expire
--      (about deposit x (1 / sale rate - 1) per unit sold).
--   6. Vetoes (rejected outright, not just scored lower): no reliable sell price, no
--      sales data, too slow to sell, market far above its historical price, nothing
--      passes the margin, over your gold limits, too much cheap stock left to undercut
--      you, profit under your minimum. A consistently falling price is vetoed by the
--      caller (it comes from ScorePick).
--
-- m: the ScorePick fields plus
--   entries = { {unit, qty}, ... } cheapest first (other sellers only), or nil if unknown
--   lowest, vendor, saleAvg, deposit (per unit, per posting), tsmLoaded,
--   gold, exposure (flip stock held, at cost), heldCost (this item), buyAll (Buyouts)

local PUMP_RATIO = 1.3 -- market this far above its historical price looks like a reset

local function percentile(t, p)
    local n = #t
    if n == 0 then return nil end
    local c = {}
    for i = 1, n do c[i] = t[i] end
    table.sort(c)
    local idx = math.floor(p * (n - 1) + 1.5)
    if idx < 1 then idx = 1 elseif idx > n then idx = n end
    return c[idx]
end

local function undercutStep(price, s)
    return math.max(1, math.min(s.undercut or 100, math.floor(price * 0.01)))
end

local function money(c)
    return AF.FormatMoney and AF.FormatMoney(c) or tostring(math.floor(c))
end

function AF.Assess(m, s)
    local a = { vetoes = {}, notes = {} }
    local function veto(code, text) a.vetoes[#a.vetoes + 1] = { code = code, text = text } end
    local function note(text) a.notes[#a.notes + 1] = text end
    local vendor = (m.kind == "vendor")
    local cut = vendor and 0 or s.cut

    -- 1. The most conservative credible sell price
    local pre, src
    local function consider(v, label)
        if v and v > 0 and (not pre or v < pre) then pre, src = v, label end
    end
    if vendor then
        consider(m.vendor, "vendor price")
    else
        if m.hist and #m.hist >= (s.minSamples or 3) then consider(AF.Median(m.hist), "your scans") end
        consider(m.marketNow, "TSM market")
        consider(m.saleAvg, "TSM sale average")
        consider(m.histAvg, "TSM historical")
    end
    if not pre then
        veto("noprice", "no reliable sell price")
        a.rejected = true
        a.profitPerDay = 0
        return a
    end

    -- Volatility: robust spread of our scans, else the spread of TSM's values
    local sigma = 0
    if not vendor then
        if m.hist and #m.hist >= 3 then
            local med = AF.Median(m.hist)
            local devs = {}
            for i = 1, #m.hist do devs[i] = math.abs(m.hist[i] - med) end
            sigma = (med and med > 0) and 1.4826 * (AF.Median(devs) or 0) / med or 0.15
        elseif m.marketNow and m.histAvg and m.marketNow > 0 and m.histAvg > 0 then
            -- no scans: how far the 2-week market has moved from the 2-month average
            sigma = math.abs(m.marketNow / m.histAvg - 1)
        else
            sigma = 0.15
            note("volatility unknown, assuming +/-15%")
        end
    end
    a.sigma = sigma

    -- Sell speed: your realistic share of the item's daily sales
    local myRate
    if not vendor and m.soldPerDay and m.soldPerDay > 0 then myRate = m.soldPerDay * s.sellShare end
    if not vendor and m.tsmLoaded and not m.soldPerDay and not m.saleRate then
        veto("nosales", "no sales data")
    end

    -- 5. Deposits lost to postings that expire, per unit sold
    local fee = 0
    if not vendor and m.deposit and m.deposit > 0 then
        local rate = m.saleRate
        if not rate then
            rate = 0.25
            note("sale rate unknown, assuming 1 in 4 postings sells")
        end
        rate = math.max(0.05, math.min(1, rate))
        fee = m.deposit * (1 / rate - 1)
    end
    a.fee = fee

    -- 4. Gold limits for this item
    local gold = m.gold or 0
    local budget
    if vendor then
        budget = gold -- vendor flips sell instantly at a fixed price
    else
        local capital = gold + (m.exposure or 0)
        budget = math.min(gold, s.maxItemShare * capital - (m.heldCost or 0), gold - s.keepLiquid * capital)
    end
    budget = math.max(0, budget)
    a.budget = budget
    if m.ignoreBudget then budget = math.huge end

    -- 3. Required ROI rises with volatility and with time to sell
    local volPrem = vendor and 0 or math.min(0.25, 0.5 * sigma)
    local function hurdle(days)
        if vendor then return s.minROI end
        return s.minROI + volPrem + math.min(0.20, 0.01 * (days or s.maxDays))
    end
    -- 2. Bad case for the downside gate
    local drop = vendor and 0 or math.min(0.5, math.max(0.10, sigma))
    local p20 = (not vendor and m.hist and #m.hist >= 5) and percentile(m.hist, 0.2) or nil

    -- A falling market is priced in: the 2-week market vs the 2-month average gives a
    -- daily rate (the two averages sit roughly 23 days apart), applied over the days
    -- you'd hold the item. Rising markets get no credit (conservative).
    local drift = 0
    if not vendor and m.marketNow and m.histAvg and m.marketNow > 0 and m.histAvg > 0 then
        drift = math.min(0, (m.marketNow / m.histAvg - 1) / 23)
    end
    a.drift = drift
    local function prices(top, hold)
        local exit = (top - (vendor and 0 or undercutStep(top, s))) * (1 + drift * ((hold or s.maxDays) + 1))
        local net = exit * (1 - cut) - fee
        local bad = exit * (1 - drop)
        if p20 and p20 < bad then bad = p20 end
        local badNet = vendor and net or (bad * (1 - cut) - fee)
        return exit, net, bad, badNet
    end

    local entries = m.entries
    if not entries or #entries == 0 then
        -- listings not known (TSM snapshot): assume enough at the lowest price, verify live
        entries = { { unit = m.lowest or pre, qty = 1e9 } }
        a.unverified = true
    end

    if m.buyAll then
        -- Buyouts: buy every listing. You then own the supply, so the exit is the
        -- reference price (no competing listing left).
        local qty, cost = 0, 0
        for _, e in ipairs(entries) do
            qty = qty + e.qty
            cost = cost + e.qty * e.unit
        end
        local days = myRate and qty / myRate or nil
        local exit, net, bad, badNet = prices(pre, days)
        local req = hurdle(days)
        local avg = qty > 0 and cost / qty or 0
        a.exit, a.exitSource, a.net, a.bad, a.req = exit, src, net, bad, req
        a.qty, a.cost, a.avgCost, a.days, a.limit = qty, cost, avg, days, "buying every listing"
        a.cutoff = math.min(net / (1 + req), badNet)
        a.profit = qty * net - cost
        a.roi = cost > 0 and a.profit / cost or 0
        a.unitProfit = net - avg
        if cost > budget then
            veto("budget", "costs more than your gold limits allow (" .. money(budget) .. ")")
        end
        if avg > badNet then
            veto("downside", string.format("loses money if the price drops %d%%", round(drop * 100)))
        elseif a.roi < req then
            veto("margin", string.format("ROI %d%% is under the %d%% this risk needs", round(a.roi * 100), round(req * 100)))
        end
    else
        local sellCap
        if vendor then
            sellCap = 1e9
        elseif myRate then
            sellCap = math.max(1, math.floor(myRate * s.targetDays))
        else
            sellCap = 5
            note("sell speed unknown, capped at 5")
        end

        -- The exit depends on what's left listed after you buy, which depends on the
        -- cutoff, which depends on the exit: iterate to a stable answer.
        -- first guess at time to sell: a full allowed buy (refined once qty is known)
        local initDays = myRate and (sellCap / myRate) or nil
        local wall, days = nil, initDays
        local exit, net, bad, badNet, req, cutoff, qty, cost, limit
        for _ = 1, 5 do
            local top = (wall and wall < pre) and wall or pre
            exit, net, bad, badNet = prices(top, days)
            req = hurdle(days)
            cutoff = math.min(net / (1 + req), badNet)
            qty, cost, limit = 0, 0, nil
            local leftover = 0
            for _, e in ipairs(entries) do
                if e.unit > cutoff then break end
                local take = math.min(e.qty, sellCap - qty, math.floor((budget - cost) / e.unit))
                if take < 0 then take = 0 end
                if take > 0 then
                    qty = qty + take
                    cost = cost + take * e.unit
                end
                if take < e.qty then
                    leftover = leftover + (e.qty - take)
                    limit = limit or ((qty >= sellCap) and "sell speed" or "gold limits")
                end
            end
            -- The price you'll actually be competing with. Walk what stays listed after
            -- your purchase (cheap stock you didn't buy, then everything above). Stock the
            -- market sells within a day won't hold your price down; the first price where
            -- more than a day's sales are still waiting does.
            local newWall
            if not vendor and not a.unverified then
                local threshold = m.soldPerDay or 0
                local acc, bought = 0, qty
                for _, e in ipairs(entries) do
                    local left = e.qty
                    if bought > 0 then
                        local t = math.min(bought, left)
                        left, bought = left - t, bought - t
                    end
                    if left > 0 then
                        acc = acc + left
                        if acc > threshold then
                            newWall = e.unit
                            break
                        end
                    end
                end
                -- cheap stock you couldn't buy is itself what you'd compete with
                if newWall and newWall <= cutoff and leftover > 0 then a.glut = leftover end
            end
            local newDays = vendor and 0 or (myRate and (qty > 0 and qty / myRate or initDays)) or nil
            if newWall == wall and newDays == days then break end
            wall, days = newWall, newDays
        end
        days = vendor and 0 or ((myRate and qty > 0) and qty / myRate or nil)

        a.exit, a.net, a.bad, a.req, a.cutoff = exit, net, bad, req, cutoff
        a.exitSource = (wall and wall < pre) and "cheapest competing listing" or src
        a.wall = wall
        a.qty, a.cost, a.days = qty, cost, days
        a.limit = limit or "available listings"
        a.avgCost = qty > 0 and cost / qty or nil
        a.profit = qty * net - cost
        a.roi = cost > 0 and a.profit / cost or 0
        a.unitProfit = a.avgCost and (net - a.avgCost) or 0

        if qty == 0 then
            local first = entries[1]
            if cutoff <= 0 then
                veto("margin", "can't resell above its costs")
            elseif a.glut then
                veto("glut", string.format("%d cheap units would be left to undercut you", a.glut))
            elseif first and first.unit <= cutoff and budget < first.unit then
                veto("budget", "over your gold limits (" .. money(budget) .. " for this item)")
            else
                veto("margin", "nothing listed at or under the safe price (" .. money(cutoff) .. ")")
            end
        end
    end

    -- 6. Checks that apply to both
    if not vendor then
        if a.days and a.days > s.maxDays then
            veto("slow", string.format("about %d days to sell", round(a.days)))
        end
        if m.marketNow and m.histAvg and m.histAvg > 0 then
            if m.marketNow > m.histAvg * PUMP_RATIO then
                veto("pump", string.format("market %d%% above its 2-month average (possible reset)",
                    round((m.marketNow / m.histAvg - 1) * 100)))
            elseif m.marketNow < m.histAvg * (1 - (s.steepDrop or 0.20)) then
                veto("falling", string.format("market down %d%% from its 2-month average",
                    round((1 - m.marketNow / m.histAvg) * 100)))
            end
        end
    end
    -- Minimum profit worth the effort scales with your capital (0.5% of it, at least
    -- 1 silver), capped at your minProfit setting.
    local capital = gold + (m.exposure or 0)
    local minProfit = math.min(s.minProfit or 0, math.max(s.minProfitFloor or 100, (s.minProfitShare or 0.005) * capital))
    a.minProfit = minProfit
    if (a.qty or 0) > 0 and (a.profit or 0) < minProfit then
        veto("small", "profit under " .. money(minProfit) .. " (your minimum)")
    end
    if m.ignoreBudget and (a.cost or 0) > a.budget then
        a.overBudget = true
        note("needs more gold than your limits allow (" .. money(a.budget) .. " for this item)")
    end

    a.profitPerDay = (a.profit or 0) / math.max(1, a.days or s.maxDays)
    a.rejected = #a.vetoes > 0
    return a
end
