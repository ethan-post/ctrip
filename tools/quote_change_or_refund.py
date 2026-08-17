# Quote a refund against a change for one booking, itemized and validated.
#
# Variables to configure:
#   booking_ref                   Conversation
#   new_date                      Conversation (optional, YYYY-MM-DD)
#   supabase_url                  Secret
#   supabase_reservation_secret   Secret
#
# Two calls: fn_quote_options computes, fn_validate_quote re-derives and checks.
# Both live here so the agent cannot state a figure that skipped validation.
import json
import re
import urllib.error
import urllib.request


# Accept the secret as either the bare project URL or one that already ends in
# /rest/v1. Getting that wrong doubles the path and Supabase answers with an
# opaque PGRST125 "Invalid path specified in request URL".
api_base = (supabase_url or "").strip().rstrip("/")
if api_base.endswith("/rest/v1"):
    api_base = api_base[: -len("/rest/v1")]


def rpc(fn, body):
    # ops is not the public schema, so PostgREST needs the profile headers.
    # `ops` must also be exposed under the project's API settings.
    req = urllib.request.Request(
        f"{api_base}/rest/v1/rpc/{fn}",
        data=body.encode(),
        headers={
            "apikey": supabase_reservation_secret,
            "Authorization": f"Bearer {supabase_reservation_secret}",
            "Content-Type": "application/json",
            "Content-Profile": "ops",
            "Accept-Profile": "ops",
        },
        method="POST",
    )
    with urllib.request.urlopen(req, timeout=20) as r:
        return r.read().decode()


def publish_validation_metadata(validation):
    """
    Write one metadata property per assertion, plus rollups, in a single call.

    Keys come from the assertion ids the database returns, so adding an A8 in SQL
    surfaces here automatically without touching this tool.

    Values are pass/fail only -- never amounts. Metadata is readable by AOPs via
    MetadataVariable, so a figure written here could reach the model and would
    defeat the point of blocking an unvalidated quote.
    """
    assertions = validation.get("assertions") or []
    failed = [a.get("id") for a in assertions if not a.get("pass")]

    meta = {
        "calc_validation_verdict": validation.get("verdict"),
        "calc_validation_failed_count": validation.get("failed_count"),
        # Comma-joined so the dashboard can filter on a specific failure.
        "calc_validation_failed": ",".join(i for i in failed if i) or None,
    }

    for assertion in assertions:
        identifier = assertion.get("id")
        if identifier:
            meta["calc_" + identifier.lower()] = bool(assertion.get("pass"))

    # "3/3" per group, so one dashboard row reads without expanding all seven.
    for group, counts in (validation.get("groups") or {}).items():
        meta["calc_group_" + group] = f"{counts.get('passed')}/{counts.get('total')}"

    Conversation.merge_metadata(meta)


try:
    # Extraction is probabilistic: an absent optional date arrives as None, "",
    # or the literal "NONE". Anything that is not a real date counts as absent,
    # which prices the refund alone and leaves the agent to ask for a date.
    wanted = (new_date or "").strip()
    wanted = wanted if re.fullmatch(r"\d{4}-\d{2}-\d{2}", wanted) else None

    quote_raw = rpc("fn_quote_options", json.dumps({
        "p_booking_ref": (booking_ref or "").strip().upper(),
        "p_new_date": wanted,
    }))
    quote = json.loads(quote_raw)

    # The calculator declined to answer. Pass the reason through and invent
    # nothing. BOOKING_NOT_ACTIONABLE also carries a booking row with amounts
    # in it, which is deliberately not forwarded.
    if quote.get("status") == "unresolved":
        return {
            "status": "unresolved",
            "reason_code": quote.get("reason_code"),
            "message": quote.get("message"),
            "escalate": True,
            "error": None,
        }

    # Forward the database's own JSON text, not a re-serialized dict: parsing
    # turns 1040.00 into 1040.0 and the re-derivation check (A1) then fails.
    validation = json.loads(rpc("fn_validate_quote", '{"p_quote": ' + quote_raw + '}'))

    # Every assertion lands in conversation metadata, pass or fail, before the
    # tool decides what to return. The blocked case is the one worth filtering on
    # in the dashboard, so it must not be skipped.
    publish_validation_metadata(validation)

    if validation.get("verdict") != "pass":
        # No quote, no figures. A2 and A3 details embed real amounts, so scrub
        # anything money-shaped before the report reaches the agent.
        Conversation.log_error("quote_change_or_refund: validation failed", {
            "booking_ref": booking_ref,
            "failed": [a.get("id") for a in validation.get("assertions") or []
                       if not a.get("pass")],
        })
        return {
            "status": "blocked",
            "validation": json.loads(
                re.sub(r"\d[\d,]*\.\d{2}", "[redacted]", json.dumps(validation))
            ),
            "agent_instruction": validation.get("agent_instruction")
                or "BLOCKED. Do not state a figure. Escalate with this report attached.",
            "error": "validation_failed",
        }

    # status is "ok", or "partial" when part of the change path was unresolvable.
    #
    # Presenting two options needs no arithmetic: "cancelling returns X and ends
    # the trip, changing costs Y and keeps it" -- the customer decides. So there
    # is no comparison or ranking here, and nothing picks a winner.
    #
    # Every read is .get() so a shift in the SQL shape degrades to null rather
    # than raising KeyError.
    return {
        "status": quote.get("status"),
        "unresolved": quote.get("unresolved"),
        "quote": {
            "booking": quote.get("booking"),
            "policy_applied": quote.get("policy_applied"),
            "refund_option": quote.get("refund_option"),
            "change_option": quote.get("change_option"),
        },
        "validation": validation,
        "error": None,
    }

except urllib.error.HTTPError as e:
    Conversation.log_error("quote_change_or_refund: Supabase rejected the call",
                           {"status": e.code})
    return {
        "status": "error",
        "message": "Could not reach the pricing service. No amount can be quoted.",
        "error": f"{e.code} {e.read().decode()[:500]}",
    }
except Exception as e:
    Conversation.log_error("quote_change_or_refund: unexpected error", {"error": repr(e)})
    return {
        "status": "error",
        "message": "Tool failed before completing. No amount can be quoted.",
        "error": repr(e),
    }
