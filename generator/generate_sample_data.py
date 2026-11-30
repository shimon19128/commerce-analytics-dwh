"""
Sample-data generator for the Commerce Analytics DWH.

Simulates one year of trading for "Deskora" - a FICTIONAL Israeli Shopify store
selling ergonomic work-from-anywhere gear (four products, four kits) - and writes
the source files EXACTLY in the formats a store owner downloads:

  orders_export_*.csv        Shopify Admin > Orders > Export   (one row per line item,
                             order fields only on the first row, "+0200" timestamps)
  products_export.csv        Shopify Admin > Products > Export (Title only on first variant row)
  meta_ads_export.csv        Meta Ads Manager, daily breakdown, "Amount spent (ILS)"
  google_ads_report.csv      Google Ads UI report (two title lines above the header)
  carrier_invoices.csv       courier invoice lines: actual shipping cost per order (USD)
  supplier_price_list.csv    supplier unit-cost quotes (USD, effective-dated)
  boi_exchange_rates.csv     Bank of Israel representative USD/ILS rate (business days only)

NOTHING HERE IS REAL: the brand, catalogue, customers, orders, ad results and
costs are synthetic. The engine is store-agnostic - a real store plugs in its own
config/ files and exports (see README, "Use it with your own store").

Realistic defects are injected on purpose: overlapping exports (duplicates), a file
re-saved in Excel (unparseable dates), an order split across exports (orphan line),
a draft-order "custom item" (unknown SKU), zero quantity, a USD order from Shopify
Markets, a Meta credit row with negative spend, and a product sold before its
supplier quote was registered. The generator applies the warehouse's data-quality
rules a second time, independently, in Python, and writes data/sample/expected.json -
the oracle the SQL test suite must match exactly.

Deterministic: same seed -> byte-identical files.
Usage:  python generator/generate_sample_data.py [--seed 2026]
"""
from __future__ import annotations

import argparse
import csv
import json
import math
import random
from collections import Counter
from datetime import date, datetime, timedelta
from decimal import ROUND_HALF_UP, Decimal
from pathlib import Path
from zoneinfo import ZoneInfo

ROOT = Path(__file__).resolve().parent.parent
TZ = ZoneInfo("Asia/Jerusalem")
START, END = date(2025, 12, 1), date(2026, 11, 29)
BATCHES = {"batch_01": (date(2025, 12, 1), date(2026, 7, 31)),
           "batch_02": (date(2026, 8, 1), date(2026, 11, 29))}
VAT = Decimal("0.18")                     # Israeli VAT since 2025-01-01; Shopify prices are VAT-inclusive
FREE_SHIPPING_FROM, SHIPPING_FEE = Decimal("199"), Decimal("29")   # simulation assumption

