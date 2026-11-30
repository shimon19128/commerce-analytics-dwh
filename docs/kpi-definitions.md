# KPI definitions

One definition per metric, implemented once (`sql/09_marts.sql`) and mirrored in
`powerbi/measures.dax`. All money is **ILS excluding VAT**.

| KPI | Definition | Why it matters |
|---|---|---|
| **Net revenue** | Σ (quantity × shelf price − line discount) ÷ (1 + VAT rate on the order date), refunded lines excluded | Israeli shelf prices include VAT (18 % since 2025-01-01); VAT is not the business's money |
| **Orders** | Distinct non-refunded orders | Volume |
| **AOV** | Net revenue ÷ orders | Basket size; caps what may be spent to win an order |
| **COGS** | quantity × Σ(component qty × supplier unit cost in USD valid on the order date) × Bank of Israel USD rate on/before the order date | Kits have no cost in Shopify; costs and exchange rates change over time |
| **Shipping net** | Shipping fee charged (ex VAT) − courier invoice (USD → ILS); both allocated to lines by revenue share | "Free shipping" is a real cost that is usually invisible |
| **Gross profit** | Net revenue − COGS + shipping net | Profit before marketing |
| **Ad spend** | Meta + Google spend (ILS) | |
| **Contribution margin** | Gross profit − ad spend | The number that decides whether the business is viable |
| **MER** | Net revenue ÷ total ad spend | Blended efficiency, immune to platform attribution bias |
| **Channel ROAS** | Channel net revenue (from Shopify, via channel rules) ÷ channel ad spend | Revenue measured in Shopify, not as claimed by the ad platform |
| **Attribution gap %** | (Platform-reported conversions − Shopify orders) ÷ Shopify orders | Ad platforms over-claim; this quantifies by how much |
| **Blended CAC** | Ad spend ÷ new customers (first order in the period) | Cost to acquire a customer |
| **Product contribution margin** | Product net revenue − COGS − shipping subsidy − allocated ad spend (monthly ad spend × the product's share of paid-channel revenue) | Which products deserve the budget |
| **Component demand** | Units of each physical product, singles + units inside kits | What to order from the supplier |
| **Data quality score** | 1 − quarantined rows ÷ rows checked | Trust in the numbers |

### Treatment rules
* **Refunds / cancellations** – excluded from revenue and COGS (goods restocked); their shipping cost stays a cost.
* **Missing supplier cost** – the line is loaded (the revenue is real), COGS is `NULL`, a `COST_MISSING` warning is logged, and margin views expose `lines_missing_cost` so an unknown margin is never shown as a 100 % margin.
* **Channel** – first matching rule in `config/channel_rules.csv` by priority (tag → discount-code prefix → UTM source); no match = *Direct / untracked*.
* **Dates** – reporting uses the Israel-local order date; the UTC timestamp is used only to detect impossible future dates.
