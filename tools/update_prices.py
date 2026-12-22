#!/usr/bin/env python3
"""
update_prices.py - refreshes the price file the Auction Flipper addon reads.

Downloads the latest hourly snapshot of ONE auction house from auctionhouse.tk.gg
(free, no key; it reads Blizzard's hourly auction data and estimates sales) and
writes Data.lua into the addon's folder. The game loads that file at login or
/reload. Nothing here touches the game itself.

    python tools/update_prices.py            refresh now (skips if under 50 minutes old)
    python tools/update_prices.py --force    refresh even if the file is fresh

Run it hourly with Windows Task Scheduler (see README), or by hand before you play.
Needs Python 3.8+; no extra packages.

What the addon gets for every item (prices in copper, per unit):
    ref       the going lowest price: median of the last 8 hourly lowest prices
    paid      average price buyers actually paid in the last 24 hours (0 = no sales)
    sold      units sold in the last 24 hours (estimated by the feed)
    ask/ask2  lowest and second-lowest listed price at the snapshot
    stable    1 if the lowest price held steady over those 8 hours
    single    1 if the item sells one per listing (not a stackable commodity)
    listings  number of listings
    depth     units listed within 5% of the lowest price (how thick the floor is)
    listed    units listed in total
"""
import argparse
import gzip
import json
import os
import sys
import tempfile
import time
import urllib.error
import urllib.request

# --- settings -----------------------------------------------------------------
REGION = "us"
HOUSE_ID = 114            # Normal ruleset: Alliance 111, Horde 114, Blackwater 117
ADDON_DIR = r"C:\Program Files (x86)\World of Warcraft\_forever_\Interface\AddOns\AuctionFlipper"

FEED = "https://auctionhouse.tk.gg"
USER_AGENT = "AuctionFlipper-updater/1.0 (personal WoW Forever addon; one request an hour)"
MIN_AGE_MINUTES = 50      # the feed asks for at most one poll an hour per house
WINDOW = 8                # hours of lowest prices used for the reference price
STABLE_SPREAD = 1.15      # 75th/25th percentile of those hours must stay within this

HERE = os.path.dirname(os.path.abspath(__file__))
LOG = os.path.join(HERE, "update_prices.log")


def log(msg):
    line = time.strftime("%Y-%m-%d %H:%M:%S ") + msg
    try:
        print(line)
    except Exception:
        pass                      # no console under pythonw
    try:
        old = []
        if os.path.exists(LOG):
            with open(LOG, "r", encoding="utf-8") as f:
                old = f.readlines()[-200:]
        with open(LOG, "w", encoding="utf-8") as f:
            f.writelines(old + [line + "\n"])
    except Exception:
        pass


def fetch(url):
    req = urllib.request.Request(url, headers={
        "User-Agent": USER_AGENT, "Accept": "application/json", "Accept-Encoding": "gzip"})
    with urllib.request.urlopen(req, timeout=60) as resp:
        body = resp.read()
        if (resp.headers.get("Content-Encoding") or "").lower() == "gzip":
            body = gzip.decompress(body)
        return body


