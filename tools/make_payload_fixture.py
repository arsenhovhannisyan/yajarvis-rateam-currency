"""Build the Python reference payloads the Lua port is checked against.

tests/fixtures/svc_payload.json   what rateam-svc served (RSC fixture)          [deprecated svc]
tests/fixtures/api_expected.json  what the 1.1 plugin must compute from tests/fixtures/api_rates_bank.json

python3 -I tools/make_payload_fixture.py
"""
import json
import os
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(ROOT, "svc"))
import rateam_parse as rp  # noqa: E402

NOW = 1798050000
FIX = os.path.join(ROOT, "tests", "fixtures")


def load(name):
    with open(os.path.join(FIX, name), encoding="utf-8") as f:
        return rp.parse_rsc(f.read())


ru, en, hy = load("banks_ru.rsc"), load("banks_en.rsc"), load("banks_hy.rsc")
rp.drop_outliers(ru["banks"])
payload = rp.build_payload(ru["banks"], {"ru": ru["names"], "en": en["names"], "hy": hy["names"]}, NOW)
payload.update({"source": "rate.am", "via": "rsc", "fetched_at": NOW - 60, "age_s": 60, "stale": False,
                "last_error": None, "warnings": 4})
with open(os.path.join(FIX, "svc_payload.json"), "w", encoding="utf-8") as f:
    json.dump(payload, f, ensure_ascii=False, separators=(",", ":"))
with open(os.path.join(FIX, "api_rates_bank.json"), encoding="utf-8") as f:
    api = rp.parse_api_json(f.read())
rp.drop_outliers(api["banks"])
expected = rp.build_payload(api["banks"], {"ru": ru["names"], "en": en["names"], "hy": hy["names"]}, NOW)
with open(os.path.join(FIX, "api_expected.json"), "w", encoding="utf-8") as f:
    json.dump(expected, f, ensure_ascii=False, separators=(",", ":"))
payload = expected
for cur in ("USD", "EUR", "RUB"):
    for kind in ("cash", "noncash"):
        print(cur, kind, json.dumps(payload["summary"][cur][kind], ensure_ascii=False))
for b in payload["banks"]:
    if b["code"] in ("ardshinbank", "aydi-bank", "mellat-bank"):
        print(b["code"], b["name"], b["name_ru"], b["name_hy"], json.dumps(b["rates"].get("USD")), sorted(b["rates"]))
