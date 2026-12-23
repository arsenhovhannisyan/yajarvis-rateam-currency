"""Parser tests against saved rate.am fixtures (+ live page when RATEAM_LIVE=1)."""
import json
import os
import re
import sys
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "svc"))
import rateam_parse as rp  # noqa: E402

FIX = os.path.join(HERE, "fixtures")
NOW = 1798050000  # 2026-12-23T18:20Z, shortly after the fixtures were saved


def fixture(name):
    with open(os.path.join(FIX, name), encoding="utf-8") as f:
        return f.read()


def flight(*rows):
    return "\n".join(rows) + "\n"


class FixtureTests(unittest.TestCase):
    def test_full_html_fixture(self):
        r = rp.parse_rsc(fixture("banks_en.html"))
        self.assertEqual(len(r["banks"]), 17)
        self.assertEqual(r["warnings"], [])
        self.assertEqual(r["names"]["ardshinbank"], "Ardshinbank")
        self.assertEqual(r["names"]["vtbhayastan-bank"], "VTB Bank Armenia")  # parentheses removed
        usd = r["banks"]["ardshinbank"]["rates"]["USD"]
        self.assertEqual(usd["cash"], {"buy": 355.0, "sell": 359.0})
        self.assertEqual(usd["noncash"], {"buy": 355.0, "sell": 359.0})

    def test_rsc_fixtures_all_languages(self):
        for name, bank, expect in [("banks_en.rsc", "ameriabank", "Ameriabank"),
                                   ("banks_ru.rsc", "ameriabank", "Америабанк"),
                                   ("banks_hy.rsc", "ameriabank", "Ամերիաբանկ")]:
            r = rp.parse_rsc(fixture(name))
            self.assertEqual(len(r["banks"]), 17, name)
            self.assertEqual(r["names"][bank], expect)
            self.assertEqual(r["banks"]["ardshinbank"]["updated"], 1798044313)

    def test_ru_names_are_cleaned_for_tts(self):
        names = rp.parse_rsc(fixture("banks_ru.rsc"))["names"]
        self.assertEqual(names["fast-bank"], "Фаст Банк")      # upstream has trailing \r\n
        self.assertEqual(names["yunibank"], "Юнибанк")         # upstream "Юнибанк/Армения"
        for n in names.values():
            self.assertTrue(n.isprintable() and n == n.strip(), repr(n))

    def test_currency_alias_and_card(self):
        b = rp.parse_rsc(fixture("banks_ru.rsc"))["banks"]
        self.assertIn("RUB", b["ardshinbank"]["rates"])
        self.assertNotIn("RUR", b["ardshinbank"]["rates"])
        self.assertEqual(b["acba-bank"]["rates"]["USD"]["card"], {"buy": 354.5, "sell": 359.5})

    def test_api_json_fixture(self):
        r = rp.parse_api_json(fixture("api_rates_bank.json"))
        self.assertEqual(len(r["banks"]), 17)
        b = r["banks"]["ardshinbank"]
        self.assertEqual(b["updated"], 1798044313)  # naive ISO is UTC (matches RSC ms)
        self.assertEqual(b["rates"]["USD"]["cash"], {"buy": 355.0, "sell": 359.0})
        self.assertIsNone(b["name"])

    def test_outlier_filter_drops_foreign_quoted_card_rates(self):
        banks = rp.parse_rsc(fixture("banks_ru.rsc"))["banks"]
        self.assertEqual(banks["konvers-bank"]["rates"]["USD"]["card"]["sell"], 85.14)
        w = rp.drop_outliers(banks)
        self.assertIn("konvers-bank/USD/card: outlier dropped", w)
        self.assertNotIn("card", banks["konvers-bank"]["rates"]["USD"])
        self.assertIn("cash", banks["konvers-bank"]["rates"]["USD"])  # rest of bank kept
        self.assertIn("card", banks["acba-bank"]["rates"]["USD"])     # sane card kept
        self.assertNotIn("card", banks["konvers-bank"]["rates"]["CNY"])  # card CNY 0.12 dropped, cash kept
        # a genuine wide spread is NOT an outlier (regression: x1.3 band dropped it)
        self.assertEqual(banks["biblos-bank-armenia"]["rates"]["RUB"]["cash"], {"buy": 3.11, "sell": 4.61})
        self.assertEqual(sorted(w), ["konvers-bank/CNY/card: outlier dropped", "konvers-bank/EUR/card: outlier dropped",
                                     "konvers-bank/USD/card: outlier dropped"])
        p = rp.build_payload(banks, {}, NOW)
        self.assertGreater(p["summary"]["USD"]["card"]["best_sell"]["rate"], 300)

    def test_build_payload_from_fixture(self):
        r = rp.parse_rsc(fixture("banks_ru.rsc"))
        rp.drop_outliers(r["banks"])
        p = rp.build_payload(r["banks"], {"ru": r["names"]}, NOW)
        s = p["summary"]["USD"]["cash"]
        allb = [b for b in p["banks"] if "cash" in b["rates"].get("USD", {})]
        self.assertEqual(s["best_buy"]["rate"], max(b["rates"]["USD"]["cash"]["buy"] for b in allb))
        self.assertEqual(s["best_sell"]["rate"], min(b["rates"]["USD"]["cash"]["sell"] for b in allb))
        ard = next(b for b in p["banks"] if b["code"] == "ardshinbank")
        self.assertEqual(ard["name_ru"], "Ардшинбанк")
        self.assertEqual(ard["name"], "Ардшинбанк")  # no en names yet -> parsed name


