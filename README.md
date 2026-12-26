# Auction Flipper (WoW: Forever, interface 16001)

Flags auction listings that are far under an item's usual price, tells you what to
relist them for, counts the auction house cut and the listing deposit in every profit
figure, and keeps a scorecard of what each flip actually made.

Buying is never automated. The addon finds and explains; you click **Buy** and
**Confirm**. (Blizzard requires a real click for every purchase, post and cancel, and
a bot would break their rules.)

## How it decides (v0.2)

Earlier versions compared the lowest price with an average (TradeSkillMaster's market
value). Replayed on this auction house's own history, about half of those "deals" could
not be sold above cost a week later: averages lag while recipes and new items fall.

v0.2 uses one pattern, the only one that made money when replayed on the Normal Horde
house's data:

> **One listing far under a price that has held steady for hours, on an item that
> sells every day, while the next listing is still at the old price.**

An item's listings pass only when all of this is true:

| Check | Default | Setting |
| --- | --- | --- |
| Sells one per listing (stackables: see Bulk below) | | |
| Not a weapon or armor | on | `includeGear` |
| Lowest price steady over the last 8 hourly snapshots | required | |
| Sold in the last day | 5 or more | `minSold` |
| Cheapest listing under the usual price by | 25% or more | `minDiscount` |
| The next listing is still at | 90% or more of the usual price | `holdShare` |
| Listings under the usual price | 3 at most (more = the price is falling) | `maxCheap` |
| Profit after the cut and deposit | 5 silver or more | `minProfit` |
| Return on the gold spent | 15% or more | `minROI` |
| Price file age | 3 hours at most | `maxDataHours` |

**The second rule** lets a smaller discount through on an item that sells faster. All the
other checks stay the same. Switch it off with `/flip set secondRule off`.

| Check | Default | Setting |
| --- | --- | --- |
| Cheapest listing under the usual price **and** under what buyers paid this week by | 20% or more | `secondDiscount` |
| The next price up is still at | 95% or more of the usual price | `secondHold` |
| Sold in the last day | 10 or more | `secondSold` |

**Thin deals.** A first-rule deal that isn't also 25% under what buyers paid this week is
marked **thin** in Deals, Buy, the popup and the scorecard. Thin deals still earned in
testing, only about half as much per gold spent, so take the others first when gold is
short. `/flip set paidCheck on` hides them.

The paid price for the week is collected by `update_prices.py`, because the feed only gives
the last 24 hours. It covers one more day each day until it reaches seven
(`/flip data` shows how many).

Your own limits are applied on top: one buy may use at most 25% of your gold
(`maxItemShare`), and **Only what I can afford** hides anything over that.

### Bulk: cheap groups of trade goods

Stackable trade goods (ore, herbs, cloth, leather ...) get their own rule and their own
view. A **group of units under the usual price, with the old price still standing right
behind it**, is bought whole and relisted just under the next listing.

| Check | Default | Setting |
| --- | --- | --- |
| Lowest price steady over the last 8 hourly snapshots | required | |
| Units sold in the last day | 100 or more | `bulkMinSold` |
| Cheapest units under the usual price by | 20% or more | `bulkDiscount` |
| The group = every unit under 90% of the usual price | | `holdShare` |
| Group size | at most 10% of a day's sales (more = the price is falling) | `bulkShare` |
| Profit and return on the whole group, after cut and deposit | 5 silver, 15% | `minProfit`, `minROI` |

The group has to be bought whole: any cheap units left behind stay listed in front of
yours. That is why a group over your per-buy limit is hidden, not shrunk, and why the
Buy view warns on a partial quantity.

### Resets: buying the floor to raise the price

Off by default (the **Resets** box in Bulk). A reset buys nothing cheap: it buys every
unit of a stackable up to a gap in the listings and relists just under the next price,
above the usual price. It is a bet that the price holds until your stock sells.

| Check | Default | Setting |
| --- | --- | --- |
| Steady price, 100+ sold a day | required | `bulkMinSold` |
| Units bought | at most 3% of a day's sales | `resetShare` |
| Planned sale price | at most 30% over the usual price | `resetMax` |
| Profit and return if it all sells, after cut and deposit | 5 silver, 15% | `minProfit`, `minROI` |

Every reset shows two numbers: the profit if it all sells at the raised price, and the
result if it has to go back out at the usual price (a loss: the 5% cut plus a deposit).

