"""
Suite for quote_change_or_refund, run against real PostgreSQL + PostgREST.

Refund totals are golden: they depend only on seeded data and fare rules, so
they are asserted exactly. Change totals come from ops.fn_market_fare, which is
hash-derived, so they are snapshotted -- a fare-rule change then produces a
readable diff rather than a mystery.
"""
import json
import re
from decimal import Decimal

import pytest

from conftest import apply_schema, run_psql

MONEY_RE = re.compile(r"\d[\d,]*\.\d{2}")

# `hours_to_departure` is rendered with two decimals, so a refusal message reads
# "at 60.00 hours before departure". That is a duration, not a price. Excise
# duration phrases before hunting for leaked money so the check stays meaningful
# instead of merely strict.
DURATION_RE = re.compile(r"\d[\d,]*\.\d{2}\s*hours")


def money_leak(payload):
    """Return the first genuinely monetary figure in a payload, or None."""
    serialized = DURATION_RE.sub("", json.dumps(payload))
    found = MONEY_RE.search(serialized)
    return found.group() if found else None


def amount(value):
    """JSON has no decimal type, so 1040.00 arrives as 1040.0. Compare exactly."""
    return Decimal(str(value))


def line_items(result):
    return {li["label"]: li for li in result["quote"]["refund_option"]["line_items"]}


# ---------------------------------------------------------------------------
# Golden refund totals
# ---------------------------------------------------------------------------

GOLDEN_REFUNDS = {
    # 2400 base, 70% pct_of_base penalty -> 720, plus 320 taxes.
    # Surcharge and checked bag both excluded by the SAVER-CN band.
    "TC7K2P9M": "1040.00",
    # Inside 24h: base is non_refundable, but taxes (410 x 2 pax) still return.
    "TC4M1Q8X": "820.00",
    # 2 segments, 1 flown -> unused_ratio 0.5. Base, taxes and surcharge all
    # prorated, 5% penalty, surcharge refundable under FLEX-CN.
    "TC9R3T5B": "2090.00",
    # 5200 base less 15% -> 4420, plus 640 taxes and 300 surcharge.
    # Insurance is refundable on the item but barred by the band.
    "TC2B6V4L": "5360.00",
    # 4900 base less 5% -> 4655, plus 720 taxes and 410 surcharge.
    "TC3F8L2W": "5785.00",
    # Hotel inside the free-cancellation window: no penalty, (880 + 96) x 2.
    "TC5J1P6H": "1952.00",
}


@pytest.mark.parametrize("booking_ref,expected", sorted(GOLDEN_REFUNDS.items()))
def test_refund_totals_are_golden(call_tool, booking_ref, expected):
    result = call_tool(booking_ref)
    assert result["status"] == "ok", result
    assert result["validation"]["verdict"] == "pass", result["validation"]
    assert amount(result["quote"]["refund_option"]["total"]) == Decimal(expected)


def test_every_good_booking_validates(call_tool):
    for booking_ref in GOLDEN_REFUNDS:
        result = call_tool(booking_ref)
        validation = result["validation"]
        assert validation["failed_count"] == 0, (booking_ref, validation)
        assert validation["agent_instruction"] == "Cleared for delivery to customer."


# ---------------------------------------------------------------------------
# Change totals: snapshot, do not hand-compute
# ---------------------------------------------------------------------------

SNAPSHOT_DATE = "2026-09-09"
SNAPSHOT_REFS = ["TC7K2P9M", "TC9R3T5B", "TC2B6V4L", "TC3F8L2W", "TC5J1P6H"]


def test_change_options_match_snapshot(call_tool, snapshot):
    captured = {}
    for booking_ref in SNAPSHOT_REFS:
        result = call_tool(booking_ref, new_date=SNAPSHOT_DATE)
        assert result["status"] == "ok", result
        captured[booking_ref] = result["quote"]["change_option"]

    expected, path = snapshot("change_options", captured)
    assert captured == expected, (
        "change_option drifted from the committed snapshot. If a fare rule changed "
        f"on purpose, delete {path.name} and re-run to re-baseline."
    )


# ---------------------------------------------------------------------------
# Required behavioral assertions
# ---------------------------------------------------------------------------