class RobustnessTests(unittest.TestCase):
    def base_rows(self):
        return [
            '0:["$","div",null,{"organizationRates":"$1","organizations":"$9"}]',
            '1:{"bank-a":"$2","bank-b":"$3","bank-c":"$4","bank-d":"$5"}',
            '2:{"lastUpdated":1798044310000,"rates":"$6"}',
            '3:{"lastUpdated":1798044311000,"rates":{"USD":{"CASH":{"buy":"350","sell":"360"}}}}',
            '4:{"lastUpdated":1798044312000,"rates":"$7"}',
            '5:{"lastUpdated":1798044313000,"rates":"$ff"}',
            '6:{"USD":{"CASH":"$8","CLEARING":{"buy":"bad","sell":"0"}},"EUR":{"CASH":{"buy":"380"}},"USD/EUR":{"CASH":{"buy":"1"}}}',
            '7:{"USD":{"CASH":{"buy":"352","sell":"358"},"CARD":{"buy":null}}}',
            '8:{"buy":"351.5","sell":"359.5"}',
            '9:{"bank-a":"$a","bank-b":"$b","bank-c":"$c"}',
            'a:{"name":"Bank A","code":"bank-a","organizationType":"BANK"}',
            'b:{"name":"Bank B","code":"bank-b","organizationType":"BANK"}',
            'c:{"name":null,"code":"bank-c","organizationType":"BANK"}',
        ]

    def test_missing_fields_and_banks_do_not_break_the_rest(self):
        r = rp.parse_rsc(flight(*self.base_rows()))
        b = r["banks"]
        self.assertEqual(sorted(b), ["bank-a", "bank-b", "bank-c"])  # bank-d: dangling rates ref
        self.assertIn("bank-d: rates missing", r["warnings"])
        self.assertEqual(b["bank-a"]["rates"]["USD"], {"cash": {"buy": 351.5, "sell": 359.5}})  # bad noncash dropped
        self.assertEqual(b["bank-a"]["rates"]["EUR"]["cash"], {"buy": 380.0, "sell": None})  # missing sell
        self.assertNotIn("USD/EUR", b["bank-a"]["rates"])
        self.assertEqual(b["bank-c"]["rates"]["USD"], {"cash": {"buy": 352.0, "sell": 358.0}})  # CARD null dropped
        self.assertIsNone(b["bank-c"]["name"])
        self.assertIn("bank-c: name missing", r["warnings"])

    def test_bank_without_rates_key_or_org_is_handled(self):
        rows = self.base_rows()
        rows[3] = '3:{"lastUpdated":1798044311000}'          # no "rates" key at all
        rows.append('d:{"name":"Bank E","code":"bank-e","organizationType":"BANK"}')  # org without rates
        r = rp.parse_rsc(flight(*rows))
        self.assertNotIn("bank-b", r["banks"])
        self.assertNotIn("bank-e", r["banks"])
        self.assertIn("bank-a", r["banks"])
        p = rp.build_payload(r["banks"], {}, NOW)
        names = {x["code"]: x["name"] for x in p["banks"]}
        self.assertEqual(names["bank-c"], "Bank C")  # derived from code

    def test_non_bank_orgs_are_excluded(self):
        rows = self.base_rows()
        rows[-1] = 'c:{"name":"Exch","code":"bank-c","organizationType":"EXCHANGE_POINT"}'
        r = rp.parse_rsc(flight(*rows))
        self.assertNotIn("bank-c", r["banks"])
        self.assertNotIn("bank-c", r["names"])

    def test_text_rows_with_newlines_and_multibyte(self):
        # text content (e.g. an article) that contains a newline and a well-formed fake rate row
        fake = '77:{"bank-x":{"lastUpdated":1798044310000,"rates":{"USD":{"CASH":{"buy":"999","sell":"999"}}}}}'
        txt = "строка\n" + fake + "\nконец"
        t = f'f:T{len(txt.encode()):x},{txt}'
        r = rp.parse_rsc(t + flight(*self.base_rows()))
        self.assertEqual(sorted(r["banks"]), ["bank-a", "bank-b", "bank-c"])
        # control: the same fake row outside a T row IS parsed
        r2 = rp.parse_rsc(flight(fake, *self.base_rows()))
        self.assertIn("bank-x", r2["banks"])

    def test_ref_cycles_and_garbage_terminate(self):
        rows = self.base_rows() + ['e:"$e"', 'zz:{"oops"', 'not a row', '10:{"k":"$10"}', '11:{"bank-x":"$11"}']
        r = rp.parse_rsc(flight(*rows))
        self.assertIn("bank-a", r["banks"])

    def test_path_refs(self):
        rows = self.base_rows()
        rows[8] = '8:{"wrap":{"buy":"351.5","sell":"359.5"}}'
        rows[6] = rows[6].replace('"$8"', '"$8:wrap"')
        r = rp.parse_rsc(flight(*rows))
        self.assertEqual(r["banks"]["bank-a"]["rates"]["USD"]["cash"], {"buy": 351.5, "sell": 359.5})

    def test_not_a_flight_document(self):
        with self.assertRaises(rp.ParseError):
            rp.parse_rsc("<html><body>Cloudflare challenge</body></html>")
        with self.assertRaises(rp.ParseError):
            rp.parse_rsc("x" * (rp.MAX_INPUT_BYTES + 1))
        with self.assertRaises(rp.ParseError):
            rp.parse_api_json("[1,2]")
        with self.assertRaises(rp.ParseError):
            rp.parse_api_json("{not json")

    def test_html_wrapper_is_unescaped(self):
        body = flight(*self.base_rows())
        html = "<html><script>self.__next_f.push([0])</script>" + "".join(
            f"<script>self.__next_f.push([1,{json.dumps(body[i:i + 50])}])</script>" for i in range(0, len(body), 50))
        r = rp.parse_rsc(html)
        self.assertEqual(sorted(r["banks"]), ["bank-a", "bank-b", "bank-c"])

    def test_api_json_partial(self):
        doc = {"good": {"lastUpdated": "2026-12-23T16:45:13", "rates": {"RUR": {"CASH": {"buy": "4.1", "sell": "4.4"}}}},
               "nolast": {"rates": {"USD": {"CASH": {"buy": "350"}}}},
               "bad": "string", "BAD CODE": {"rates": {}}, "empty": {"lastUpdated": None, "rates": {}}}
        r = rp.parse_api_json(json.dumps(doc))
        self.assertEqual(sorted(r["banks"]), ["good", "nolast"])
        self.assertEqual(r["banks"]["good"]["rates"]["RUB"]["cash"], {"buy": 4.1, "sell": 4.4})
        self.assertIsNone(r["banks"]["nolast"]["updated"])