Why the limits are tight, from this house's own history (one day; 40 times a trade
good's lowest price jumped 15%+ after six steady hours): the price was still 10%+ up
three hours later about half the time, but while it was up, units sold at about a fifth
of the normal rate, and new listings arrive roughly twice as fast as things sell. And
on busy goods the listings climb a copper at a time with no gap: lifting Copper Ore by
10% meant buying 4,839 units (a fifth of a day's sales) for 93g, with nothing above it
priced to pay for the cut. Resets are for thin floors with a real gap above them.

Needs the price file written by the current `update_prices.py` (it adds how thick each
floor is). Untested in live play, like the Bulk rule.

### Profit, with the cut and the deposit

    profit = resale price x (1 - 5% cut) - buy price - deposit x failed postings

- **Resale price** is one undercut under the next listing, never above the usual
  price, and never more than 5% above what buyers paid on average in the last day.
- **The deposit** is paid when you post and returned only if the auction sells. A flip
  that sells first time loses no deposit; each posting that expires (or that you
  cancel) loses one. By default every flip is charged one lost deposit
  (`/flip set failPosts 1`); set 0 to ignore deposits or 2 to be stricter.
- Forever's deposit formula isn't published, so nothing is assumed for good. When the
  auction house opens the addon asks the game what posting a few common items would
  cost and measures the rate; when you pick an item in **Sell**, the game's exact
  deposit for it is remembered. Until then a cautious guess is used and the Deals list
  marks the deposit with `~`. `/flip deposit` shows what is known.

### Crafts: what your recipes cost and earn

Open each of your profession windows once: the addon saves the recipes you know (per
character). Prices come from the hourly price file. For up-to-the-minute numbers, open the
auction house and press **Update prices now** in the Crafts view: it looks up the live
listings of every material and crafted item. Nothing is scanned unless you press it.

    craft profit = sale price x (1 - 5% cut) - lost deposit - materials

- **Materials** cost what the needed quantity costs walking up the listings (your own
  left out), not the lowest price times the quantity. A vendor's price is used when it is
  lower: visit the vendor once, or it is taken from Auctionator if that is installed.
  Only goods a vendor always has in stock count.
- **Sale price** is just under the cheapest other listing, never more than 5% above what
  buyers paid on average in the last day. When a vendor pays more than the auction house
  would leave you, the vendor price is used and marked.
- Live prices are used until they are over an hour old and a newer price file is loaded.
  Every price shows its age.
- The live update waits a few seconds whenever you or another addon use the auction house, and
  while you are looking at an item in Buy.
- Weapons and armor you craft use the hourly price file, unless a live scan has seen them
  before you press the button (they can't be looked up without a browse, which would replace the results
  on your screen).
- Enchants make no item, so only their cost is shown. Materials you could craft yourself
  are priced as bought.

The same sum is shown in the profession window under the reagents (hover it for every
material), below Auctionator's lines if you have those. The profit is a little lower than
Auctionator's because the deposit is counted. `/flip set craftInfo off` hides it.

### Gear

Off by default (the **Gear** box in Deals turns it on), for two reasons. The price file
keeps one price per item, so every "of the Bear / of the Owl" version of a piece shares
one usual price, the cheapest version's. And most gear barely sells: on a typical day
about two thirds of the gear listed sells fewer than 5, which the rule requires. In
game, gear is listed under keys that carry its level and suffix; the addon learns those
from sweeps of the auction house (or by name), saves them between sessions, and looks up
all versions of a piece together, so the Buy view shows which version each listing is.

`/flip why` followed by a shift-clicked item prints what the price file says about it,
its live listings, and every reason the rule says no.

### Item tooltips

Hover any item to see what you would receive for it, for one and for the
stack under the mouse, after the 5% cut (the deposit is not taken off, since it comes back
when the auction sells). The stack line assumes the whole stack sells at that price. Soulbound
items only show the usual price. `/flip set tooltip off` hides all of it.

## Price file

Addons can't reach the internet, so prices are downloaded outside the game by
`tools\update_prices.py` and written to `Data.lua` in the addon folder. The game reads
that file at login and on `/reload`.

Source: [auctionhouse.tk.gg](https://auctionhouse.tk.gg), which reads Blizzard's hourly
auction data for each Forever house and estimates sales. Free, no key; it asks for at
most one request an hour per house, which the script enforces.

Run it once by hand (needs Python 3.8+, no extra packages):

    python tools\update_prices.py

Run it every hour automatically (paste into Command Prompt or PowerShell once,
with the path to your copy of this folder):

    schtasks /Create /TN "AuctionFlipper prices" /SC HOURLY /ST 00:35 /TR "pythonw C:\path\to\AuctionFlipper\tools\update_prices.py" /F

- If your Python was installed with the `py` launcher only, use `pyw` instead of `pythonw`.
- Remove it with `schtasks /Delete /TN "AuctionFlipper prices" /F`.
- `tools\update_prices.log` records each run.
- The house is set at the top of the script (`HOUSE_ID = 114`, Normal Horde).
- In game, type `/reload` to pick up a newer file. The status line always shows how
  old the loaded prices are; past 3 hours nothing is called a deal.

## Install

Copy the `.lua` files and `AuctionFlipper.toc` to
`World of Warcraft\_forever_\Interface\AddOns\AuctionFlipper`, run the updater once,
then **fully restart the game** (new addon files are only seen at launch, not on
`/reload`).

Upgrading from v0.1: `Analysis.lua`, `Risk.lua`, `Picks.lua` and `Buyouts.lua` are no
longer used and can be deleted. TradeSkillMaster is no longer needed.

## Using it

Open the auction house and click the **Flipper** tab. Views: **Deals | Bulk |
Crafts | Scorecard | Buy | Sell | Auctions**.

- **Start live scan** checks the watched items over and over while the Flipper tab is
  open. Items that have made you money overall (see the Scorecard) are checked first,
  then items the price file showed low; that first group is checked again about every 15
  seconds. The rest of the watch list follows, up to 100 items per request, and only an
  item whose lowest price is low enough to matter gets a lookup of its own. The status
  line shows how long the last pass took. With **Gear** on, the first scan also has to
  learn how each piece is listed, a corner of the auction house at a time ("learning gear
  listings"); that is saved, so later scans are faster. If the game doesn't answer the
  quick price check, the scan sweeps the auction house instead, and failing that checks
  items one by one (slower, same results). While a scan runs, your own auctions are
  checked for undercuts every 5 minutes instead of every minute (`/flip check` does it
  at once). When an item passes the rule you hear a sound, get a chat
  line and see it in Deals. Your own lookups always go ahead of the scan. Close the
  auction house with a scan running (a trip to the mailbox) and reopen it within 2
  minutes, and the scan carries on from where it was, back on the Flipper tab
  (`/flip set resumeMinutes 5` to allow longer, `0` to turn that off).
- **Scan AH** reads the whole house in one go and runs the same rule on everything.
  The game allows it about once every 15 minutes.
- **Deals** columns: Buy at, Usual, Sell at, Deposit, Profit, Return, Sold/day, Seen.
  Hover a row for the full sum. Filters: max price, rarity, item type, gear, and
  **Only what I can afford**. A deal that hasn't been re-seen for 20 minutes is dropped.
  Buying or posting an item takes it off the list until a fresh lookup finds a deal again.
- **Popup**: tick **Pop up deals with a Buy button** in Deals and type the least profit (in
  gold) you want to hear about. While a scan runs, a deal that would make that much after
  the cut and deposit appears in its own small window. A single item is bought with one
  click, at the price shown. A stackable takes two clicks on the same button, because the
  game quotes a firm price first. **Skip** hides that item at that price until you close
  the auction house; it stays in the list. The scan waits ten seconds when a deal pops up,
  and while your mouse is on the window. Go for it later than that and the listing is looked
  up again first: the button reads **Checking...** for a moment, then **Buy**. (The game
  ignores a purchase when anything has browsed the auction house since the listing was looked
  up, and the scan browses all the time.) If a purchase fails, the window says why, checks
  whether the listing is still there, and offers it again if it is. Resets never pop up. All
  the Deals filters (max price, rarity, item type, gear, what you can afford) apply to it,
  for stackables too, where the max price is for the whole group. Drag the window to move it.
- **Bulk**: press **Scan trade goods**. It cycles through stackable trade goods (tick
  **Other stackables too** for potions, food and the rest) and lists every cheap group
  that passes: Units, Buy all for, Avg each, Sell each, Deposit, Profit, Return. Click a
  row and the Buy view fills in the group's quantity. One scan runs at a time: starting
  this one pauses the Deals live scan, and the other way round.
- **Crafts**: every recipe you know with its craft cost, sale price, profit, return and
  how many sell a day, best profit first. Hover a row for the full sum. **Update prices
  now** looks everything up again.
- **Buy**: click a deal to load its live listings, with time left on each. The verdict
  line says BUY or NOT A BUY and why. Press **Buy...**, check the confirm bar, then press
  the same button again (it now reads **Confirm**). Buying something the rule rejected
  is allowed, and is marked on the scorecard. The live scan pauses while you are here.
  To buy several listings of a single item, drag over them (shift-click picks a range,
  ctrl-click adds one), press **Buy 3...**, then click the same button once per listing:
  the game takes one purchase per real click, so one click cannot buy them all, but the
  mouse never has to move. A listing that has just sold is skipped.
- **Sell**: pick a bag item. The price box is filled with the suggestion: just under
  the cheapest other listing; if a few cheap listings sit under the old price, just
  under the old price instead (let them sell first); never under what the item cost
  you. It shows the deposit, what you receive after the cut, the profit against what
  you paid, and what a failed posting would do to your break-even.
- **Auctions**: your listings, undercut alerts, two-click cancel (cancelling forfeits
  the deposit, and the scorecard records it).
- **Scorecard**: every purchase made in Buy, what the rule expected, and what happened.
  Sales and expiries are read from your auction mail, so open the mailbox to update it.
  Shift-right-click a row to remove a purchase you used or vendored.

## Commands

    /flip                 open/close the Flipper tab (a window if the AH is closed)
    /flip live            start/stop the live scan
    /flip bulk            open the Bulk view
    /flip crafts          open the Crafts view
    /flip scan            one full scan
    /flip why <item>      why an item is or isn't a deal right now (shift-click it)
    /flip data            price file age and size
    /flip deposit         what is known about deposits
    /flip score           open the scorecard        /flip score reset   clear it
    /flip check           check your auctions for undercuts
    /flip scale 1.2       auction house window size (0.6 to 1.6)
    /flip config          list settings             /flip set <name> <value>

Gold amounts are in gold (`/flip set minProfit 0.1` = 10 silver); percentages in
percent (`/flip set minDiscount 30`).

## What was tested, and what wasn't

- The rule was replayed on hourly data from the Normal Horde house. Over 30 days on
  nine items: buying a cheap listing while the next listing was still at the old price
  gave 50 buys, 30% of them losers, +9% on the gold spent; when the next listing was
  cheap too, 37 buys, 73% losers, -18%. Over one day on the whole house: the cheap
  one-offs that somebody bought within 6 hours returned +21% (13% losers, about 6g an
  hour across the whole house, one unit each); the ones nobody bought lost 81% of the
  time. That is a small sample, sales in the feed are estimates, and deposits were not
  in that replay (they are in the addon's numbers).
- The second rule and the thin mark were replayed on 30 days of hourly data for 236 items,
  selling with 8-hour posts overnight: 164 first-rule finds returned +25% (12% losers). The
  88 that were also 25% under the week's paid price returned +33%, the 76 thin ones +16%.
  The second rule added 16 finds, +18%, no losers; without the paid price 38 finds, +14%,
  11% losers. 16 finds is a small sample.
- The Bulk rule has **not** been replayed on history: the hourly feed has prices but not
  how many units sit at each price, which is what the rule needs. What the history did
  show is that cheap lots of stackables are small (typically 20 to 100 units) and most
  are gone within the hour, and that buying a stackable just because its price dipped
  lost more often than it won. The rule's extra conditions (old price still standing,
  group small against daily sales) are there for that reason, but they are untested.
- The code runs end to end against a stand-in for the game's API (scan, buy, sell,
  mail, scorecard, crafts). It has **not** been run in the Forever client, so the scorecard is
  the real test: it shows whether the rule holds with your gold.
- Expect few deals: a handful an hour house-wide, fewer at a small bankroll.

## Files

    Core.lua        settings, saved data, slash commands
    Data.lua        prices (written by tools\update_prices.py)
    Reference.lua   price lookups, deposits, the buying rule, the watch list
    Market.lua      searching, buying, posting, cancelling, undercut checks
    Ledger.lua      purchase and sale records (from auction mail)
    Scanner.lua     live scan, full scan, the Deals list
    Popup.lua       the deal popup with its Buy button
    UI.lua          tab, panel, Deals and Bulk views
    TradeUI.lua     Buy, Sell and Auctions views
    Scorecard.lua   Scorecard view
    Crafts.lua      recipes, material prices, Crafts view, profession window lines
    tools\update_prices.py   hourly price updater
    tools\pull_market.py     one-off research download (not needed to play)

Prices by [auctionhouse.tk.gg](https://auctionhouse.tk.gg).