def test_failed_validation_blocks_and_discloses_no_figures(call_tool, conversation):
    """
    TC8H2N7D's paid_total disagrees with its components by 500, so A2 fails.

    The schema writes amounts into A2 and A3 detail strings, so the tool's
    redaction is what keeps this payload figure-free. Without it the agent would
    read "Components 2330.00 vs recorded paid_total 2830.00" and could quote it.
    """
    result = call_tool("TC8H2N7D")

    assert result["status"] == "blocked"
    assert "quote" not in result, "blocked payload must not carry a quote"

    validation = result["validation"]
    assert validation["verdict"] == "fail"
    assert validation["failed_count"] == 1
    failed = [a["id"] for a in validation["assertions"] if not a["pass"]]
    assert failed == ["A2_PAID_TOTAL_RECONCILES"], failed

    assert result["agent_instruction"] == (
        "BLOCKED. Do not state a figure. Escalate with this report attached."
    )

    serialized = json.dumps(result)
    leaked = money_leak(result)
    assert leaked is None, f"blocked payload leaked a figure: {leaked}"
    for leaked in ("2330", "2830", "1900", "280"):
        assert leaked not in serialized, f"blocked payload leaked {leaked}"

    # A2, A3 and A7 all embed amounts in their SQL details and were scrubbed,
    # not passed on. A7 in particular states the itemisation sum and the total.
    redacted = {a["id"] for a in validation["assertions"] if "[redacted]" in a["detail"]}
    assert redacted == {
        "A2_PAID_TOTAL_RECONCILES",
        "A3_REFUND_WITHIN_PAID",
        "A7_ITEMISATION_SUMS_TO_TOTAL",
    }

    # And the failure was logged for escalation.
    assert conversation.errors
    assert conversation.errors[-1]["payload"]["failed"] == ["A2_PAID_TOTAL_RECONCILES"]


def test_no_applicable_fare_rule_is_unresolved(call_tool):
    result = call_tool("QN5W9K1F")

    assert result["status"] == "unresolved"
    assert result["reason_code"] == "NO_APPLICABLE_FARE_RULE"
    assert result["escalate"] is True
    assert "quote" not in result
    # No amount was invented in place of the one that could not be resolved.
    assert money_leak(result) is None
    # And nothing from the booking's actual money columns surfaced.
    serialized = json.dumps(result)
    for value in ("780", "90", "40", "910"):
        assert value not in serialized
    assert "CNY" not in serialized


def test_unknown_reference_is_booking_not_found(call_tool):
    result = call_tool("ZZ00ZZ00")
    assert result["status"] == "unresolved"
    assert result["reason_code"] == "BOOKING_NOT_FOUND"
    assert "quote" not in result


def test_points_are_returned_in_kind_never_as_cash(call_tool):
    result = call_tool("TC7K2P9M")
    disbursement = result["quote"]["refund_option"]["disbursement"]

    points = [d for d in disbursement if d["method"] == "points"]
    assert len(points) == 1
    assert points[0]["form"] == "returned_in_kind"
    assert points[0]["points"] is not None

    for line in disbursement:
        if line["method"] in ("points", "voucher"):
            assert line["form"] == "returned_in_kind"
        else:
            assert line["points"] is None


def test_vouchers_are_also_returned_in_kind(call_tool):
    """TC2B6V4L was part-paid with a voucher, which must not come back as cash."""
    result = call_tool("TC2B6V4L")
    vouchers = [
        d for d in result["quote"]["refund_option"]["disbursement"]
        if d["method"] == "voucher"
    ]
    assert len(vouchers) == 1
    assert vouchers[0]["form"] == "returned_in_kind"


def test_non_refundable_base_still_returns_taxes(call_tool):
    result = call_tool("TC4M1Q8X")
    total = amount(result["quote"]["refund_option"]["total"])
    assert total > 0, "taxes must still be recovered when the base is forfeited"
    assert total == Decimal("820.00")

    items = line_items(result)
    # The whole base is consumed by the penalty.
    assert amount(items["Base fare (unused portion)"]["amount"]) == Decimal("3700.00")
    assert amount(items["Cancellation penalty"]["amount"]) == Decimal("3700.00")
    assert items["Taxes"]["refundable"] is True
    assert amount(items["Taxes"]["amount"]) == Decimal("820.00")


def test_change_not_permitted_inside_24_hours(call_tool):
    result = call_tool("TC4M1Q8X", new_date=SNAPSHOT_DATE)
    change = result["quote"]["change_option"]
    assert change["available"] is False
    assert "Inside 24 hours" in change["reason"]
    assert "Inside 24 hours" in result["quote"]["change_option"]["reason"]