# ---- fictional catalogue -----------------------------------------------------------------------
# sku, Shopify title, handle, type, variants, price now (ILS), price before batch_02 (ILS)
PRODUCTS = [
    ("DSK-STAND360", "Deskora Stand 360 – מעמד מסתובב למחשב נייד", "stand-360", "מוצר בודד", ["שחור", "אפור", "כסוף"], 349, 349),
    ("DSK-KEYFOLD", "Deskora KeyFold – מקלדת מתקפלת", "keyfold", "מוצר בודד", ["לבן", "שחור"], 169, 169),
    ("DSK-MOUSE", "Deskora Silent Mouse – עכבר אלחוטי שקט", "silent-mouse", "מוצר בודד", ["שחור", "לבן"], 79, 69),
    ("DSK-RISER", "Deskora Riser – מגבה מסך מעץ", "riser", "מוצר בודד", ["אלון", "אגוז"], 139, 149),
    ("DSK-KIT-OFFICE", "Deskora Office Kit – מעמד, מקלדת ועכבר", "office-kit", "ערכה", ["כסוף / שחור", "אפור / לבן", "שחור / שחור"], 459, 459),
    ("DSK-KIT-FULL", "Deskora Full Setup – כל המוצרים", "full-setup", "ערכה", ["כסוף / אלון / שחור", "שחור / אגוז / לבן"], 599, 599),
    ("DSK-KIT-HOME", "Deskora Home Kit – מגבה, מקלדת ועכבר", "home-kit", "ערכה", ["אלון / שחור", "אגוז / לבן"], 319, 319),
    ("DSK-KIT-PAIR", "Deskora Pair – מקלדת ועכבר", "pair", "ערכה", ["שחור", "לבן"], 209, 209),
]
KIT_COMPONENTS = {
    "DSK-KIT-OFFICE": ["DSK-STAND360", "DSK-KEYFOLD", "DSK-MOUSE"],
    "DSK-KIT-FULL": ["DSK-STAND360", "DSK-KEYFOLD", "DSK-MOUSE", "DSK-RISER"],
    "DSK-KIT-HOME": ["DSK-RISER", "DSK-KEYFOLD", "DSK-MOUSE"],
    "DSK-KIT-PAIR": ["DSK-KEYFOLD", "DSK-MOUSE"],
}
PAIR_LAUNCH = date(2026, 9, 1)
# Illustrative supplier quotes in USD.
PRICE_LIST = [
    ("DSK-STAND360", date(2025, 11, 1), "31.00"), ("DSK-STAND360", date(2026, 5, 1), "29.40"),
    ("DSK-KEYFOLD", date(2025, 11, 1), "12.80"),
    ("DSK-MOUSE", date(2025, 11, 1), "6.90"), ("DSK-MOUSE", date(2026, 8, 1), "7.30"),
    ("DSK-RISER", date(2025, 12, 15), "14.50"),          # registered two weeks after launch -> COST_MISSING
]
MIX = [("DSK-KIT-OFFICE", .24), ("DSK-STAND360", .19), ("DSK-KEYFOLD", .13), ("DSK-MOUSE", .11),
       ("DSK-RISER", .10), ("DSK-KIT-HOME", .10), ("DSK-KIT-FULL", .07), ("DSK-KIT-PAIR", .06)]
UTM = [("facebook", .38), ("instagram", .14), ("google", .17), ("newsletter", .07), ("tiktok", .05),
       ("ig_bio", .04), ("", .15)]                     # written by a UTM-capture app into "Note Attributes"
META_CAMPAIGNS = [("120210000000001", "Deskora | Prospecting | Office Kit", .5),
                  ("120210000000002", "Deskora | Retargeting | 30d", .3),
                  ("120210000000003", "Deskora | Advantage+ Catalog", .2)]
GOOGLE_CAMPAIGNS = [("21870001", "Search - Brand Deskora", .25), ("21870002", "Search - מעמד למחשב נייד", .40),
                    ("21870003", "PMax - All products", .35)]
CITIES = ["תל אביב", "חיפה", "ירושלים", "רמת גן", "ראשון לציון", "פתח תקווה", "הרצליה", "באר שבע", "נתניה", "רעננה"]
FIRST = ["נועה", "יעל", "דניאל", "איתי", "מאיה", "עומר", "שירה", "רוני", "תמר", "אורי"]
LAST = ["כהן", "לוי", "מזרחי", "פרץ", "ביטון", "אברהם", "פרידמן", "שפירא"]
ORDER_HEADER = ["Name", "Email", "Financial Status", "Paid at", "Fulfillment Status", "Accepts Marketing", "Currency",
                "Subtotal", "Shipping", "Taxes", "Total", "Discount Code", "Discount Amount", "Shipping Method",
                "Created at", "Lineitem quantity", "Lineitem name", "Lineitem price", "Lineitem sku",
                "Lineitem discount", "Billing Name", "Billing City", "Billing Zip", "Billing Country", "Billing Phone",
                "Shipping Name", "Shipping City", "Shipping Country", "Notes", "Note Attributes", "Cancelled at",
                "Payment Method", "Refunded Amount", "Vendor", "Id", "Tags", "Source"]
DEFECTS = {"batch_01": dict(excel_dates=2, custom_items=2, zero_qty=1, orphans=1, usd=1, neg_spend=1, overlap=6),
           "batch_02": dict(excel_dates=1, custom_items=1, zero_qty=1, orphans=1, usd=0, neg_spend=1, overlap=3)}
D2 = Decimal("0.01")


