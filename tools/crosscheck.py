"""Independent cross-check: best/avg straight from rate.am's /api/rates JSON (not the RSC path rateam-svc uses).

python3 -I tools/crosscheck.py
Prints, per currency (cash), best buy / best sell with bank codes and the averages, plus Ardshinbank USD cash,
so the spoken answers can be compared number by number.
"""
import json
import urllib.request

UA = "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0 Safari/537.36"
req = urllib.request.Request("https://www.rate.am/api/rates?organizationType=BANK", headers={"User-Agent": UA})
with urllib.request.urlopen(req, timeout=20) as r:
    doc = json.loads(r.read(4 << 20))

for cur, key in (("USD", "USD"), ("EUR", "EUR"), ("RUB", "RUR")):
    for kind, k in (("cash", "CASH"),):
        buys, sells = [], []
        for code, e in doc.items():
            p = (e.get("rates") or {}).get(key, {}).get(k)
            if not p:
                continue
            if float(p.get("buy") or 0) > 0:  # rate.am uses "0.0" for "no rate"
                buys.append((float(p["buy"]), code))
            if float(p.get("sell") or 0) > 0:
                sells.append((float(p["sell"]), code))
        bb = max(v for v, _ in buys)
        bs = min(v for v, _ in sells)
        print(f"{cur} {kind}: best_buy {bb} {[c for v, c in buys if v == bb]}  best_sell {bs} "
              f"{[c for v, c in sells if v == bs]}  avg_buy {sum(v for v, _ in buys) / len(buys):.2f} "
              f"avg_sell {sum(v for v, _ in sells) / len(sells):.2f}  n={len(buys)}/{len(sells)}")
print("ardshinbank USD cash:", doc["ardshinbank"]["rates"]["USD"]["CASH"])