def test_partially_flown_booking_prorates(call_tool):
    result = call_tool("TC9R3T5B")
    assert amount(result["quote"]["booking"]["unused_ratio"]) == Decimal("0.5")
    assert result["quote"]["booking"]["segments_used"] == 1
    assert result["quote"]["booking"]["total_segments"] == 2

    items = line_items(result)
    # 3600 -> 1800, 500 -> 250, 260 -> 130.
    assert amount(items["Base fare (unused portion)"]["amount"]) == Decimal("1800.00")
    assert amount(items["Taxes"]["amount"]) == Decimal("250.00")
    assert amount(items["Carrier surcharge"]["amount"]) == Decimal("130.00")
    assert amount(items["Cancellation penalty"]["amount"]) == Decimal("90.00")


def test_travel_credit_form_and_expiry(call_tool):
    result = call_tool("TC2B6V4L")
    refund = result["quote"]["refund_option"]
    assert refund["form"] == "travel_credit"
    assert refund["credit_expires_days"] == 365


def test_ancillary_needs_both_item_flag_and_band_permission(call_tool):
    """
    TC2B6V4L carries insurance flagged refundable on the item, under FLEX-CN's
    'Inside 3 days' band where ancillaries_refundable is false. Both must be
    true to pay out, so it is excluded. Without this test a refactor could
    quietly start paying it.
    """
    result = call_tool("TC2B6V4L")
    assert result["quote"]["policy_applied"]["ancillaries_refundable"] is False

    ancillaries = line_items(result)["Ancillaries"]
    assert amount(ancillaries["amount"]) == Decimal("180.00"), "the item was paid for"
    assert ancillaries["refundable"] is False, "but the band bars it"
    assert ancillaries["sign"] == "0", "so it contributes nothing"

    # And the exclusion is reflected in the total: 4420 + 640 + 300, no 180.
    assert amount(result["quote"]["refund_option"]["total"]) == Decimal("5360.00")


def test_surcharge_refundability_differs_by_rule(call_tool):
    """SAVER-CN never refunds the surcharge; FLEX-CN does. Same field, both ways."""
    saver = call_tool("TC7K2P9M")
    assert saver["quote"]["policy_applied"]["surcharge_refundable"] is False
    assert line_items(saver)["Carrier surcharge"]["sign"] == "0"

    flex = call_tool("TC3F8L2W")
    assert flex["quote"]["policy_applied"]["surcharge_refundable"] is True
    assert line_items(flex)["Carrier surcharge"]["sign"] == "+"


def test_no_date_leaves_the_change_side_unknown(call_tool):
    result = call_tool("TC7K2P9M", new_date=None)

    assert result["status"] == "ok"
    assert result["quote"]["change_option"]["available"] is None
    # The refund path is still fully priced.
    assert amount(result["quote"]["refund_option"]["total"]) == Decimal("1040.00")

    assert result["quote"]["change_option"]["reason"] == "No new date supplied."


@pytest.mark.parametrize("blank", ["", "   ", "NONE", "null", None])
def test_blank_date_extractions_are_treated_as_absent(call_tool, blank):
    result = call_tool("TC7K2P9M", new_date=blank)
    assert result["status"] == "ok"
    assert result["quote"]["change_option"]["available"] is None


def test_payload_carries_no_comparison_or_recommendation(call_tool):
    """
    Presenting two options requires no arithmetic, so nothing ranks them. The
    comparison layer and the advisory heuristic are gone from SQL entirely, not
    just hidden from the model.
    """
    result = call_tool("TC7K2P9M", new_date=SNAPSHOT_DATE)
    serialized = json.dumps(result)

    for gone in ("comparison", "advisory", "recommendation", "close_call",
                 "minimize_net_out_of_pocket", "net_out_of_pocket",
                 "ranking_by_net_out_of_pocket", "threshold_close_call_pct"):
        assert gone not in serialized, gone

    assert set(result["quote"]) == {
        "booking", "policy_applied", "refund_option", "change_option"
    }


def test_comparison_and_advisory_are_gone_from_sql_too(raw_quote):
    quote = raw_quote("TC7K2P9M", SNAPSHOT_DATE)
    for gone in ("comparison", "advisory", "recommendation", "recommendation_basis"):
        assert gone not in quote, gone


def test_repeated_calls_agree_on_every_figure(call_tool):
    """
    The tool lets the database stamp as_of, so `computed_at` differs between
    calls by design. Every monetary figure must not.
    """
    first = call_tool("TC7K2P9M", new_date=SNAPSHOT_DATE)
    second = call_tool("TC7K2P9M", new_date=SNAPSHOT_DATE)

    assert first["quote"]["refund_option"] == second["quote"]["refund_option"]
    assert first["quote"]["change_option"] == second["quote"]["change_option"]
    assert first["quote"]["change_option"] == second["quote"]["change_option"]