def money(x) -> Decimal:
    return Decimal(str(x)).quantize(D2, rounding=ROUND_HALF_UP)


def pick(rng, items):
    r, acc = rng.random(), 0.0
    for v, w, *_ in items:
        acc += w
        if r <= acc:
            return v
    return items[-1][0]


def days(a: date, b: date):
    while a <= b:
        yield a
        a += timedelta(days=1)


def price_on(sku: str, d: date) -> Decimal:
    p = next(x for x in PRODUCTS if x[0] == sku)
    return Decimal(p[5] if d >= BATCHES["batch_02"][0] else p[6])


def cost_usd_on(sku: str, d: date):
    best = None
    for s, vf, c in PRICE_LIST:
        if s == sku and vf <= d and (best is None or vf > best[0]):
            best = (vf, Decimal(c))
    return best[1] if best else None


def build_fx(rng):
    """Bank of Israel publishes Monday-Friday only (holidays ignored)."""
    fx, r = {}, 3.70
    for d in days(START - timedelta(days=10), END):
        r = min(3.95, max(3.45, r + rng.gauss(0, 0.012)))
        if d.weekday() < 5:
            fx[d] = Decimal(f"{r:.4f}")
    return fx


def volume(rng, d: date) -> int:
    t = (d - START).days
    base = 4.0 + t * 0.022
    season = 1 + 0.6 * math.exp(-((d - date(2026, 11, 27)).days ** 2) / 18)        # Black Friday
    season *= 1.25 if d.month == 9 else 1.0                                          # back to work / school
    weekly = 1.2 if d.weekday() in (6, 0) else (0.55 if d.weekday() == 5 else 1.0)    # Sun/Mon high, Sat low
    return max(0, int(rng.gauss(base * season * weekly, 1.6)))


