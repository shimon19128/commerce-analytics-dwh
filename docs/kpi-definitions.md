# KPI definitions

One definition per metric, implemented once (in `sql/09_marts.sql` and mirrored
in `powerbi/measures.dax`). All money in USD, converted with the FX rate of the
order date.

| KPI | Definition | Why it matters |
|---|---|---|
| **Net revenue** | Σ (quantity × unit price − line discount) × FX, excluding refunded lines | What customers actually paid for goods |
| **Orders** | Distinct non-refunded orders | Volume |
| **AOV** | Net revenue ÷ orders | Basket size; drives how much can be spent to acquire an order |
| **COGS** | Σ quantity × supplier unit cost **valid on the order date** | Cost changes over time; using today's cost for last year's sales would distort margins |
| **Shipping net** | Shipping charged to customers − carrier invoice (both allocated to lines by revenue share) | Free shipping is a real cost that is usually invisible |
| **Gross profit** | Net revenue − COGS + shipping net | Profit before marketing |
| **Ad spend** | Meta spend + Google cost (micros ÷ 1,000,000) | |
| **Contribution margin** | Gross profit − ad spend | The number that decides if the business is viable |
| **MER** | Net revenue ÷ total ad spend | Blended efficiency, immune to platform attribution bias |
| **Channel ROAS** | Channel net revenue (Shopify, by UTM source) ÷ channel ad spend | Revenue measured in Shopify, not as claimed by the ad platform |
| **Attribution gap %** | (Platform-reported conversions − Shopify orders) ÷ Shopify orders | Ad platforms over-claim; this quantifies by how much |
| **Blended CAC** | Ad spend ÷ new customers (first order in period) | Cost to acquire a customer |
| **Product contribution margin** | Product net revenue − COGS − shipping subsidy − allocated ad spend; ad spend allocated by the product's share of paid-channel revenue in the month | Which products deserve the budget |
| **Data quality score** | 1 − quarantined rows ÷ rows checked | Trust in the numbers |

### Treatment rules
* **Refunds** – excluded from revenue and COGS (goods are restocked); their shipping cost remains a cost.
* **Missing supplier cost** – the line is loaded (revenue is real), COGS is `NULL`, and a `COST_MISSING` warning is logged. Margin views expose `lines_missing_cost` so nobody mistakes an unknown margin for a 100 % margin.
* **Unknown channel** – mapped to `Unknown` (channel 0), never dropped.