def test_validator_rederives_rather_than_trusting_the_quote(call_tool):
    """A1 must be present and passing, or nothing was independently checked."""
    result = call_tool("TC7K2P9M", new_date=SNAPSHOT_DATE)
    a1 = next(
        a for a in result["validation"]["assertions"]
        if a["id"] == "A1_REDERIVATION_MATCHES"
    )
    assert a1["pass"] is True


def test_only_two_rpc_calls_are_made(call_tool, monkeypatch):
    """
    N1/N4: exactly two calls, quote then validate, both POST RPC. Anything else
    means the tool grew a side effect or a third round trip.
    """
    import urllib.request

    original = urllib.request.urlopen
    seen = []

    def recording(request, *args, **kwargs):
        seen.append(request.full_url)
        return original(request, *args, **kwargs)

    monkeypatch.setattr(urllib.request, "urlopen", recording)
    result = call_tool("TC7K2P9M", new_date=SNAPSHOT_DATE)
    assert result["status"] == "ok"

    # The proxy hop means each tool call appears twice; take the tool's own.
    tool_calls = [u for u in seen if "/rest/v1/rpc/" in u]
    assert len(tool_calls) == 2, seen
    assert tool_calls[0].endswith("/rest/v1/rpc/fn_quote_options")
    assert tool_calls[1].endswith("/rest/v1/rpc/fn_validate_quote")


# ---------------------------------------------------------------------------
# Assertions: labels, groups, A7
# ---------------------------------------------------------------------------

EXPECTED_GROUPS = {
    "A1_REDERIVATION_MATCHES":      ("arithmetic_integrity", "Recalculated independently and matched"),
    "A2_PAID_TOTAL_RECONCILES":     ("arithmetic_integrity", "Charges reconcile with amount paid"),
    "A7_ITEMISATION_SUMS_TO_TOTAL": ("arithmetic_integrity", "Itemisation sums to the quoted total"),
    "A3_REFUND_WITHIN_PAID":        ("financial_bounds", "Refund does not exceed amount paid"),
    "A4_NO_NEGATIVE_DISBURSEMENT":  ("financial_bounds", "No negative disbursement"),
    "A5_NO_CASH_FOR_POINTS":        ("policy_fidelity", "Points and vouchers returned in kind"),
    "A6_POLICY_VERSION_RECORDED":   ("policy_fidelity", "Governing policy version recorded"),
}


def test_every_assertion_carries_a_label_and_group(call_tool):
    assertions = call_tool("TC7K2P9M")["validation"]["assertions"]
    assert len(assertions) == 7
    for a in assertions:
        group, label = EXPECTED_GROUPS[a["id"]]
        assert a["group"] == group, a["id"]
        assert a["label"] == label, a["id"]
        assert a["detail"], a["id"]


def test_group_counts_match_the_assertion_list(call_tool):
    for ref in GOLDEN_REFUNDS:
        validation = call_tool(ref)["validation"]
        tally = {}
        for a in validation["assertions"]:
            total, passed = tally.get(a["group"], (0, 0))
            tally[a["group"]] = (total + 1, passed + (1 if a["pass"] else 0))
        assert validation["groups"] == {
            g: {"total": t, "passed": p} for g, (t, p) in tally.items()
        }, ref
    # Three headings, seven rows.
    assert validation["groups"] == {
        "arithmetic_integrity": {"total": 3, "passed": 3},
        "financial_bounds":     {"total": 2, "passed": 2},
        "policy_fidelity":      {"total": 2, "passed": 2},
    }


def test_a7_passes_on_every_seeded_booking(call_tool):
    for ref in GOLDEN_REFUNDS:
        for date in (None, SNAPSHOT_DATE):
            a7 = next(a for a in call_tool(ref, new_date=date)["validation"]["assertions"]
                      if a["id"] == "A7_ITEMISATION_SUMS_TO_TOTAL")
            assert a7["pass"] is True, (ref, date)


@pytest.mark.parametrize("booking_ref,figure", [
    ("TC5J1P6H", "1952.00"),
    ("TC7K2P9M", "1040.00"),
])
def test_a7_detail_states_the_sum_and_the_total(call_tool, booking_ref, figure):
    a7 = next(a for a in call_tool(booking_ref)["validation"]["assertions"]
              if a["id"] == "A7_ITEMISATION_SUMS_TO_TOTAL")
    assert a7["detail"] == f"Itemisation sums to {figure} vs quoted total {figure}."


