"""Exercise the release finance CLI with synthetic usage, rates and receipts."""
from datetime import datetime, timezone
from decimal import Decimal
import json
from pathlib import Path
import sqlite3
import subprocess
import sys
import tempfile

finance, importer = map(lambda value: Path(value).resolve(), sys.argv[1:])


def timestamp(day):
    return int(datetime.fromisoformat(day).replace(tzinfo=timezone.utc).timestamp() * 1000)


def invoke(*args):
    return json.loads(subprocess.check_output([finance, *map(str, args)], text=True))


def save(path, data):
    path.write_text(json.dumps(data))
    return path


def rate(amount, units=1_000_000):
    return {"amount": amount, "units": units}


with tempfile.TemporaryDirectory() as raw:
    root = Path(raw)
    db = root / "usage.sqlite"
    history = root / "history.json"
    event_json = root / "event.json"
    sources = root / "empty"
    sources.mkdir()
    subprocess.run([importer, "--db", db, "--codex", sources, "--claude", sources,
                    "--opencode", sources / "missing.db"], check=True, stdout=subprocess.DEVNULL)
    before = timestamp("2026-01-01")
    after = timestamp("2026-02-01")
    def version(date, input_price):
        base = {"input": rate(input_price), "output": rate("10"), "cacheRead": rate("0.5"),
                "cacheWrite5m": rate("2"), "cacheWrite1h": rate("4"),
                "webSearch": rate("10", 1000), "webFetch": rate("0", 1000)}
        long = dict(base, input=rate("8"))
        return {"provider": "fixture", "model": "canonical", "aliases": ["nickname"], "currency": "USD",
                "effectiveAt": date, "verifiedAt": date, "source": "local", "scope": "test",
                "tiers": [{"minimumInput": 0, "rates": base}, {"minimumInput": 2_000_000, "rates": long}]}

    save(root / "update.json", {"format": 1, "prices": [version(before, "2"), version(after, "3")]})
    subprocess.run([finance, "merge", history, root / "update.json"], check=True)
    seed = invoke("catalog", history)["prices"]
    assert {row["provider"] for row in seed} >= {"openai", "anthropic", "google", "deepseek", "alibaba", "mistral", "xai"}

    counts = dict(uncachedInput=1_000_000, output=100_000, reasoning=75_000, cacheRead=200_000,
                  cacheWrite=300_000, cacheWrite5m=100_000, cacheWrite1h=200_000,
                  webSearch=10, webFetch=2)
    event = {"key": {"source": "subscription-tool", "sessionID": "s1", "recordID": "ev1"},
             "provider": "fixture", "model": "nickname", "funding": "subscription", "quality": "exact",
             "timestampMilliseconds": timestamp("2026-01-31"), "tokens": counts}
    save(event_json, event)
    estimated = invoke("estimate", event_json, history)
    assert Decimal(estimated["knownSubtotal"]["amount"]) == Decimal("4.20")
    assert Decimal(estimated["cacheSavings"]["amount"]) == Decimal("-0.10")
    assert Decimal(invoke("estimate", event_json, history, after)["knownSubtotal"]["amount"]) == Decimal("5.20")
    assert invoke("estimate", event_json, history, before - 1)["missing"] == ["tariff"]
    save(event_json, dict(event, tokens=dict(counts, cacheWrite5m=None)))
    assert invoke("estimate", event_json, history)["missing"] == ["cacheWrite"]
    save(event_json, dict(event, tokens=dict(counts, uncachedInput=1_500_000)))
    assert Decimal(invoke("estimate", event_json, history)["knownSubtotal"]["amount"]) == Decimal("14.20")
    save(event_json, dict(event, tokens=dict(counts, cacheRead=None)))
    assert invoke("estimate", event_json, history)["missing"] == ["context"]

    with sqlite3.connect(db) as connection:
        connection.executemany("""
            INSERT INTO usage_event (source, session_id, record_id, timestamp_ms, provider, model, funding, quality,
              uncached_input, cache_read, cache_write, output, reasoning, cache_write_5m, cache_write_1h,
              web_search, web_fetch)
            VALUES (?, 's1', 'ev1', ?, 'fixture', 'nickname', ?, 'exact', 1000000, 200000, 300000,
                    100000, 75000, 100000, 200000, 10, 2)
        """, [
            ("subscription-tool", timestamp("2026-01-31"), "subscription"),
            ("api-tool", timestamp("2026-02-01"), "api"),
            ("other-tool", timestamp("2026-02-01"), "unknown")
        ])

    def money(amount, currency):
        return {"amount": amount, "currency": currency}

    profile = {"format": 1, "currency": "EUR",
               "rates": [{"from": "USD", "to": "EUR", "effectiveAt": before, "multiplier": "0.9"},
                         {"from": "USD", "to": "EUR", "effectiveAt": after, "multiplier": "0.8"}],
               "subscriptions": [{"id": "test-plan", "service": "Test", "plan": "Monthly",
                                  "start": timestamp("2026-01-31"), "timeZone": "UTC",
                                  "periodUnit": "months", "periodCount": 1,
                                  "sources": ["subscription-tool"], "acceptUnknownFunding": False,
                                  "prices": [{"effectiveAt": before, "price": money("2", "EUR")}]}],
               "confirmedAPICharges": [{"id": "bill-1", "timestamp": after, "amount": money("10", "USD")}]}
    save(root / "profile.json", profile)
    report = invoke("report", db, before, timestamp("2026-02-13"), root / "profile.json", history)
    assert Decimal(report["subscription"]["knownSubtotal"]["amount"]) == Decimal("3.78")
    assert Decimal(report["apiUsageEstimate"]["knownSubtotal"]["amount"]) == Decimal("4.16")
    assert report["unknownFunding"]["events"] == 1
    assert Decimal(report["confirmedAPIKnownSubtotal"]["amount"]) == Decimal("8")
    plan = report["activeSubscriptions"][0]
    assert plan["nextPayment"] == timestamp("2026-02-28")
    assert Decimal(plan["difference"]["amount"]) == Decimal("1.78")
    assert Decimal(plan["coverageRatio"]) == Decimal("1.89")
    second = invoke("report", db, before, timestamp("2026-03-02"), root / "profile.json", history)
    assert second["activeSubscriptions"][0]["nextPayment"] == timestamp("2026-03-31")
    profile["subscriptions"].append(dict(profile["subscriptions"][0], id="overlap"))
    save(root / "profile.json", profile)
    overlap = invoke("report", db, before, timestamp("2026-02-13"), root / "profile.json", history)
    assert overlap["attributedToMultiplePlans"] == 1
    assert all(plan["ambiguousEvents"] == 1 and "difference" not in plan
               for plan in overlap["activeSubscriptions"])

    profile["subscriptions"] = [profile["subscriptions"][0], dict(
        profile["subscriptions"][0], id="second", service="Another", sources=["other-tool", "api-tool"],
        prices=[{"effectiveAt": before, "price": money("1", "EUR")}])]
    save(root / "profile.json", profile)
    comparison = invoke("report", db, before, timestamp("2026-02-13"), root / "profile.json", history)["serviceComparisons"]
    assert [row["service"] for row in comparison] == ["Another", "Test"]
    assert Decimal(comparison[0]["ratio"]) == Decimal("4.16")
    assert Decimal(comparison[0]["difference"]["amount"]) == Decimal("3.16")
    assert comparison[0]["events"] == 1
    assert Decimal(comparison[1]["ratio"]) == Decimal("1.89")

    profile["subscriptions"][1]["sources"].append("subscription-tool")
    save(root / "profile.json", profile)
    comparison = invoke("report", db, before, timestamp("2026-02-13"), root / "profile.json", history)["serviceComparisons"]
    assert all(row["hasSharedSources"] and "ratio" not in row for row in comparison)

    original = history.read_bytes()
    save(root / "update.json", {"format": 1, "prices": [version(after, "17")]})
    conflict = subprocess.run([finance, "merge", history, root / "update.json"], capture_output=True)
    assert conflict.returncode != 0 and history.read_bytes() == original
    rejected = subprocess.run([finance, "refresh", history, "http://example.invalid/prices.json"], capture_output=True)
    assert rejected.returncode != 0 and history.read_bytes() == original

print("Finance integration checks passed")
