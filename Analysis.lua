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
function AF.PushHistory(hist, value, now, size)
    hist.v = hist.v or {}
    hist.v[#hist.v + 1] = value
    while #hist.v > size do table.remove(hist.v, 1) end
    hist.t = now
end

function AF.HistoryValue(hist)
    if not hist or not hist.v or #hist.v == 0 then return nil, 0 end
    return AF.Median(hist.v), #hist.v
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