class ValueTests(unittest.TestCase):
    def test_to_rate(self):
        for v, e in [("355.0", 355.0), ("4,18", 4.18), (12, 12.0), ("0", None), ("-1", None), ("nan", None),
                     ("inf", None), (True, None), ("", None), ("1" * 30, None), (None, None), ("1e9", None)]:
            self.assertEqual(rp.to_rate(v), e, v)

    def test_to_epoch(self):
        self.assertEqual(rp.to_epoch(1798044313000), 1798044313)
        self.assertEqual(rp.to_epoch(1798044313), 1798044313)
        self.assertEqual(rp.to_epoch("2026-12-23T16:45:13"), 1798044313)
        self.assertEqual(rp.to_epoch("2026-12-23T20:45:13+04:00"), 1798044313)
        self.assertIsNone(rp.to_epoch("yesterday"))
        self.assertIsNone(rp.to_epoch(True))

    def test_codes_and_currencies_use_ascii_fullmatch(self):
        r = rp.parse_api_json(json.dumps({
            "ok-bank": {"rates": {"USD": {"CASH": {"buy": "350"}}, "US\u0661": {"CASH": {"buy": "1"}}}},
            "bank\n": {"rates": {"USD": {"CASH": {"buy": "350"}}}},
            "банк": {"rates": {"USD": {"CASH": {"buy": "350"}}}}}))
        self.assertEqual(list(r["banks"]), ["ok-bank"])
        self.assertEqual(list(r["banks"]["ok-bank"]["rates"]), ["USD"])


