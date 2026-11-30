# Design decisions

Short architecture decision records: what was decided, and why.

### ADR-01 · SQL Server, on-premise first
The warehouse runs on any SQL Server 2019+ edition (Developer/Express for free,
Standard/Enterprise in production), on a single machine or in a container, with
no cloud dependency. Everything the business needs – storage, transformation,
scheduling (SQL Agent), security, backup – is in one engine that a DBA already
knows how to operate, secure and audit. Moving to Azure SQL / Fabric later is a
deployment change, not a redesign.

### ADR-02a · A thin extract step, validation in the database
`ingest/prepare.py` does only what SQL Server is bad at: reading the platforms'
real export layouts by column *name* (Shopify reorders columns; Google Ads adds
title lines; Meta puts the currency in the header), splitting Shopify's
"order fields on the first row only" layout into orders and lines, resolving
SKUs from product titles, and removing personal data. It never rejects data -
every judgement is a data-quality rule in the database, where it is logged.

### ADR-02b · Personal data never reaches the database
Names, phones, addresses and notes are dropped at the edge; the e-mail becomes
`SHA-256(lower(trim(email)))`. The warehouse can count unique and returning
customers without holding a single e-mail address, which removes most of the
privacy risk instead of managing it.

### ADR-02 · Raw, all-text staging
Source files land in `stg` with every column as `NVARCHAR`. A single bad value
must never abort a load and lose the other 9,999 good rows. Typing happens
later with `TRY_CONVERT`, and anything that fails becomes a data-quality issue
with the original record preserved as JSON.

### ADR-03 · Rule-driven data quality with quarantine
Rules live in a table (`dq.rule`) with a severity. `ERROR` → the row is
quarantined and never reaches the warehouse. `WARNING` → the row is loaded and
the issue logged. Every rule records rows checked/failed per batch, so data
quality is measurable over time instead of anecdotal.

### ADR-04 · Kimball star schema, two facts, conformed dimensions
`fact_sales` (order line) and `fact_ad_spend` (campaign-day) have different
grains and come from different systems. They meet through conformed
`dim_date` and `dim_channel`, which is what makes "revenue vs. spend per
channel" a simple query instead of a spreadsheet exercise.

### ADR-05 · SCD Type 2 for products, Type 1 for customers and campaigns
Product price and name changes are history that matters (a sale in March must
report March's price). Customer address and campaign name changes are
corrections – overwrite. Change detection uses a SHA-256 row hash.

### ADR-06 · Point-in-time costs, FX and VAT
COGS uses the supplier cost valid on the order date (`dw.product_cost` with
validity ranges) and the Bank of Israel rate on or before that date (the bank
publishes on business days only). Revenue is stored ex VAT with the rate valid
on the order date (`dw.vat_rate`: 17 % → 18 % on 2025-01-01). Using current
values for past transactions silently rewrites history.

### ADR-06b · Kits are modelled, not typed in
`dw.bundle_component` (from `config/bundle_components.csv`) defines what is in
each kit. A kit's cost is the sum of its components, and the
`v_component_demand_monthly` view expands kit sales into physical units - the
number the supplier order actually depends on.

### ADR-06c · Configuration is data
SKU mapping, kit composition and channel-attribution rules are CSV files loaded
with every delivery, not code. The engine is store-agnostic: another store
replaces three files, not procedures.

### ADR-07 · Idempotent, batch-based incremental loads
Every load is a `MERGE` on the natural key, every step is its own transaction,
and every run is a logged batch. Recovery from any failure is: fix the cause,
run the same batch again. Verified by a test that loads the same delivery twice.

### ADR-08 · Privacy by design
E-mail addresses never enter the warehouse – the customer key is
`SHA-256(lower(trim(email)))`, which also merges the same person written with
different casing. City is protected with Dynamic Data Masking. Report users get
the `mart` schema only; raw staging is explicitly denied.

### ADR-09 · An independent oracle for testing
The Python generator implements the data-quality rules a second time and writes
the expected results. The T-SQL is tested against that, not against itself –
the same principle as independent verification in any engineering discipline.

### ADR-10 · Columnstore facts
Clustered columnstore indexes on both facts: ~10× compression and batch-mode
execution for the aggregate queries Power BI generates, with a unique
nonclustered index on the natural key to keep `MERGE` efficient.
