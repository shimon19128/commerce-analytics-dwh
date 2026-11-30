import re, sys
import matplotlib
matplotlib.use("Agg")
import matplotlib.pyplot as plt
from matplotlib.ticker import FuncFormatter
log = open(sys.argv[1]).read()
def block(name):
    m = re.search(r"##MART %s\n(.*?)##END" % name, log, re.S)
    rows = []
    for line in m.group(1).splitlines():
        line = line[29:] if re.match(r"\d{4}-\d\d-\d\dT", line) else line
        line = line.strip()
        if line and "|" in line: rows.append(line.split("|"))
    return rows
mon, prod, ch, dq = block("monthly"), block("products"), block("channels"), block("dq")
NAVY, BLUE, TEAL, ORANGE, RED, GREY = "#1F3864", "#2E75B6", "#00A6A6", "#F4A259", "#BC4B51", "#9AA5B1"
plt.rcParams.update({"font.family": "DejaVu Sans", "font.size": 10, "axes.spines.top": False, "axes.spines.right": False,
                     "axes.edgecolor": "#C9D1D9", "axes.titleweight": "bold", "axes.titlesize": 12, "axes.titlecolor": NAVY})
k = FuncFormatter(lambda v, _: f"₪{v/1000:.0f}k")
fig, ax = plt.subplots(2, 2, figsize=(14, 8.6), dpi=150)
fig.patch.set_facecolor("white")
m = [r[0][2:] for r in mon]
rev = [int(r[2]) for r in mon]; ads = [int(r[4]) for r in mon]; cm = [int(r[5]) for r in mon]
a = ax[0, 0]
a.bar(m, rev, color=BLUE, alpha=.25, label="Net revenue (ex VAT)")
a.plot(m, cm, color=NAVY, lw=2.4, marker="o", ms=4, label="Contribution margin")
a.plot(m, ads, color=ORANGE, lw=2, marker="o", ms=3, label="Ad spend")
a.yaxis.set_major_formatter(k); a.set_title("Revenue, ad spend and contribution margin by month")
a.legend(frameon=False, fontsize=9, loc="upper left"); a.tick_params(axis="x", labelsize=8)
p = sorted(prod, key=lambda r: int(r[3]))
names = [r[0].replace("DSK-", "") for r in p]; pc = [int(r[3]) for r in p]; pr = [int(r[2]) for r in p]
a = ax[0, 1]
bars = a.barh(names, pc, color=[TEAL if "KIT" in n else NAVY for n in names])
for b, c, r in zip(bars, pc, pr):
    a.text(b.get_width(), b.get_y() + b.get_height()/2, f"  {c/r:.0%} margin", va="center", fontsize=8, color="#4B5563")
a.xaxis.set_major_formatter(k); a.set_title("Contribution margin by product (kits in teal)")
paid = [r for r in ch if r[3] != "0"]
a = ax[1, 0]
labels = [r[0] for r in paid]; orders = [int(r[1]) for r in paid]; claimed = [int(r[4]) for r in paid]
x = range(len(labels)); w = .36
a.bar([i - w/2 for i in x], orders, w, color=NAVY, label="Orders recorded in Shopify")
a.bar([i + w/2 for i in x], claimed, w, color=ORANGE, label="Purchases claimed by the platform")
for i, (o, c, r) in enumerate(zip(orders, claimed, paid)):
    a.text(i + w/2, c, f"+{(c-o)/o:.0%}", ha="center", va="bottom", fontsize=9, color=RED, fontweight="bold")
    a.text(i - w/2, o, f"ROAS {int(r[2])/int(r[3]):.1f}", ha="center", va="bottom", fontsize=8, color=NAVY)
a.set_xticks(list(x)); a.set_xticklabels(labels); a.legend(frameon=False, fontsize=9)
a.set_title("Attribution gap: ad platforms over-claim conversions")
d = sorted(dq, key=lambda r: int(r[2]))
a = ax[1, 1]
a.barh([r[0] for r in d], [int(r[2]) for r in d], color=[ORANGE if r[1] == "WARNING" else RED for r in d])
a.set_title("Data-quality issues caught (red = quarantined, orange = warning)"); a.tick_params(axis="y", labelsize=8)
fig.suptitle("Commerce Analytics DWH: mart output after both deliveries (synthetic demo data)", fontsize=14, color=NAVY, fontweight="bold", x=.01, ha="left")
fig.text(.01, .005, "Rendered from the mart views as printed by the CI run on SQL Server 2022. The Power BI report is built on the same views.", fontsize=8, color="#6B7280")
fig.tight_layout(rect=(0, .02, 1, .96))
fig.savefig(sys.argv[2], facecolor="white")