def reference(hourly):
    """Going price and whether it has been steady, from hourly lowest prices (oldest first)."""
    w = sorted(x for x in hourly[-WINDOW:] if x)
    n = len(w)
    if n == 0:
        return None, False
    ref = w[n // 2] if n % 2 else (w[n // 2 - 1] + w[n // 2]) / 2
    if n < 6:
        return ref, False
    q25 = w[int(round(0.25 * (n - 1)))]
    q75 = w[int(round(0.75 * (n - 1)))]
    return ref, q75 <= STABLE_SPREAD * q25


def build(house):
    """Turns the feed's whole-house answer into {id: row} plus header info."""
    fields = house["f"]
    idx = {name: i for i, name in enumerate(fields)}
    rows = {}
    for it in house["items"]:
        o = it.get("o") or []

        def val(name):
            i = idx.get(name)
            return o[i] if i is not None and i < len(o) else None

        ask = val("ask")
        ref, stable = reference(it.get("s") or [])
        if not ask or not ref:
            continue
        sold = val("vol24") or 0
        value = val("value24") or 0
        paid = round(value / sold) if sold else 0
        rows[int(it["id"])] = [
            int(round(ref)), int(paid), int(sold), int(ask), int(val("ask2") or 0),
            1 if stable else 0, 1 if it.get("nc") else 0, int(val("listings") or 0),
            int(val("depth5") or 0), int(val("listed") or 0),
        ]
    snap = int((house.get("house", {}).get("snapshot") or house.get("t") or 0) / 1000)
    return rows, snap


def lua(rows, snap, key, fetched):
    out = [
        "-- Written by tools/update_prices.py. Do not edit: it is replaced on every update.",
        "-- Prices: auctionhouse.tk.gg, derived from Blizzard's hourly auction house data.",
        "AuctionFlipperData = {",
        "    v = 2,",
        f"    t = {snap},",
        f"    fetched = {fetched},",
        f'    house = "{key}",',
        '    source = "auctionhouse.tk.gg",',
        f"    count = {len(rows)},",
        "    -- [itemID] = { ref, paid, sold, ask, ask2, stable, single, listings, depth, listed }",
        "    items = {",
    ]
    for item_id in sorted(rows):
        out.append(f"[{item_id}]={{{','.join(str(x) for x in rows[item_id])}}},")
    out += ["    },", "}", ""]
    return "\n".join(out)


def last_fetch(path):
    try:
        with open(path, "r", encoding="utf-8") as f:
            head = f.read(600)
        for line in head.splitlines():
            line = line.strip()
            if line.startswith("fetched ="):
                return int(line.split("=")[1].strip(" ,"))
    except Exception:
        pass
    return 0


def main():
    ap = argparse.ArgumentParser(description="Refresh the Auction Flipper price file.")
    ap.add_argument("--force", action="store_true", help="refresh even if the file is under 50 minutes old")
    ap.add_argument("--from-file", help="build from a saved whole-house JSON instead of downloading")
    ap.add_argument("--out", help="where to write Data.lua (default: the addon folder)")
    args = ap.parse_args()

    key = f"{REGION}-2-{HOUSE_ID}"
    out_path = args.out or os.path.join(ADDON_DIR, "Data.lua")
    out_dir = os.path.dirname(os.path.abspath(out_path))
    if not os.path.isdir(out_dir):
        log(f"FAILED: folder not found: {out_dir}  (edit ADDON_DIR at the top of this script)")
        return 2

    now = int(time.time())
    if not args.force and not args.from_file:
        age = (now - last_fetch(out_path)) / 60
        if age < MIN_AGE_MINUTES:
            log(f"skipped: prices were fetched {age:.0f} minutes ago (the feed updates hourly)")
            return 0

    try:
        if args.from_file:
            with open(args.from_file, "rb") as f:
                body = f.read()
        else:
            body = fetch(f"{FEED}/api/m/{key}")
        house = json.loads(body)
        rows, snap = build(house)
    except urllib.error.HTTPError as e:
        log(f"FAILED: the feed answered HTTP {e.code} {e.reason}; keeping the old prices")
        return 1
    except Exception as e:
        log(f"FAILED: {type(e).__name__}: {e}; keeping the old prices")
        return 1
    if len(rows) < 500:
        log(f"FAILED: only {len(rows)} items in the answer, which looks wrong; keeping the old prices")
        return 1

    # a file built from a saved download doesn't count as a fetch, so the next real
    # update is never skipped as "too soon"
    text = lua(rows, snap, key, 0 if args.from_file else now)
    fd, tmp = tempfile.mkstemp(dir=out_dir, prefix="Data.", suffix=".tmp")
    try:
        with os.fdopen(fd, "w", encoding="utf-8", newline="\n") as f:
            f.write(text)
        os.replace(tmp, out_path)       # swap in one step so the game never sees half a file
    except Exception as e:
        try:
            os.remove(tmp)
        except Exception:
            pass
        log(f"FAILED writing {out_path}: {type(e).__name__}: {e}")
        return 1

    stable = sum(1 for r in rows.values() if r[5])
    age = (now - snap) / 60 if snap else 0
    log(f"ok: {len(rows)} items ({stable} with a steady price), snapshot {age:.0f} minutes old -> {out_path}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