def generate(seed: int) -> None:
    rng = random.Random(seed)
    fx = build_fx(rng)
    customers, orders = [], []
    seq, oid = 1000, 6400000000000

    for d in days(START, END):
        for _ in range(volume(rng, d)):
            seq += 1
            oid += rng.randint(1000, 9000)
            if customers and rng.random() < 0.18:
                email, cust, city = rng.choice(customers)
            else:
                cust, city = f"{rng.choice(FIRST)} {rng.choice(LAST)}", rng.choice(CITIES)
                email = f"customer{len(customers) + 1:05d}@example.com"
                if rng.random() < 0.07:
                    email = email.capitalize()          # same person, different casing next time
                customers.append((email, cust, city))
            local = datetime(d.year, d.month, d.day, rng.randint(7, 23), rng.randint(0, 59), rng.randint(0, 59), tzinfo=TZ)
            available = [m for m in MIX if m[0] != "DSK-KIT-PAIR" or d >= PAIR_LAUNCH]
            b2b = rng.random() < 0.004
            code, pct, tags, utm = "", Decimal("0"), "", pick(rng, UTM)
            if b2b:
                skus, tags, pct, utm = ["DSK-KIT-OFFICE"], "b2b", Decimal("0.15"), ""
            else:
                skus = list(dict.fromkeys(pick(rng, available) for _ in range(pick(rng, [(1, .82), (2, .18)]))))
                r = rng.random()
                if r < 0.05:
                    code, pct = f"PARTNER-{rng.randint(101, 140)}", Decimal("0.10")
                elif r < 0.17:
                    code, pct = ("BF25", Decimal("0.25")) if d.month == 11 and rng.random() < .5 else ("WELCOME10", Decimal("0.10"))
            lines = []
            for sku in skus:
                p = next(x for x in PRODUCTS if x[0] == sku)
                qty = rng.randint(10, 40) if b2b else pick(rng, [(1, .93), (2, .07)])
                price = price_on(sku, d)
                lines.append([f"{p[1]} - {rng.choice(p[4])}", sku, qty, price, money(price * qty * pct)])
            subtotal = sum(Decimal(l[2]) * l[3] - l[4] for l in lines)
            ship = Decimal("0") if subtotal >= FREE_SHIPPING_FROM or b2b else SHIPPING_FEE
            total = subtotal + ship
            refunded = rng.random() < 0.04 and not b2b
            orders.append(dict(
                name=f"#{seq}", id=str(oid), email=email, cust=cust, city=city, local=local, lines=lines, code=code,
                tags=tags, utm=utm, ship=ship, subtotal=subtotal, total=total, taxes=money(total * VAT / (1 + VAT)),
                status="refunded" if refunded else "paid", refunded=str(total) if refunded else "0.00", currency="ILS",
                carrier_ship_usd=money(Decimal("3.20") + Decimal("1.10") * sum(min(l[2], 3) for l in lines)
                                     + Decimal(str(round(rng.uniform(0, 1.2), 2)))),
                shipped=(local + timedelta(days=rng.randint(1, 3))).date()))

    expected = {"seed": seed, "note": "Oracle produced by generator/generate_sample_data.py (synthetic data)",
                "batches": {}}
    for b, (a, z) in BATCHES.items():
        brng = random.Random(f"{seed}-{b}")
        out = ROOT / "data" / "sample" / "raw" / b
        out.mkdir(parents=True, exist_ok=True)
        bo = [dict(o, lines=[list(l) for l in o["lines"]]) for o in orders if a <= o["local"].date() <= z]
        df = DEFECTS[b]

        clean = [o for o in bo if not o["tags"]]
        victims = brng.sample(clean, df["excel_dates"] + df["usd"] + df["custom_items"] + df["zero_qty"])
        it = iter(victims)
        for _ in range(df["excel_dates"]):
            o = next(it); o["raw_created"] = o["local"].strftime("%d/%m/%Y %H:%M")     # re-saved in Excel
        for _ in range(df["usd"]):
            o = next(it); o["currency"] = "USD"                                        # Shopify Markets
        for _ in range(df["custom_items"]):
            o = next(it); o["lines"].append(["Custom item - התאמה אישית", "", 1, Decimal("49"), Decimal("0")])
        for _ in range(df["zero_qty"]):
            o = next(it); o["lines"][0][2] = 0
        for i in range(df["orphans"]):                    # first row of this order is in an export we never got
            src = brng.choice([o for o in clean if o not in victims])
            bo.append(dict(src, name=f"#{90000 + int(b[-1]) * 10 + i}", orphan=True,
                           lines=[[src["lines"][0][0], src["lines"][0][1], 1, src["lines"][0][3], Decimal("0")]]))
        bo.sort(key=lambda o: (o.get("orphan", False), o["local"]))
        export_2 = [o for o in bo if not o.get("orphan")][-df["overlap"]:]             # downloaded again
        write(out / "orders_export_1.csv", ORDER_HEADER, shopify_rows(bo, random.Random(f"{seed}-{b}-1")))
        write(out / "orders_export_2.csv", ORDER_HEADER, shopify_rows(export_2, random.Random(f"{seed}-{b}-2")))

        prod_rows = []
        for sku, title, handle, ptype, variants, *_ in PRODUCTS:
            if sku == "DSK-KIT-PAIR" and z < PAIR_LAUNCH:
                continue
            for i, v in enumerate(variants):
                prod_rows.append([handle, title if i == 0 else "", "Deskora" if i == 0 else "", ptype if i == 0 else "",
                                  "צבע", v, "", str(price_on(sku, z)), "active" if i == 0 else ""])
        write(out / "products_export.csv", ["Handle", "Title", "Vendor", "Type", "Option1 Name", "Option1 Value",
                                            "Variant SKU", "Variant Price", "Status"], prod_rows)

        paid = Counter((o["local"].date(), "meta" if o["utm"] in ("facebook", "instagram") else o["utm"]) for o in bo)
        meta, google = [], []
        for d in days(a, z):
            m_budget = 90 + paid[(d, "meta")] * rng.uniform(95, 130)
            for cid, cname, share in META_CAMPAIGNS:
                spend = money(m_budget * share * rng.uniform(0.85, 1.15))
                impr = int(float(spend) * rng.uniform(35, 55))
                purchases = round(paid[(d, "meta")] * share * rng.uniform(1.2, 1.6))
                meta.append([d.isoformat(), d.isoformat(), d.isoformat(), cname, cid, str(spend), str(impr),
                             str(int(impr * rng.uniform(0.008, 0.016))), str(purchases),
                             str(money(purchases * rng.uniform(300, 420)))])
            g_budget = 40 + paid[(d, "google")] * rng.uniform(70, 100)
            for cid, cname, share in GOOGLE_CAMPAIGNS:
                cost = money(g_budget * share * rng.uniform(0.85, 1.15))
                impr = int(float(cost) * rng.uniform(12, 25))
                conv = round(paid[(d, "google")] * share * rng.uniform(1.0, 1.3), 2)
                google.append([d.isoformat(), cname, cid, "ILS", str(cost), str(impr),
                               str(int(impr * rng.uniform(0.03, 0.07))), f"{conv:.2f}", str(money(conv * rng.uniform(300, 400)))])
        for r in brng.sample(meta, df["neg_spend"]):
            r[5] = "-" + r[5]                                                          # credit row
        write(out / "meta_ads_export.csv", ["Reporting starts", "Reporting ends", "Day", "Campaign name", "Campaign ID",
                                            "Amount spent (ILS)", "Impressions", "Link clicks", "Purchases",
                                            "Purchases conversion value"], meta)
        with (out / "google_ads_report.csv").open("w", newline="", encoding="utf-8") as f:
            f.write("Campaign report\n")
            f.write(f"{a.strftime('%d %B %Y')} - {z.strftime('%d %B %Y')}\n")
            w = csv.writer(f, lineterminator="\n")
            w.writerow(["Day", "Campaign", "Campaign ID", "Currency code", "Cost", "Impr.", "Clicks", "Conversions", "Conv. value"])
            w.writerows(google)

        write(out / "carrier_invoices.csv", ["Order", "Shipped", "Shipping cost USD"],
              [[o["name"], o["shipped"].isoformat(), str(o["carrier_ship_usd"])] for o in bo if not o.get("orphan")])
        write(out / "supplier_price_list.csv", ["SKU", "Valid from", "Unit cost USD"],
              [[s, vf.isoformat(), c] for s, vf, c in PRICE_LIST if vf <= z])
        write(out / "boi_exchange_rates.csv", ["Date", "Currency", "Rate"],
              [[d.isoformat(), "USD", str(fx[d])] for d in sorted(fx) if a - timedelta(days=10) <= d <= z])

        res = reference_dq(bo + export_2, z)
        res.update(reference_ads(meta, google))
        res["quarantine"] = dict(sorted({**res["quarantine"], **res.pop("quarantine_ads")}.items()))
        expected["batches"][b] = res

    b1, b2 = expected["batches"]["batch_01"], expected["batches"]["batch_02"]
    expected["after_all_batches"] = {
        "fact_sales_rows": b1["valid_lines"] + b2["valid_lines"],
        "net_revenue_ils": round(b1["net_revenue_ils"] + b2["net_revenue_ils"], 2),
        "fact_ad_spend_rows": b1["valid_ad_rows"] + b2["valid_ad_rows"],
        "ad_spend_ils": round(b1["ad_spend_ils"] + b2["ad_spend_ils"], 2),
        "distinct_customers": len(set(b1.pop("_customers")) | set(b2.pop("_customers"))),
        "dim_product_current_rows": len(PRODUCTS),
        "dim_product_history_rows": sum(1 for p in PRODUCTS if p[5] != p[6]),
    }
    (ROOT / "data" / "sample" / "expected.json").write_text(
        json.dumps(expected, indent=2, sort_keys=True, ensure_ascii=False) + "\n", encoding="utf-8")
    print(json.dumps(expected["after_all_batches"], indent=2))


