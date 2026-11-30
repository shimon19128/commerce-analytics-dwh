# Power BI report

The warehouse is the product; this report is its main consumer. It is stored
**as code** (Power BI Project: TMDL semantic model + PBIR report definition), so
every measure, relationship and visual is reviewable in Git.

| File | What it is |
|---|---|
| `CommerceDWH.pbix` | Ready-to-open report with the synthetic data embedded. No database needed. |
| `CommerceDWH.pbip` | The project entry point. Opens the source-controlled model and report below. |
| `CommerceDWH.SemanticModel/` | TMDL: 10 tables, 8 relationships, 34 measures, the `SQL Server` / `Database` parameters. |
| `CommerceDWH.Report/` | PBIR: 6 pages, custom theme (`StaticResources/RegisteredResources`). |
| `measures.dax` | All measures in one readable file, generated from the TMDL. |
| `theme.json` | The report theme, for reuse in other reports. |

## Open it

- **Just look:** open `CommerceDWH.pbix` in Power BI Desktop (free).
- **Live on the warehouse:** deploy the database (`scripts/run_local.ps1`), open `CommerceDWH.pbip`, click **Refresh**.
  To point at another server: *Transform data → Edit parameters* (`SQL Server`, default `localhost`; `Database`, default `CommerceDWH`). Import mode, Windows authentication.
  For least privilege, connect with an account in `role_dw_reader`.

## Model

```
Date[date_key]          1 ─── * Sales[order_date_key]
Date[date_key]          1 ─── * Marketing Spend[date_key]
Product[product_sk]     1 ─── * Sales[product_sk]          (SCD2 versions)
Customer[customer_sk]   1 ─── * Sales[customer_sk]         (pseudonymised)
Channel[channel_sk]     1 ─── * Sales[channel_sk]          (conformed dimension)
Channel[channel_sk]     1 ─── * Marketing Spend[channel_sk]
Campaign[campaign_sk]   1 ─── * Marketing Spend[campaign_sk]
Date[date_key]          1 ┄┄┄ * Customer[first_order_date_key]   inactive, used by [New Customers]
```

`Date` is marked as the date table. Technical keys are hidden; users see business names only.
Mart views (`Data Quality`, `Cohorts`, `Component Demand`) are loaded as standalone tables.

## Pages

| Page | Question | Highlights |
|---|---|---|
| Executive overview | How is the business doing? | 6 KPI cards, monthly trend of revenue vs. ad spend vs. contribution margin, dynamic insight cards (top channel, top product, best month) |
| Product profitability | What do we actually earn on? | Gross profit by product, component demand (sold alone vs. inside kits), product P&L |
| Marketing efficiency | Is the ad money working? | MER, blended CAC, cost per order, attribution gap, real orders vs. platform-claimed purchases, campaign table |
| Customers & retention | Do customers come back? | Cohort retention heat map, discount-code performance |
| Data quality & pipeline trust | Can we trust the numbers? | Checks run, rows quarantined, warnings, results per rule and delivery |
| About | How is it built? | Pipeline in six steps and key findings |

Design rules: one question per page, numbers before charts, the same colour
always means the same series, no 3D, and every money value is in ₪ excluding VAT.
