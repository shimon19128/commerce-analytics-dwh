"""
prepare.py - the extract step: raw platform exports -> load-ready files.

    python ingest/prepare.py <raw_folder> <load_folder> [--config config]

Reads the files exactly as downloaded from Shopify, Meta Ads Manager, Google Ads,
the courier and the Bank of Israel, and writes load-ready files for
etl.usp_load_staging (UTF-16LE with BOM, pipe-delimited, CRLF - the native, encoding-safe
BULK INSERT format, so Hebrew text survives on Windows and Linux alike).

What happens here (and only here):
  * columns are selected BY HEADER NAME, so Shopify adding or reordering export
    columns does not break the pipeline; a missing required column fails loudly
  * personal data is removed at the edge: names, phones, addresses and notes
    never leave this script; the e-mail is replaced by SHA-256(lower(trim(email)))
  * Shopify's "order fields on the first line-item row only" layout is split into
    an orders file and a lines file (line_no assigned per order)
  * Shopify timestamps ("2026-03-01 10:15:00 +0200") become local + UTC ISO-8601
  * the SKU is resolved from the product title (config/sku_map.csv), because
    stores often leave "Variant SKU" empty
  * Google Ads' two title lines and Meta's currency-in-header are handled

What deliberately does NOT happen here: validation. A value that cannot be parsed
(e.g. a date re-saved by Excel) is passed through untouched, so the database's
data-quality rules can quarantine it and keep an audit trail.
"""
from __future__ import annotations

import argparse
import csv
import hashlib
import io
import re
import sys
from datetime import datetime, timezone
from pathlib import Path


class ContractError(Exception):
    """A source file does not match the expected export format."""


def read_csv(path: Path, skip_until: str | None = None) -> list[dict]:
    text = path.read_text(encoding="utf-8-sig")
    if skip_until:                                   # Google Ads UI reports start with title lines
        lines = text.splitlines(keepends=True)
        idx = next((i for i, l in enumerate(lines) if l.startswith(skip_until)), None)
        if idx is None:
            raise ContractError(f"{path.name}: header row starting with '{skip_until}' not found")
        text = "".join(lines[idx:])
    return list(csv.DictReader(io.StringIO(text)))


def require(rows: list[dict], path: Path, columns: list[str]) -> None:
    if not rows:
        return
    missing = [c for c in columns if c not in rows[0]]
    if missing:
        raise ContractError(f"{path.name}: missing required column(s): {', '.join(missing)}")


def clean(v) -> str:
    return re.sub(r"[\r\n|]+", " ", "" if v is None else str(v)).strip()


def num(v: str) -> str:
    """'1,234.50' -> '1234.50'; anything non-numeric is passed through for DQ."""
    v = clean(v)
    return v.replace(",", "") if re.fullmatch(r"-?[\d,]+(\.\d+)?", v) else v


def customer_key(email: str) -> str:
    e = clean(email).lower()
    return hashlib.sha256(e.encode("utf-8")).hexdigest().upper() if e else ""