def test_a7_fails_when_a_line_item_is_perturbed(raw_quote, call_validate):
    """
    An assertion never observed failing is untested. Perturb one line item so the
    itemisation no longer sums to the quoted total.
    """
    quote = raw_quote("TC7K2P9M", SNAPSHOT_DATE)
    assert call_validate(quote)["verdict"] == "pass", "baseline must pass first"

    quote["refund_option"]["line_items"][0]["amount"] = 9999.99
    verdict = call_validate(quote)

    assert verdict["verdict"] == "fail"
    failed = [a["id"] for a in verdict["assertions"] if not a["pass"]]
    assert "A7_ITEMISATION_SUMS_TO_TOTAL" in failed
    # The group summary must reflect the failure, not just the flat list.
    assert verdict["groups"]["arithmetic_integrity"]["passed"] < 3


def test_a7_passes_when_refund_is_unavailable(raw_quote, call_validate):
    """Nothing to reconcile when there is no refund path."""
    quote = raw_quote("TC7K2P9M", SNAPSHOT_DATE)
    quote["refund_option"] = {"available": False, "reason": "test fixture"}

    a7 = next(a for a in call_validate(quote)["assertions"]
              if a["id"] == "A7_ITEMISATION_SUMS_TO_TOTAL")
    assert a7["pass"] is True
    assert "no itemisation" in a7["detail"]


def test_a1_through_a6_unchanged_by_this_work(call_tool):
    expected = [
        "A1_REDERIVATION_MATCHES", "A2_PAID_TOTAL_RECONCILES", "A3_REFUND_WITHIN_PAID",
        "A4_NO_NEGATIVE_DISBURSEMENT", "A5_NO_CASH_FOR_POINTS", "A6_POLICY_VERSION_RECORDED",
    ]
    for ref in GOLDEN_REFUNDS:
        assertions = call_tool(ref, new_date=SNAPSHOT_DATE)["validation"]["assertions"]
        assert [a["id"] for a in assertions][:6] == expected, ref
        for a in assertions[:6]:
            assert a["pass"] is True, (ref, a["id"])


# ---------------------------------------------------------------------------
# Validation results in conversation metadata
# ---------------------------------------------------------------------------

METADATA_KEYS = {
    "calc_a1_rederivation_matches",
    "calc_a2_paid_total_reconciles",
    "calc_a3_refund_within_paid",
    "calc_a4_no_negative_disbursement",
    "calc_a5_no_cash_for_points",
    "calc_a6_policy_version_recorded",
    "calc_a7_itemisation_sums_to_total",
}


def test_each_assertion_lands_in_metadata_on_pass(call_tool, conversation):
    call_tool("TC7K2P9M", new_date=SNAPSHOT_DATE)
    meta = conversation.metadata

    assert METADATA_KEYS <= set(meta), METADATA_KEYS - set(meta)
    for key in METADATA_KEYS:
        assert meta[key] is True, key

    assert meta["calc_validation_verdict"] == "pass"
    assert meta["calc_validation_failed_count"] == 0
    assert meta["calc_validation_failed"] is None
    assert meta["calc_group_arithmetic_integrity"] == "3/3"
    assert meta["calc_group_financial_bounds"] == "2/2"
    assert meta["calc_group_policy_fidelity"] == "2/2"


def test_metadata_records_the_failure_on_a_blocked_quote(call_tool, conversation):
    """The blocked case is the one worth filtering on in the dashboard."""
    result = call_tool("TC8H2N7D")
    assert result["status"] == "blocked"

    meta = conversation.metadata
    assert meta["calc_validation_verdict"] == "fail"
    assert meta["calc_validation_failed_count"] == 1
    assert meta["calc_validation_failed"] == "A2_PAID_TOTAL_RECONCILES"

    # The one that failed is False; the rest stay True.
    assert meta["calc_a2_paid_total_reconciles"] is False
    for key in METADATA_KEYS - {"calc_a2_paid_total_reconciles"}:
        assert meta[key] is True, key

    # And the group rollup reflects it.
    assert meta["calc_group_arithmetic_integrity"] == "2/3"


def test_metadata_never_carries_a_figure(call_tool, conversation):
    """
    Metadata is readable by AOPs through MetadataVariable, so an amount written
    here could reach the model -- which is exactly what blocking is meant to
    prevent. Pass/fail and assertion ids only.
    """
    for ref in ("TC7K2P9M", "TC8H2N7D", "TC2B6V4L"):
        call_tool(ref, new_date=SNAPSHOT_DATE)
    assert money_leak(conversation.metadata) is None
    for amount_text in ("1040", "2330", "2830", "5360", "1420"):
        assert amount_text not in json.dumps(conversation.metadata), amount_text