def shopify_rows(orders, rng):
    rows = []
    for o in orders:
        created = o.get("raw_created") or o["local"].strftime("%Y-%m-%d %H:%M:%S %z")
        for i, (lname, _sku, qty, price, disc) in enumerate(o["lines"]):
            row = dict.fromkeys(ORDER_HEADER, "")
            row.update({"Name": o["name"], "Lineitem quantity": str(qty), "Lineitem name": lname,
                        "Lineitem price": str(price), "Lineitem discount": str(disc)})
            if i == 0 and not o.get("orphan"):
                row.update({"Email": o["email"], "Financial Status": o["status"], "Paid at": created,
                            "Fulfillment Status": "fulfilled", "Accepts Marketing": rng.choice(["yes", "no"]),
                            "Currency": o["currency"], "Subtotal": str(o["subtotal"]), "Shipping": str(o["ship"]),
                            "Taxes": str(o["taxes"]), "Total": str(o["total"]), "Discount Code": o["code"],
                            "Discount Amount": str(sum(l[4] for l in o["lines"])), "Shipping Method": "משלוח עד הבית",
                            "Created at": created, "Billing Name": o["cust"], "Billing City": o["city"],
                            "Billing Zip": str(rng.randint(1000000, 9999999)), "Billing Country": "IL",
                            "Billing Phone": "+972-50-000-0000", "_r": rng.randint(1000000, 9999999), "Shipping Name": o["cust"],
                            "Shipping City": o["city"], "Shipping Country": "IL",
                            "Note Attributes": f"utm_source: {o['utm']}" if o["utm"] else "",
                            "Payment Method": "credit card", "Refunded Amount": o["refunded"], "Vendor": "Deskora",
                            "Id": o["id"], "Tags": o["tags"], "Source": "web"})
            rows.append([row[h] for h in ORDER_HEADER])
    return rows


