#!/usr/bin/env python3
"""
pull_market.py - one-off, read-only data pull for the Auction Flipper rebuild.

Downloads the current state and the price history of ONE auction house from two
free, public WoW: Forever price feeds and saves the raw responses next to this
script, in market_data/. It does not touch the game, the addon or anything else.

    python tools/pull_market.py

Both feeds read Blizzard's hourly auction house snapshots and need no key:
  auctionhouse.tk.gg   whole house, plus sales estimated from listings that vanish
  umbralmarket.com     whole house, plus daily history of every item

About 20 small requests, a few MB in total, spaced out to stay polite.
Needs Python 3.8 or newer; no extra packages.
"""
import gzip
import json
import os
import sys
import time
import urllib.error
import urllib.request

# --- which auction house ---------------------------------------------------------
REGION = "us"
HOUSE_ID = 114            # Normal ruleset: Alliance 111, Horde 114, Blackwater 117
FACTION = "horde"
TK_KEY = f"{REGION}-2-{HOUSE_ID}"

# A few items to pull in full hourly detail (30 days of hourly prices, estimated
# sales and the current listing ladder), chosen to cover the cases we care about.
SAMPLE_ITEMS = [
    2589, 2770, 2459, 10940,             # fast sellers: Linen Cloth, Copper Ore, Swiftness Potion, Strange Dust
    7989, 18333, 18332, 11737, 12958,    # valuable recipes and librams (several fell hard in a week)
    16713, 15282, 16673,                 # valuable gear (two fell from ~9g to ~2g in a week)
    264082, 264074, 264055,              # new Forever items the old logic picked, which then collapsed
]

USER_AGENT = "AuctionFlipper-datapull/0.1 (personal WoW Forever addon project; one-off pull)"
OUT_DIR = os.path.join(os.path.dirname(os.path.abspath(__file__)), "market_data")
PAUSE = 2.0               # seconds between requests
TIMEOUT = 30              # seconds to wait for one response


def fetch(url):
    """GET a URL. Returns (bytes or None, note)."""
    req = urllib.request.Request(url, headers={
        "User-Agent": USER_AGENT,
        "Accept": "application/json",
        "Accept-Encoding": "gzip",
    })
    try:
        with urllib.request.urlopen(req, timeout=TIMEOUT) as resp:
            body = resp.read()
            if (resp.headers.get("Content-Encoding") or "").lower() == "gzip":
                body = gzip.decompress(body)
            return body, f"HTTP {resp.status}"
    except urllib.error.HTTPError as e:
        detail = ""
        try:
            detail = e.read()[:200].decode("utf-8", "replace").replace("\n", " ")
        except Exception:
            pass
        return None, f"HTTP {e.code} {e.reason} {detail}".strip()
    except Exception as e:  # DNS failure, timeout, TLS problem...
        return None, f"{type(e).__name__}: {e}"


def pull(label, url, filename, manifest):
    """Download one URL into market_data/<filename>. Returns the parsed JSON or None."""
    body, note = fetch(url)
    entry = {"label": label, "url": url, "file": filename, "result": note, "bytes": 0}
    manifest["requests"].append(entry)
    if body is None:
        print(f"  FAILED  {label:34s} {note}")
        return None
    with open(os.path.join(OUT_DIR, filename), "wb") as f:
        f.write(body)
    entry["bytes"] = len(body)
    data = None
    try:
        data = json.loads(body)
    except Exception:
        entry["result"] += " (not JSON)"
    print(f"  ok      {label:34s} {len(body) / 1024:8.0f} KB   {entry['result']}")
    time.sleep(PAUSE)
    return data


def unreachable(manifest, first):
    """True if the last two requests since index `first` got no HTTP answer at all."""
    recent = manifest["requests"][first:][-2:]
    return len(recent) == 2 and all(not r["result"].startswith("HTTP") for r in recent)


def find_set(node, house_id):
    """Umbral groups houses into realm 'sets' (A-E). Find the set holding our house."""
    if isinstance(node, dict):
        letter = node.get("set")
        if isinstance(letter, str) and len(letter) == 1 and holds(node, house_id):
            return letter.upper()
        for value in node.values():
            found = find_set(value, house_id)
            if found:
                return found
    elif isinstance(node, list):
        for value in node:
            found = find_set(value, house_id)
            if found:
                return found
    return None


def holds(node, house_id):
    """True if house_id appears as a value anywhere inside node."""
    if isinstance(node, dict):
        return any(holds(v, house_id) for v in node.values())
    if isinstance(node, list):
        return any(holds(v, house_id) for v in node)
    return node == house_id or node == str(house_id)


def main():
    os.makedirs(OUT_DIR, exist_ok=True)
    manifest = {
        "pulled_at": int(time.time()),
        "pulled_at_text": time.strftime("%Y-%m-%d %H:%M:%S %z"),
        "region": REGION, "house": HOUSE_ID, "faction": FACTION,
        "requests": [],
    }
    print(f"Saving to {OUT_DIR}")

    print("\nauctionhouse.tk.gg")
    tk = "https://auctionhouse.tk.gg"
    first = len(manifest["requests"])
    pull("whole house", f"{tk}/api/m/{TK_KEY}", "tk_house.json", manifest)
    for item_id in SAMPLE_ITEMS:
        if unreachable(manifest, first):
            print("          (this feed isn't answering; skipping the rest of it)")
            break
        pull(f"item {item_id} (30 days, hourly)",
             f"{tk}/api/m/{TK_KEY}/item/{item_id}?hours=720",
             f"tk_item_{item_id}.json", manifest)

    print("\numbralmarket.com")
    um = "https://umbralmarket.com/api/forever/v1"
    first = len(manifest["requests"])
    houses = pull("list of houses", f"{um}/houses?region={REGION}", "umbral_houses.json", manifest)
    realm_set = find_set(houses, HOUSE_ID) if houses is not None else None
    if not realm_set:
        realm_set = "B"   # the Normal ruleset in the feed's own example
        print("          (couldn't read the realm set from the list; trying set B)")
    manifest["umbral_set"] = realm_set
    pull("whole house",
         f"{um}/items?region={REGION}&set={realm_set}&faction={FACTION}",
         "umbral_items.json", manifest)
    if unreachable(manifest, first):
        print("          (this feed isn't answering; skipping the rest of it)")
    else:
        pull("daily history, every item",
             f"{um}/history?region={REGION}&house={HOUSE_ID}",
             "umbral_history.json", manifest)

    with open(os.path.join(OUT_DIR, "manifest.json"), "w", encoding="utf-8") as f:
        json.dump(manifest, f, indent=2)

    good = sum(1 for r in manifest["requests"] if r["bytes"] > 0)
    total = len(manifest["requests"])
    size = sum(r["bytes"] for r in manifest["requests"]) / (1024 * 1024)
    print(f"\nDone: {good} of {total} downloads worked, {size:.1f} MB saved.")
    if good < total:
        print("Some downloads failed. The lines marked FAILED above say why.")
    return 0 if good else 1


if __name__ == "__main__":
    sys.exit(main())