def test_metadata_keys_are_derived_from_sql_not_hardcoded(call_tool, conversation):
    """
    Adding an assertion in SQL must surface in metadata with no Python change.
    Every returned assertion id has a matching key, and there are no extras.
    """
    result = call_tool("TC7K2P9M")
    ids = {a["id"] for a in result["validation"]["assertions"]}
    derived = {"calc_" + i.lower() for i in ids}
    assertion_keys = {
        k for k in conversation.metadata
        if k.startswith("calc_a") and not k.startswith("calc_group")
    }
    assert assertion_keys == derived


def test_no_metadata_written_when_validation_never_ran(call_tool, conversation):
    """
    An unresolved quote is never validated, so the keys must be absent rather
    than defaulted -- "no result" and "passed" must stay distinguishable.
    """
    result = call_tool("QN5W9K1F")
    assert result["status"] == "unresolved"
    assert conversation.metadata == {}


# ---------------------------------------------------------------------------
# Part 3: flight inventory and availability
# ---------------------------------------------------------------------------

ROUTES = [("PVG", "NRT", Decimal("2400.00")), ("PVG", "LHR", Decimal("4900.00"))]


@pytest.mark.parametrize("origin,destination,base", ROUTES)
def test_inventory_satisfies_seeded_properties(psql, pg_uri, fresh_seed,
                                               origin, destination, base):
    """
    Assert the properties the demo depends on, not specific rows -- the point of
    seeding by property is that the exact prices are free to change.
    """
    row = run_psql(psql, pg_uri, f"""
        select count(*)
             || ' ' || count(*) filter (where base_fare_per_pax <= {base})
             || ' ' || count(*) filter (where base_fare_per_pax - {base} between 200 and 500)
             || ' ' || count(*) filter (where base_fare_per_pax - {base} > 1500)
             || ' ' || count(*) filter (where seats_available = 0)
             || ' ' || min(travel_date) || ' ' || max(travel_date)
        from ops.flight_inventory
        where origin = '{origin}' and destination = '{destination}' and cabin = 'economy'
    """).split()
    total, at_or_below, modest, far_above, sold_out, first_date, last_date = row

    assert int(at_or_below) >= 3, "need >=3 dates at or below the original fare"
    assert int(modest) >= 3, "need >=3 dates modestly above"
    assert int(far_above) >= 1, "need >=1 clearly bad option"
    assert int(sold_out) >= 2, "need >=2 sold-out dates"
    assert int(total) == 33

    # current_date + 3 through + 35, so the board goes stale like the bookings do.
    offsets = run_psql(psql, pg_uri, f"""
        select (min(travel_date) - current_date) || ' ' || (max(travel_date) - current_date)
        from ops.flight_inventory
        where origin = '{origin}' and destination = '{destination}'
    """).split()
    assert offsets == ["3", "35"]


def test_change_options_offers_a_no_extra_cost_date(call_options):
    result = call_options("TC7K2P9M")
    assert result["status"] == "ok"
    assert result["currency"] == "CNY"
    assert len(result["options"]) == 3
    assert any(amount(o["fare_difference"]) == 0 for o in result["options"]), result


def test_change_options_never_offers_a_sold_out_date(call_options):
    for ref in ("TC7K2P9M", "TC3F8L2W"):
        for option in call_options(ref)["options"]:
            assert option["seats_available"] > 0, (ref, option)


def test_change_options_excludes_the_current_departure_date(call_options, psql, pg_uri):
    """
    TC3F8L2W departs on the last seeded date, so a wide enough window would
    otherwise offer the customer the date they already hold.
    """
    departure = run_psql(psql, pg_uri, """
        select to_char(departure_at::date, 'YYYY-MM-DD')
        from ops.bookings where booking_ref = 'TC3F8L2W'
    """)
    result = call_options("TC3F8L2W", window_days=40, limit=50)
    dates = [o["travel_date"] for o in result["options"]]
    assert departure not in dates, f"offered the date already held: {departure}"
    # But the surrounding dates are on offer, so the exclusion is doing work.
    assert len(dates) > 5


def test_change_options_are_ordered_by_fare_difference(call_options):
    for ref in ("TC7K2P9M", "TC3F8L2W"):
        diffs = [amount(o["fare_difference"]) for o in call_options(ref, limit=20)["options"]]
        assert diffs == sorted(diffs), ref


def test_change_options_respects_the_24_hour_floor(call_options, psql, pg_uri):
    earliest = run_psql(psql, pg_uri, "select to_char(current_date + 1, 'YYYY-MM-DD')")
    for option in call_options("TC7K2P9M", limit=50)["options"]:
        assert option["travel_date"] > earliest, option