class SummaryTests(unittest.TestCase):
    def banks(self):
        return {
            "a": {"name": "A", "updated": NOW - 60, "rates": {"USD": {"cash": {"buy": 355.0, "sell": 359.0}}}},
            "b": {"name": "B", "updated": NOW - 60, "rates": {"USD": {"cash": {"buy": 356.0, "sell": 358.0}}}},
            "c": {"name": "C", "updated": NOW - 60, "rates": {"USD": {"cash": {"buy": 356.0, "sell": None}}}},
            "old": {"name": "O", "updated": NOW - 4 * 86400, "rates": {"USD": {"cash": {"buy": 400.0, "sell": 300.0}}}},
        }

    def test_best_and_average(self):
        p = rp.build_payload(self.banks(), {"ru": {"a": "А"}}, NOW)
        s = p["summary"]["USD"]["cash"]
        self.assertEqual(s["best_buy"], {"rate": 356.0, "banks": ["b", "c"]})  # tie -> both
        self.assertEqual(s["best_sell"], {"rate": 358.0, "banks": ["b"]})
        self.assertAlmostEqual(s["avg_buy"], (355 + 356 + 356) / 3, places=3)
        self.assertAlmostEqual(s["avg_sell"], (359 + 358) / 2, places=3)
        self.assertEqual((s["n_buy"], s["n_sell"]), (3, 2))

    def test_old_bank_listed_but_excluded_from_summary(self):
        p = rp.build_payload(self.banks(), {}, NOW)
        old = next(b for b in p["banks"] if b["code"] == "old")
        self.assertTrue(old["old"])
        self.assertNotIn("old", p["summary"]["USD"]["cash"]["best_buy"]["banks"])

    def test_names_per_language_with_fallbacks(self):
        p = rp.build_payload(self.banks(), {"ru": {"a": "Банк А"}, "en": {"a": "Bank A"}}, NOW)
        a = next(b for b in p["banks"] if b["code"] == "a")
        self.assertEqual((a["name"], a["name_ru"], a["name_hy"]), ("Bank A", "Банк А", "Bank A"))
        b = next(x for x in p["banks"] if x["code"] == "b")
        self.assertEqual((b["name"], b["name_ru"], b["name_hy"]), ("B", "B", "B"))


@unittest.skipUnless(os.environ.get("RATEAM_LIVE") == "1", "set RATEAM_LIVE=1 to hit www.rate.am")
class LiveTests(unittest.TestCase):
    def test_live_rsc_and_api(self):
        import rateam_svc as svc
        doc = svc.http_get(svc.PAGE_URL.format(lang="ru"), {"RSC": "1"}, 15)
        r = rp.parse_rsc(doc)
        self.assertGreaterEqual(len(r["banks"]), 10)
        self.assertIn("USD", r["banks"]["ardshinbank"]["rates"])
        html = svc.http_get(svc.PAGE_URL.format(lang="en"), {}, 20)
        self.assertGreaterEqual(len(rp.parse_rsc(html)["banks"]), 10)
        api = rp.parse_api_json(svc.http_get(svc.API_URL, {}, 15))
        self.assertGreaterEqual(len(api["banks"]), 10)
        # the two sources agree on Ardshinbank USD cash (same backend)
        self.assertEqual(api["banks"]["ardshinbank"]["rates"]["USD"]["cash"],
                         r["banks"]["ardshinbank"]["rates"]["USD"]["cash"])
        for code in ("ardshinbank", "ameriabank", "acba-bank"):
            self.assertTrue(re.fullmatch(r"[^\x00-\x1f]+", r["names"][code]))


if __name__ == "__main__":
    unittest.main()