def shopify_ts(v: str) -> tuple[str, str]:
    v = clean(v)
    try:
        dt = datetime.strptime(v, "%Y-%m-%d %H:%M:%S %z")
    except ValueError:
        return v, v                                   # left for ORD_INVALID_DATE
    return dt.strftime("%Y-%m-%dT%H:%M:%S"), dt.astimezone(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def note_attr(notes: str, key: str) -> str:
    for part in re.split(r"[\r\n]+", notes or ""):
        k, _, val = part.partition(":")
        if k.strip().lower() == key:
            return clean(val).lower()
    return ""


def write(path: Path, header: list[str], rows: list[list]) -> int:
    with path.open("w", encoding="utf-16-le", newline="") as f:
        f.write("\ufeff")                              # Unicode signature: BULK INSERT requires it for widechar
        for r in [header] + rows:
            f.write("|".join(clean(x) for x in r) + "\r\n")
    return len(rows)


def prepare(raw: Path, out: Path, config: Path) -> dict:
    out.mkdir(parents=True, exist_ok=True)
    counts = {}
    sku_by_title = {r["shopify_product_title"].strip(): r["sku"].strip()
                    for r in read_csv(config / "sku_map.csv")}
    titles = sorted(sku_by_title, key=len, reverse=True)

    def resolve(lineitem: str) -> tuple[str, str]:
        name = clean(lineitem)
        for t in titles:
            if name == t or name.startswith(t + " - "):
                return sku_by_title[t], name[len(t) + 3:] if len(name) > len(t) else ""
        return "", ""

    # ---- Shopify orders (one or more export files, concatenated in name order) ----
    order_rows, line_rows = [], []
    order_cols = ["Name", "Email", "Financial Status", "Currency", "Subtotal", "Shipping", "Taxes", "Total",
                  "Discount Code", "Discount Amount", "Created at", "Lineitem quantity", "Lineitem name",
                  "Lineitem price", "Lineitem discount", "Billing City", "Billing Country", "Note Attributes",
                  "Cancelled at", "Refunded Amount", "Id", "Tags"]
    files = sorted(raw.glob("orders_export*.csv"))
    if not files:
        raise ContractError(f"no orders_export*.csv in {raw}")
    for path in files:
        rows = read_csv(path)
        require(rows, path, order_cols)
        line_no = {}
        for r in rows:
            name = clean(r["Name"])
            if clean(r["Financial Status"]) or clean(r["Created at"]):        # first row of an order
                local, utc = shopify_ts(r["Created at"])
                order_rows.append([
                    name, clean(r["Id"]), local, utc, customer_key(r["Email"]), clean(r["Billing City"]),
                    clean(r["Billing Country"]), clean(r["Currency"]).upper(), num(r["Subtotal"]), num(r["Shipping"]),
                    num(r["Taxes"]), num(r["Total"]), clean(r["Discount Code"]).upper(), num(r["Discount Amount"]),
                    clean(r["Financial Status"]).lower(), num(r["Refunded Amount"]), clean(r["Cancelled at"]),
                    clean(r["Tags"]).lower(), note_attr(r["Note Attributes"], "utm_source"), path.name])
            line_no[name] = line_no.get(name, 0) + 1
            sku, variant = resolve(r["Lineitem name"])
            line_rows.append([name, line_no[name], clean(r["Lineitem name"]), sku, variant,
                              num(r["Lineitem quantity"]), num(r["Lineitem price"]), num(r["Lineitem discount"]) or "0",
                              path.name])
    counts["orders"] = write(out / "orders.txt",
        ["order_name", "shopify_order_id", "created_at_local", "created_at_utc", "customer_key", "billing_city",
         "billing_country", "currency", "subtotal", "shipping", "taxes", "total", "discount_code", "discount_amount",
         "financial_status", "refunded_amount", "cancelled_at", "tags", "utm_source", "source_file"], order_rows)
    counts["order_lines"] = write(out / "order_lines.txt",
        ["order_name", "line_no", "lineitem_name", "sku", "variant", "quantity", "unit_price", "line_discount",
         "source_file"], line_rows)

    # ---- Shopify products export (Title/Type/Status only on the first variant row) ----
    path = raw / "products_export.csv"
    rows = read_csv(path)
    require(rows, path, ["Handle", "Title", "Type", "Variant Price", "Status"])
    products, last = {}, {}
    for r in rows:
        h = clean(r["Handle"])
        if clean(r["Title"]):
            last[h] = {"title": clean(r["Title"]), "type": clean(r["Type"]), "status": clean(r["Status"]).lower()}
        meta = last.get(h, {"title": "", "type": "", "status": ""})
        p = products.setdefault(h, [sku_by_title.get(meta["title"], ""), h, meta["title"], meta["type"],
                                    meta["status"], num(r["Variant Price"]), 0])
        p[6] += 1
    counts["products"] = write(out / "products.txt",
        ["sku", "handle", "title", "product_type", "status", "list_price", "variant_count"], list(products.values()))

    # ---- ads: Meta + Google into one conformed file ----
    ads = []
    path = raw / "meta_ads_export.csv"
    if path.exists():
        rows = read_csv(path)
        spend_col = next((c for c in (rows[0] if rows else {}) if c.startswith("Amount spent")), None)
        if rows and not spend_col:
            raise ContractError(f"{path.name}: no 'Amount spent (XXX)' column")
        require(rows, path, ["Day", "Campaign name", "Campaign ID", "Impressions", "Link clicks", "Purchases",
                             "Purchases conversion value"])
        currency = re.search(r"\((\w{3})\)", spend_col or "(ILS)").group(1)
        for r in rows:
            ads.append(["meta", clean(r["Day"]), clean(r["Campaign ID"]), clean(r["Campaign name"]), currency,
                        num(r[spend_col]), num(r["Impressions"]), num(r["Link clicks"]), num(r["Purchases"]),
                        num(r["Purchases conversion value"])])
    path = raw / "google_ads_report.csv"
    if path.exists():
        rows = read_csv(path, skip_until="Day,")
        require(rows, path, ["Day", "Campaign", "Campaign ID", "Currency code", "Cost", "Impr.", "Clicks",
                             "Conversions", "Conv. value"])
        for r in rows:
            if not clean(r["Day"]) or clean(r["Day"]).lower().startswith("total"):
                continue                                   # UI exports end with total rows
            ads.append(["google", clean(r["Day"]), clean(r["Campaign ID"]), clean(r["Campaign"]),
                        clean(r["Currency code"]).upper(), num(r["Cost"]), num(r["Impr."]), num(r["Clicks"]),
                        num(r["Conversions"]), num(r["Conv. value"])])
    counts["ads_daily"] = write(out / "ads_daily.txt",
        ["platform", "report_date", "campaign_id", "campaign_name", "currency", "spend", "impressions", "clicks",
         "conversions", "conversion_value"], ads)

    # ---- costs, shipping, FX ----
    def simple(src: str, dst: str, mapping: dict[str, str]) -> None:
        path = raw / src
        rows = read_csv(path) if path.exists() else []
        require(rows, path, list(mapping))
        counts[dst] = write(out / f"{dst}.txt", list(mapping.values()),
                            [[num(r[c]) for c in mapping] for r in rows])

    simple("carrier_invoices.csv", "shipments",
           {"Order": "order_name", "Shipped": "shipped_at", "Shipping cost USD": "shipping_cost_usd"})
    simple("supplier_price_list.csv", "supplier_costs",
           {"SKU": "sku", "Valid from": "valid_from", "Unit cost USD": "unit_cost_usd"})
    simple("boi_exchange_rates.csv", "fx_rates", {"Date": "rate_date", "Currency": "currency", "Rate": "ils_per_unit"})

    # ---- store configuration travels with every delivery ----
    for name, cols in (("bundle_components", ["kit_sku", "component_sku", "quantity"]),
                       ("channel_rules", ["priority", "match_field", "match_type", "match_value", "channel_code"])):
        rows = read_csv(config / f"{name}.csv")
        require(rows, config / f"{name}.csv", cols)
        counts[name] = write(out / f"{name}.txt", cols, [[clean(r[c]) for c in cols] for r in rows])
    return counts


if __name__ == "__main__":
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("raw", type=Path)
    ap.add_argument("out", type=Path)
    ap.add_argument("--config", type=Path, default=Path(__file__).resolve().parent.parent / "config")
    a = ap.parse_args()
    try:
        result = prepare(a.raw, a.out, a.config)
    except ContractError as e:
        sys.exit(f"INPUT CONTRACT VIOLATION: {e}")
    print("prepared:", ", ".join(f"{k}={v}" for k, v in result.items()))