def test_hotel_has_no_date_alternatives(call_options):
    """Room-type availability per night is not modelled, so the hotel is cancel-only."""
    result = call_options("TC5J1P6H")
    assert result["status"] == "unsupported"
    assert result["reason"] == "Date alternatives are available for flights only."
    assert result["options"] == []


def test_change_options_unknown_booking(call_options):
    result = call_options("ZZ00ZZ00")
    assert result["status"] == "unresolved"
    assert result["reason_code"] == "BOOKING_NOT_FOUND"
    assert result["options"] == []


def test_route_without_inventory_returns_no_options(call_options):
    """PEK-ICN has no seeded inventory. An empty list is an honest answer."""
    result = call_options("TC4M1Q8X")
    assert result["status"] == "ok"
    assert result["options"] == []


def test_offered_fare_difference_matches_the_quoted_replacement_fare(call_options, call_tool, psql, pg_uri):
    """
    THE consistency assertion. If the agent offers "340 more" and the quote then
    prices a different fare, the demo's whole claim collapses.
    """
    base, pax = run_psql(psql, pg_uri, """
        select base_fare_per_pax || ' ' || pax_count
        from ops.bookings where booking_ref = 'TC7K2P9M'
    """).split()
    base, pax = Decimal(base), int(pax)

    options = call_options("TC7K2P9M", window_days=40, limit=8)["options"]
    assert len(options) >= 5, "need several dates to make this meaningful"

    for option in options:
        quote = call_tool("TC7K2P9M", new_date=option["travel_date"])
        change = quote["quote"]["change_option"]
        assert change["available"] is True, option

        replacement = next(li for li in change["line_items"]
                           if li["label"] == "Replacement fare")
        expected_per_pax = base + amount(option["fare_difference"])
        assert amount(replacement["amount"]) / pax == expected_per_pax, option


def test_sold_out_date_is_unavailable_not_unresolved(call_tool, psql, pg_uri):
    sold_out = run_psql(psql, pg_uri, """
        select to_char(travel_date, 'YYYY-MM-DD') from ops.flight_inventory
        where origin='PVG' and destination='NRT' and cabin='economy'
          and seats_available = 0 order by travel_date limit 1
    """)
    result = call_tool("TC7K2P9M", new_date=sold_out)

    assert result["status"] == "ok", "the booking itself priced fine"
    change = result["quote"]["change_option"]
    assert change["available"] is False
    assert change["reason"] == "No availability on the requested date."
    # No fabricated price anywhere on the change side.
    assert "line_items" not in change
    assert "net_payable_by_customer" not in change
    # And the refund path is untouched.
    assert amount(result["quote"]["refund_option"]["total"]) == Decimal("1040.00")


def test_date_outside_the_seeded_window_is_unavailable(call_tool):
    result = call_tool("TC7K2P9M", new_date="2027-06-01")
    assert result["status"] == "ok"
    change = result["quote"]["change_option"]
    assert change["available"] is False
    assert change["reason"] == "No availability on the requested date."
    assert "net_payable_by_customer" not in change


def test_change_options_is_deterministic(call_options):
    first = call_options("TC7K2P9M", window_days=40, limit=8)
    second = call_options("TC7K2P9M", window_days=40, limit=8)
    assert json.dumps(first, sort_keys=True) == json.dumps(second, sort_keys=True)


def test_change_options_fails_closed(call_options):
    result = call_options("TC7K2P9M", url="http://127.0.0.1:1")
    assert result["status"] == "error"
    assert result["options"] == []
    assert money_leak(result) is None


# ---------------------------------------------------------------------------
# Regression guard
# ---------------------------------------------------------------------------

def test_refund_totals_match_pre_change_baseline(call_tool, psql, pg_uri):
    """
    Moving the recommendation out of SQL must not move a single monetary figure.
    Compared against the snapshot captured before the change.
    """
    from conftest import REPO_ROOT

    baseline = json.loads(
        (REPO_ROOT / "tests" / "snapshots" / "pre_change_baseline.json").read_text()
    )
    for ref, info in baseline.items():
        if info["status"] != "ok":
            continue
        result = call_tool(ref, new_date=SNAPSHOT_DATE)
        if result["status"] == "blocked":
            # TC8H2N7D returns no figures; check it at the SQL level instead.
            total = run_psql(psql, pg_uri, f"""
                select ops.fn_quote_options('{ref}')->'refund_option'->>'total'
            """)
            assert Decimal(total) == Decimal(info["refund_total"]), ref
            continue
        assert amount(result["quote"]["refund_option"]["total"]) == \
            Decimal(info["refund_total"]), ref


