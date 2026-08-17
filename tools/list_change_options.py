# Offer the cheapest bookable alternative travel dates for a booking.
#
# Variables to configure:
#   booking_ref                   Conversation
#   supabase_url                  Secret
#   supabase_reservation_secret   Secret
#
# Deliberately separate from quote_change_or_refund: offering dates and pricing
# a chosen date are different turns in the conversation. "I want a different
# date" names no date, so the agent needs something to offer first.
#
# fare_difference is a price fact per passenger, computed in SQL from real
# inventory. It is not a recommendation, and it excludes the change penalty --
# that arrives from quote_change_or_refund once the customer picks a date.
import json
import urllib.error
import urllib.request

# Accept the secret as either the bare project URL or one already ending /rest/v1.
api_base = (supabase_url or "").strip().rstrip("/")
if api_base.endswith("/rest/v1"):
    api_base = api_base[: -len("/rest/v1")]

try:
    req = urllib.request.Request(
        f"{api_base}/rest/v1/rpc/fn_change_options",
        data=json.dumps({
            "p_booking_ref": (booking_ref or "").strip().upper(),
        }).encode(),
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
        result = json.loads(r.read().decode())

    status = result.get("status")

    # Flights only. Hotel date changes need room-type availability per night,
    # which is not modelled, so the hotel is cancel-only.
    if status == "unsupported":
        return {
            "status": "unsupported",
            "reason": result.get("reason"),
            "options": [],
            "error": None,
        }

    if status == "unresolved":
        return {
            "status": "unresolved",
            "reason_code": result.get("reason_code"),
            "message": result.get("message"),
            "options": [],
            "escalate": True,
            "error": None,
        }

    # An empty list is a real answer: nothing bookable in the window. The agent
    # should widen the window or offer a refund, never invent a date.
    return {
        "status": status,
        "booking_ref": result.get("booking_ref"),
        "currency": result.get("currency"),
        "options": result.get("options") or [],
        "error": None,
    }

except urllib.error.HTTPError as e:
    Conversation.log_error("list_change_options: Supabase rejected the call",
                           {"status": e.code})
    return {
        "status": "error",
        "message": "Could not reach the availability service. No dates can be offered.",
        "options": [],
        "error": f"{e.code} {e.read().decode()[:500]}",
    }
except Exception as e:
    Conversation.log_error("list_change_options: unexpected error", {"error": repr(e)})
    return {
        "status": "error",
        "message": "Tool failed before completing. No dates can be offered.",
        "options": [],
        "error": repr(e),
    }
