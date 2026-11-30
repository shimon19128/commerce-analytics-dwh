# Power BI report kit

The warehouse is the product; the report is one consumer of it. This folder
contains everything needed to build the report in Power BI Desktop on top of
the deployed database: the data model, every DAX measure, the theme, and the
page-by-page specification.

## 1. Connect

*Get data → SQL Server* → server `localhost` (or `localhost,1433` for Docker), database `CommerceDWH`, **Import** mode.
Use an account in `role_dw_reader` (star schema) or `role_bi_reader` (mart views only).

Select:

| Table | Purpose |
|---|---|
| `dw.fact_sales` | order-line fact |
| `dw.fact_ad_spend` | campaign-day fact |
| `dw.dim_date` | calendar (mark as date table on `date`) |
| `dw.dim_product` | SCD2 product versions |
| `dw.dim_customer` | pseudonymised customers |
| `dw.dim_channel` | marketing channel |
| `dw.dim_campaign` | ad campaigns |
| `mart.v_data_quality` | DQ results per batch |
| `mart.v_customer_cohorts` | retention matrix |

## 2. Model (star schema)

```
dim_date[date_key]        1 ─── * fact_sales[order_date_key]
dim_date[date_key]        1 ─── * fact_ad_spend[date_key]
dim_product[product_sk]   1 ─── * fact_sales[product_sk]
dim_customer[customer_sk] 1 ─── * fact_sales[customer_sk]
dim_channel[channel_sk]   1 ─── * fact_sales[channel_sk]
dim_channel[channel_sk]   1 ─── * fact_ad_spend[channel_sk]
dim_campaign[campaign_sk] 1 ─── * fact_ad_spend[campaign_sk]
dim_date[date_key]        1 ┄┄┄ * dim_customer[first_order_date_key]   (inactive, used by [New Customers])
```

`dim_channel` is the **conformed dimension** that lets one visual put revenue
(from Shopify) next to spend (from Meta/Google). Add the calculated column used
by the inactive relationship:

```DAX
first_order_date_key = VALUE ( FORMAT ( dim_customer[first_order_at], "yyyyMMdd" ) )
```

Then paste `measures.dax` into a `_Measures` table and import `theme.json`
(*View → Themes → Browse for themes*).

## 3. Report pages

| Page | Question it answers | Visuals |
|---|---|---|
| **Executive overview** | Are we making money? | KPI cards: Net Revenue, Contribution Margin, MER, AOV, Blended CAC (each vs LY) · line: Net Revenue vs Ad Spend by week · waterfall: Revenue → COGS → Shipping → Ads → Contribution |
| **Product profitability** | Which products actually earn after ads and shipping? | matrix by category/product: Units, Net Revenue, Gross Margin %, Contribution Margin % (conditional formatting) · scatter: revenue vs margin % (bubble = units) |
| **Marketing efficiency** | Where does the ad budget work? | clustered bar: Channel ROAS by month · line: Attribution Gap % (platform-reported vs real orders) · table by campaign: spend, CTR, cost per order |
| **Customers** | Do customers come back? | cohort heat-map from `v_customer_cohorts` (retention %) · new vs returning revenue |
| **Data quality & operations** | Can I trust these numbers? | Data Quality Score % card · quarantined rows by rule and batch · last batch status and duration |

Design rules: one question per page, numbers before charts, the same colour
always means the same channel, no 3D, no pie charts with more than 3 slices.