# ---------------------------------------------------------------------------
# N6: fail closed
# ---------------------------------------------------------------------------

def test_unreachable_database_returns_error_with_no_figures(call_tool):
    result = call_tool("TC7K2P9M", url="http://127.0.0.1:1")

    assert result["status"] == "error"
    assert "quote" not in result
    assert money_leak(result) is None


def test_rejected_credentials_return_error_with_no_figures(call_tool):
    result = call_tool("TC7K2P9M", key="not-a-valid-jwt")

    assert result["status"] == "error"
    assert result["error"].startswith("401")
    assert "quote" not in result
    assert money_leak(result) is None


def test_missing_booking_ref_resolves_to_not_found(call_tool):
    """
    No guard in the tool: an empty reference reaches the database, which answers
    BOOKING_NOT_FOUND. One less branch, and SQL stays the one that decides.
    """
    for blank in ["", "   ", None]:
        result = call_tool(blank)
        assert result["status"] == "unresolved"
        assert result["reason_code"] == "BOOKING_NOT_FOUND"


def test_malformed_date_is_treated_as_no_date(call_tool):
    """
    A date the extractor mangled counts as absent, so the refund is still priced
    and the change path stays null for the agent to ask about. It is never
    guessed at, and never silently turned into a different date.
    """
    result = call_tool("TC7K2P9M", new_date="9th September")
    assert result["status"] == "ok"
    assert result["quote"]["change_option"]["available"] is None
    assert amount(result["quote"]["refund_option"]["total"]) == Decimal("1040.00")


@pytest.mark.parametrize("suffix", ["", "/", "/rest/v1", "/rest/v1/"])
def test_supabase_url_accepts_either_form(call_tool, rest_gateway, suffix):
    """
    The secret may be stored as the bare project URL or with /rest/v1 already on
    it. Both must work: appending a second /rest/v1 makes Supabase answer with
    an opaque PGRST125 that looks nothing like a configuration problem.
    """
    result = call_tool("TC7K2P9M", url=rest_gateway + suffix)
    assert result["status"] == "ok", result
    assert amount(result["quote"]["refund_option"]["total"]) == Decimal("1040.00")


def test_booking_ref_is_normalized(call_tool):
    """Extraction is probabilistic; lowercase and padding must still resolve."""
    result = call_tool("  tc7k2p9m  ")
    assert result["status"] == "ok"
    assert result["quote"]["booking"]["booking_ref"] == "TC7K2P9M"


# ---------------------------------------------------------------------------
# Schema idempotency
# ---------------------------------------------------------------------------

def test_schema_is_idempotent(psql, pg_uri, call_tool):
    """
    Apply the schema twice in one run and prove nothing changed. Applying it a
    second time is exactly what happens on demo morning.
    """
    before = run_psql(psql, pg_uri, "select count(*) from ops.bookings")

    first = apply_schema(psql, pg_uri)
    assert first.returncode == 0, first.stderr
    second = apply_schema(psql, pg_uri)
    assert second.returncode == 0, second.stderr

    after = run_psql(psql, pg_uri, "select count(*) from ops.bookings")
    assert before == after, "re-applying the schema duplicated rows"

    # The golden value survives a reseed.
    result = call_tool("TC7K2P9M")
    assert amount(result["quote"]["refund_option"]["total"]) == Decimal("1040.00")


def test_seed_has_exactly_one_deliberately_corrupt_booking(psql, pg_uri):
    """
    The schema's own smoke test, as an assertion. Any row here other than
    TC8H2N7D is a real seed error rather than a demo feature.
    """
    rows = run_psql(psql, pg_uri, """
        select booking_ref from ops.bookings
         where abs(round((base_fare_per_pax + taxes_per_pax + carrier_surcharge_per_pax)
                   * pax_count
                   + coalesce((select sum((a->>'amount')::numeric)
                                 from jsonb_array_elements(ancillaries) a), 0), 2)
                 - paid_total) > 0.01
         order by booking_ref
    """)
    assert rows.split() == ["TC8H2N7D"]


def test_demo_customer_holds_exactly_three_upcoming_bookings(psql, pg_uri):
    """The candidate list the agent reads back after verification."""
    count = run_psql(psql, pg_uri, """
        select count(*) from ops.bookings
         where contact_phone = '+8613800138000'
           and status not in ('refunded','cancelled','exchanged')
           and departure_at > now()
    """)
    assert count == "3"
