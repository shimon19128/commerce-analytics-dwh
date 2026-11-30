# Commerce Analytics DWH

**A SQL Server data warehouse that turns raw Shopify, Meta Ads, Google Ads, courier and
supplier exports into one trusted source of truth for e-commerce profitability. It
includes automated data-quality controls, a Kimball star schema, a Power BI
semantic layer, and a CI pipeline that tests every change on a real SQL Server 2022
instance.**

[![warehouse-ci](https://github.com/shimon19128/commerce-analytics-dwh/actions/workflows/ci.yml/badge.svg)](https://github.com/shimon19128/commerce-analytics-dwh/actions/workflows/ci.yml)
![SQL Server](https://img.shields.io/badge/SQL%20Server-2019%20%7C%202022-CC2927?logo=microsoftsqlserver&logoColor=white)
![T-SQL](https://img.shields.io/badge/T--SQL-stored%20procedures-1F3864)
![Power BI](https://img.shields.io/badge/Power%20BI-semantic%20layer-F2C811?logo=powerbi&logoColor=black)
![Python](https://img.shields.io/badge/Python-extract%20%2B%20test%20oracle-3776AB?logo=python&logoColor=white)

> I built this warehouse for my own e-commerce store. This public version runs on
> **Deskora**, a fictional demo store with synthetic data. The engine is identical, but
> no real customers, costs or business data are published (see [Privacy](#security--privacy)).

---

## The problem

A small online store's numbers are spread across five systems that don't agree with
each other:

| Question | Why it is hard without a warehouse |
|---|---|
| *Which product actually makes money?* | Shopify knows the price, the supplier invoice knows the cost (in USD), the courier knows the shipping cost, and Meta/Google know the ad spend. Nobody knows all four. |
| *What does a kit cost me?* | Kits have no cost in Shopify. Their cost is the sum of the components, and supplier prices change over time. |
| *Is Meta telling the truth?* | Ad platforms report more purchases than the store actually received. |
| *Is revenue really revenue?* | Israeli shelf prices include 18 % VAT. Refunds, discounts and free shipping hide in the totals. |
| *Can I trust the export?* | Overlapping exports duplicate orders, Excel corrupts dates, and draft orders have no SKU. |

This project answers these questions with one SQL Server database, a repeatable
nightly load, and numbers that reconcile to the source.

## What it does

- **Extract** (`ingest/prepare.py`): reads the platforms' *real* export formats by column name, removes personal data at the edge, and writes encoding-safe load files.
- **Stage → validate → model** (T-SQL): raw landing in all-text columns, 9 rule-driven data-quality checks with a quarantine and an audit trail, and a star schema with SCD Type 2 history.
- **Point-in-time accuracy**: supplier cost, the Bank of Israel exchange rate and the VAT rate are each taken *as they were on the order date*.
- **Kits as data**: kit cost is computed from the components, and kit sales are expanded into physical demand for supplier ordering.
- **Power BI report as code**: a PBIP project (TMDL model + PBIR report) with 34 DAX measures, 6 pages and a custom theme, plus a ready-to-open `.pbix`.
- **Operations**: SQL Agent jobs, verified backups, fragmentation-driven index maintenance.
- **Proven, not claimed**: 61 automated assertions run on every push against an independent Python implementation of the rules.

## Power BI report

![Executive overview](docs/img/powerbi/01_executive_overview.jpg)

| Product profitability | Marketing efficiency |
|---|---|
| ![](docs/img/powerbi/02_product_profitability.jpg) | ![](docs/img/powerbi/03_marketing_efficiency.jpg) |
| **Customers & retention** | **Data quality & pipeline trust** |
| ![](docs/img/powerbi/04_customers.jpg) | ![](docs/img/powerbi/05_data_quality.jpg) |

**Open it in 30 seconds:** download [`powerbi/CommerceDWH.pbix`](powerbi/CommerceDWH.pbix) and open it in Power BI Desktop (free). The data is embedded, so no database is needed.
To work against the live warehouse, open `powerbi/CommerceDWH.pbip` and click *Refresh* (parameters `SQL Server` and `Database`). Details in [`powerbi/README.md`](powerbi/README.md).

What the report shows on the synthetic data:
- **MER ≈ 4.0** and a contribution margin of **~28%** after product cost, shipping and ads.
- An **attribution gap of ~47%**: Meta and Google claim far more purchases than real Shopify orders, so budgets are judged on blended MER/CAC.
- **Kits drive profit**, and kit sales are expanded into component demand for purchasing.
- Month-1 retention of **2–18%** per cohort, so a post-purchase flow is the cheapest lever.
- Every injected data defect is **caught and quarantined** before it reaches the model.

<sub>The mart output is also printed by every CI run (`scripts/render_preview.py`, [preview](docs/img/dashboard_preview.png)). All data is synthetic.</sub>

## Architecture

```mermaid
flowchart LR
    subgraph Sources["Source exports (as downloaded)"]
        S1[Shopify orders CSV]
        S2[Shopify products CSV]
        S3[Meta Ads Manager]
        S4[Google Ads report]
        S5[Courier invoices]
        S6[Supplier price list]
        S7[Bank of Israel FX]
    end
    subgraph Extract["ingest/prepare.py"]
        P["select by header name<br/>drop PII, hash e-mail<br/>split orders and lines<br/>resolve SKU from title"]
    end
    subgraph SQL["SQL Server: CommerceDWH"]
        STG[(stg<br/>raw, all text)]
        DQ{{dq<br/>9 rules<br/>quarantine + log}}
        DW[(dw<br/>star schema)]
        MART[(mart<br/>KPI views)]
        ETL[[etl<br/>batch and step log]]
    end
    BI[Power BI report]
    Sources --> P --> STG --> DQ --> DW --> MART --> BI
    CFG[config/*.csv<br/>SKU map, kits,<br/>channel rules] --> P
    ETL -.audits.-> STG & DQ & DW
```

### Star schema

```mermaid
erDiagram
    dim_date ||--o{ fact_sales : order_date
    dim_product ||--o{ fact_sales : "SCD2 version"
    dim_customer ||--o{ fact_sales : "pseudonymised"
    dim_channel ||--o{ fact_sales : attributed
    dim_date ||--o{ fact_ad_spend : day
    dim_campaign ||--o{ fact_ad_spend : campaign
    dim_channel ||--o{ fact_ad_spend : "conformed"
    dim_product ||--o{ bundle_component : "kit to components"
    fact_sales {
        varchar order_line_key
        int quantity
        decimal net_revenue_ils "ex VAT"
        decimal cogs_ils "point-in-time"
        decimal shipping_cost_ils "allocated"
        bit is_refunded
    }
    fact_ad_spend {
        decimal spend_ils
        int clicks
        decimal platform_conversions
    }
```

`dim_channel` is the **conformed dimension** that joins revenue (Shopify) and spend
(Meta/Google), so *"ROAS per channel"* becomes a simple query instead of a
spreadsheet exercise.

## Data quality

Every rule is a row in `dq.rule`. **ERROR** rules quarantine the record, which never
reaches the warehouse. **WARNING** rules load the record and log the issue. The
offending record is kept as JSON in `dq.issue`, and pass/fail rates per batch are
kept in `dq.check_result`.

| Rule | Severity | Real-world cause it catches |
|---|---|---|
| `ORD_DUPLICATE` / `LINE_DUPLICATE` | ERROR | the same day downloaded in two overlapping exports |
| `ORD_INVALID_DATE` | ERROR | the CSV was opened and re-saved in Excel (`28/11/2026 14:22`) |
| `ORD_UNSUPPORTED_CURRENCY` | ERROR | a foreign-currency order via Shopify Markets |
| `LINE_ORPHAN` | ERROR | the order's first row is in an export that never arrived |
| `LINE_UNKNOWN_SKU` | ERROR | a draft-order "custom item", or a renamed product |
| `LINE_INVALID_QTY` | ERROR | zero or non-numeric quantity |
| `ADS_NEGATIVE_SPEND` | ERROR | a Meta credit or adjustment row |
| `COST_MISSING` | WARNING | a product sold before its supplier price was registered; COGS stays `NULL`, never a fake 100 % margin |

## Testing and CI

The sample data comes from a deterministic generator that **injects the defects above
on purpose**. It then applies the same rules again, independently in Python, and
writes `data/sample/expected.json`. The T-SQL is tested against that independent
oracle, not against itself.

On every push, GitHub Actions starts SQL Server 2022 and:

1. checks that the sample data is byte-for-byte reproducible from the generator
2. runs the extract, deploys the database, and loads delivery 1
3. asserts that **every DQ rule caught exactly the expected rows**, and that revenue and ad spend reconcile to the source (±0.05)
4. **loads delivery 1 a second time** and asserts that nothing changed (idempotency)
5. loads delivery 2 (incremental) and asserts the SCD2 history, point-in-time COGS, kit costing, VAT, shipping allocation, channel attribution and KPI sanity
6. proves the permission model with `EXECUTE AS`, takes and verifies a backup, runs index maintenance, and creates the Agent jobs

## Security and privacy

- **No personal data in the database.** Names, phones and addresses are dropped by the extract. The customer key is `SHA-256(lower(trim(email)))`, which also merges `Dana@x.com` and `dana@x.com` into one customer.
- **Least privilege.** `role_bi_reader` can read the `mart` schema only. Raw staging is explicitly denied. `role_dw_reader` sees the customer city masked (Dynamic Data Masking). This is verified by tests.
- **Business data stays private.** The repository contains only the engine and synthetic data. A real store's exports and configuration live in git-ignored folders.

## Quick start

**Docker (Linux/macOS/Windows):**
```bash
docker compose up -d                # SQL Server 2022 Developer
./scripts/run_local.sh              # extract, deploy, load both deliveries, run every test
```
**Windows with a local SQL Server (Developer/Express) and `sqlcmd`:**
```powershell
.\scripts\run_local.ps1 -Server localhost -Database CommerceDWH
```
Then connect SSMS or Power BI Desktop to the database (see [`powerbi/`](powerbi/)).

## Use it with your own store

1. Download the exports (Shopify Orders and Products, Meta Ads daily breakdown, Google Ads campaign report) into `data/private/<yyyy-mm>/`, together with your courier invoices, supplier price list and Bank of Israel rates.
2. Edit the three files in `config/`: `sku_map.csv` (product title to SKU), `bundle_components.csv` (what is in each kit) and `channel_rules.csv` (UTM sources, partner discount-code prefixes, B2B tag).
3. `python ingest/prepare.py data/private/<yyyy-mm> data/load/<yyyy-mm>`
4. `EXEC etl.usp_run_pipeline @data_path = N'<repo>\data\load\<yyyy-mm>\';`, or schedule it with `sql/12_agent_jobs.sql`.
5. Check `etl.v_batch_overview` and `mart.v_data_quality`, then refresh Power BI.

## Repository layout

```
ingest/prepare.py          extract: platform exports -> load-ready files (PII removed)
config/                    store configuration: SKU map, kits, channel rules
sql/01..11_*.sql           database, ETL framework, staging, model, DQ, loads, marts, security, ops
sql/12_agent_jobs.sql      SQL Agent schedules (nightly ETL, maintenance, weekly backup)
sql/deploy.sql             one-shot deployment (sqlcmd mode)
tests/                     assertion framework + 6 test suites
generator/                 synthetic data + independent DQ oracle
powerbi/                   Power BI project (PBIP/TMDL), ready .pbix, DAX measures, theme
docs/                      KPI definitions, design decisions (ADRs)
.github/workflows/ci.yml   build and test on SQL Server 2022 for every push
```

## Design decisions

Short ADRs in [`docs/design-decisions.md`](docs/design-decisions.md): why SQL Server
on-premise, why all-text staging, why quarantine instead of failure, SCD2 vs. SCD1,
point-in-time cost, FX and VAT, idempotent MERGE loads, privacy by design, columnstore
facts, and an independent test oracle.

## Roadmap

- Pull orders directly from the Shopify Admin GraphQL API (incremental by `updated_at`) instead of CSV exports
- Payment-gateway fees and returns cost in contribution margin
- tSQLt unit tests per procedure; migration to Azure SQL / Fabric as a deployment option

---

<div dir="rtl" lang="he">

## בעברית, בקצרה

**מה זה:** מחסן נתונים ב-SQL Server לחנות אונליין. המערכת קולטת את הקבצים שמורידים מ-Shopify, ‏Meta Ads, ‏Google Ads, חשבוניות השליחויות ומחירון הספק, בודקת אותם, ומחשבת רווח אמיתי לכל מוצר: בלי מע"מ, אחרי עלות הספק בדולר לפי השער היציג ביום ההזמנה, משלוח ופרסום.

**מה אפשר לראות כאן:** אפיון מחסן נתונים (Star Schema, ‏SCD Type 2), תהליכי ETL ב-T-SQL, מנגנון בקרת איכות נתונים עם הסגר ותיעוד, אבטחה והרשאות לפי עקרון ההרשאה המינימלית, הסתרת מידע אישי, גיבויים מאומתים ו-SQL Agent. כל שינוי בקוד נבדק אוטומטית על SQL Server 2022 אמיתי.

**למה חנות דמה:** בניתי את המערכת לחנות שלי. בגרסה הציבורית החלפתי את החנות בחנות מומצאת עם נתונים סינתטיים, כדי לא לחשוף מידע עסקי ופרטי לקוחות. המנוע זהה.

</div>

**Author:** Shimon Shlucha, Information Systems Engineer (M.Sc.) · BI Developer and DBA training (NAYA) · Haifa, Israel