def reference_dq(orders, batch_end) -> dict:
    """Independent Python implementation of the warehouse's data-quality rules."""
    q, seen_o, seen_l, valid = Counter(), set(), set(), {}
    known = {p[0] for p in PRODUCTS if p[0] != "DSK-KIT-PAIR" or batch_end >= PAIR_LAUNCH}
    for o in orders:                                    # file 1 rows first, then file 2
        if o.get("orphan"):
            continue
        if o["name"] in seen_o:
            q["ORD_DUPLICATE"] += 1; continue
        seen_o.add(o["name"])
        if o.get("raw_created"):
            q["ORD_INVALID_DATE"] += 1; continue
        if o["currency"] != "ILS":
            q["ORD_UNSUPPORTED_CURRENCY"] += 1; continue
        valid[o["name"]] = o
    lines, revenue, warn = 0, Decimal("0"), 0
    for o in orders:
        for i, (_n, sku, qty, price, disc) in enumerate(o["lines"]):
            key = f"{o['name']}-{i + 1}"
            if key in seen_l:
                q["LINE_DUPLICATE"] += 1; continue
            seen_l.add(key)
            bad = False
            if o["name"] not in valid:
                q["LINE_ORPHAN"] += 1; bad = True
            if sku not in known:
                q["LINE_UNKNOWN_SKU"] += 1; bad = True
            if qty <= 0:
                q["LINE_INVALID_QTY"] += 1; bad = True
            if bad:
                continue
            lines += 1
            revenue += (Decimal(qty) * price - disc) / (1 + VAT)
            if any(cost_usd_on(c, o["local"].date()) is None for c in KIT_COMPONENTS.get(sku, [sku])):
                warn += 1
    return {"quarantine": dict(q), "warnings": {"COST_MISSING": warn}, "valid_orders": len(valid),
            "valid_lines": lines, "net_revenue_ils": float(round(revenue, 2)),
            "_customers": sorted({o["email"].strip().lower() for o in valid.values()})}


def reference_ads(meta, google) -> dict:
    rows, spend, neg = 0, Decimal("0"), 0
    for r in meta:
        if Decimal(r[5]) < 0:
            neg += 1; continue
        rows += 1; spend += Decimal(r[5])
    for r in google:
        rows += 1; spend += Decimal(r[4])
    return {"valid_ad_rows": rows, "ad_spend_ils": float(round(spend, 2)), "quarantine_ads": {"ADS_NEGATIVE_SPEND": neg}}


def write(path: Path, header, rows) -> None:
    with path.open("w", newline="", encoding="utf-8") as f:
        w = csv.writer(f, lineterminator="\n")
        w.writerow(header)
        w.writerows(rows)


if __name__ == "__main__":
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--seed", type=int, default=2026)
    generate(ap.parse_args().seed)
