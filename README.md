# ctrip — change-vs-refund calculator

One Decagon tool, `quote_change_or_refund`, wrapped around the deterministic SQL
in `sql/ctrip_calc_demo_schema.sql`.

Given a booking and optionally a requested new travel date, it returns an
itemized comparison of refunding versus changing — validated, and carrying the
fare-rule version that produced every figure.

The point of the design is a single claim: **the model never produces the
number.** The tool calls a deterministic Postgres function, has the result
independently re-derived and checked, and returns the breakdown for the agent to
explain. If validation fails, the tool returns no monetary figures at all.

```
tools/quote_change_or_refund.py   the tool body — paste this into Decagon
sql/ctrip_calc_demo_schema.sql    all the arithmetic. authoritative for behavior
tests/                            38 tests against real Postgres + PostgREST
decagon_local.py                  runs a tool body the way Decagon does
scripts/start_local_stack.sh      brings up the stack
scripts/rest_gateway.py           stands in for Supabase's /rest/v1 gateway
cli.py                            rehearsal CLI
```

## The tool is a bare body, not a module

`tools/quote_change_or_refund.py` has no `def` and no `from lib import ...`.
Decagon wraps the body in `_execute_wrapper`, injects the configured variables as
locals, and supplies `Conversation` as a global. A function definition or a `lib`
import fails at execution time with
`ModuleNotFoundError: No module named 'lib.decorators'`.

Configure these in the tool editor:

| Variable | Source |
|---|---|
| `booking_ref` | Conversation |
| `new_date` | Conversation (optional) |
| `supabase_url` | Secret |
| `supabase_reservation_secret` | Secret |

`decagon_local.py` reproduces that execution model, so the CLI and the test
suite run the exact bytes you paste — not a lookalike wrapper.

## Setup

```bash
brew install postgresql@15 postgrest
source scripts/start_local_stack.sh
pytest tests/ -q
python cli.py TC7K2P9M --new-date 2026-09-09
python cli.py TC8H2N7D                        # the blocked path
python cli.py QN5W9K1F                        # the unresolved path
```

The tool has Supabase's `/rest/v1` path hardcoded, because that is production. A
bare PostgREST serves at the root, so the stack runs `scripts/rest_gateway.py` in
front of it and the tool goes unmodified. The suite runs its own copy of the same
gateway in-process, which means the `/rest/v1` path the demo depends on is
exercised rather than configured away.

## How it works

Two RPC calls, one invocation:

```sql
select ops.fn_quote_options(:booking_ref, :new_date);   -- compute
select ops.fn_validate_quote(:quote);                   -- validate that
```

Both happen inside the one tool. `fn_validate_quote` is deliberately **not**
exposed as its own tool — an optional validator is one the agent can skip, and
the whole claim is that it cannot state an unvalidated figure.

| status | meaning | figures |
|---|---|---|
| `ok` | validated quote | yes |
| `partial` | validated, but part of the change path unresolved | only what resolved |
| `blocked` | validation failed | **none.** no `quote` key |
| `unresolved` | the SQL declined to answer | none |
| `error` | exception, timeout, unreachable DB | none |

`unresolved` is a feature. It is the answer to "what does the agent do when a
figure can't be resolved at all" — `BOOKING_NOT_FOUND`,
`BOOKING_NOT_ACTIONABLE`, `NO_APPLICABLE_FARE_RULE`.

When `new_date` is absent, `change_option.available` and `recommendation` are
both `null` and the refund path is priced alone. That is not an error; the
agent's correct next move is to ask for a date. `recommendation` may also be
`close_call`, which means present both paths rather than steer.

`policy_applied`, `line_items`, `disbursement` and `recommendation_basis` pass
through unmodified. `recommendation_basis` is a sentence the agent says verbatim,
so it is never regenerated or paraphrased.

## Golden values

Refund totals depend only on seeded data and fare rules, so they are asserted
exactly:

| booking_ref | refund | why |
|---|---|---|
| `TC7K2P9M` | 1040.00 | 2400 base less 70% → 720, plus 320 taxes. Surcharge and bag excluded |
| `TC4M1Q8X` | 820.00 | Base `non_refundable` inside 24h; taxes (410 × 2 pax) still return |
| `TC9R3T5B` | 2090.00 | 1 of 2 segments flown → ratio 0.5; base, taxes and surcharge all prorated |
| `TC2B6V4L` | 5360.00 | 5200 less 15% → 4420, plus 640 + 300. `travel_credit`, 365 days |
| `TC3F8L2W` | 5785.00 | 4900 less 5% → 4655, plus 720 + 410 |
| `TC5J1P6H` | 1952.00 | Hotel free-cancellation window, no penalty, (880 + 96) × 2 |

Change totals come from `ops.fn_market_fare`, which is hash-derived, so they are
snapshotted in `tests/snapshots/`. To re-baseline after an intentional
fare-rule change, delete the snapshot and re-run.

### Ancillary gating

An ancillary is refunded only when **both** are true: the item's own `refundable`
flag in `bookings.ancillaries`, **and** the applicable band's
`ancillaries_refundable`. `TC2B6V4L` carries insurance flagged refundable under
FLEX-CN's *Inside 3 days* band, which bars ancillaries — so it is excluded. There
is a dedicated test, because a refactor could otherwise quietly start paying it.

## Blocked payloads must not leak figures

Your schema writes amounts into assertion details:

```
A2_PAID_TOTAL_RECONCILES  "Components 2330.00 vs recorded paid_total 2830.00."
A3_REFUND_WITHIN_PAID     "Refund 1420.00 vs paid 2830.00."
```

Those are the two details the agent must never read on a blocked quote, so the
tool redacts anything figure-shaped before returning the report and replaces it
with a pointer to re-run the quote. `verdict`, `failed_count`, assertion `id`s
and `pass` flags all survive, so the report is still diagnostic.

This is enforcement, not decoration — remove it and TC8H2N7D hands the agent an
exact unvalidated figure. If you want the real amounts for escalation, they need
a channel that does not reach the agent.

## Determinism and demo morning

The tool does not pass `as_of`; it lets the database stamp it, and
`fn_validate_quote` re-derives from `quote.inputs.as_of`. Both calls therefore
agree by construction, and Python never takes a timestamp. The cost is that
replaying at an arbitrary past instant is a SQL-level operation, not something
the tool exposes — `fn_quote_options` still accepts `p_as_of` directly.

Because band selection is relative to real `now()`, **re-run the seed on demo
morning.** Seeded departures are relative to seed time; `TC7K2P9M` sits at +48h
to land in the 24–72 hour band. If the seed goes stale it drops into the
inside-24h band and every golden value above changes.

```bash
psql "$CTRIP_PG_URI" -f sql/ctrip_calc_demo_schema.sql
pytest tests/ -q
```

The schema is idempotent; the suite proves it by applying it twice in one run and
asserting the row count and a golden value are unchanged. The suite also
re-applies the seed at session start, so a green suite does not by itself tell
you the *demo* database is fresh — re-run the seed regardless.

## Two things to look at before the 20th

- **No booking currently produces `close_call`.** Section 15 of the schema calls
  that the most interesting moment to demo, and the tuning pass has not been
  done. Closest is `TC3F8L2W`: 395.00 forfeited against a 309.00 threshold (5% of
  6180). Nudging it is your call — changing `base_fare_per_pax` moves the 5785.00
  golden value and must be matched by `paid_total` or A2 will correctly block it.

  Current spread at `new_date = now() + 20 days`:

  | ref | forfeited if refund | change cost | recommendation |
  |---|---|---|---|
  | TC2B6V4L | 960.00 | 150.00 | change |
  | TC3F8L2W | 395.00 | 0.00 | change |
  | TC5J1P6H | 0.00 | 506.00 | refund |
  | TC7K2P9M | 1980.00 | 600.00 | change |
  | TC9R3T5B | 2350.00 | 0.00 | change |

- **`partial` is unreachable from the current seed.** It needs a booking with a
  null `origin` or `destination` (`CHANGE_ROUTE_UNKNOWN`). The tool handles it,
  but nothing exercises it end to end.

## Wiring into Supabase

Two things must be true of the project:

1. **`ops` is an exposed schema** (API settings). The tool sends
   `Content-Profile: ops` / `Accept-Profile: ops`, which PostgREST needs to route
   to a non-`public` schema.
2. **`anon` / `authenticated` can execute the two functions.** Section 12 of the
   schema grants that, plus `select` on the two tables under RLS with read-only
   policies.

## Notes

- **JSON has no decimal type**, so `1040.00` reaches the agent as `1040.0`. Tests
  compare numerically via `Decimal`. The two-decimal rendering the agent actually
  speaks lives in `recommendation_basis`, built with `to_char` in SQL.
- **The quote is forwarded to the validator as raw JSON text**, not re-serialized
  from the parsed dict, so money never round-trips through a Python float. This
  was a real bug: re-serializing turned `1040.00` into `1040.0`, and A1 compared
  the text forms and failed on every booking.
- **`BOOKING_NOT_ACTIONABLE` carries a full booking row** including amounts. The
  tool forwards only `reason_code`, `message` and `escalate`, never that row.
- **Output size.** A full `ok` payload runs roughly 1,000–1,200 tokens against the
  2,000-token tool-output limit. If it grows, drop the passing assertions from
  the success payload first.
- **`hours_to_departure` is rendered with two decimals**, so refusal messages read
  "at 60.00 hours before departure". The tests excise duration phrases before
  scanning for leaked money, so the check stays about money rather than merely
  strict.

## Out of scope

Authentication and identity resolution (`fn_issue_challenge`, `fn_verify_identity`
and `fn_find_bookings` exist in the schema but are not wrapped by this tool),
booking lookup, the AOP itself, schema changes, and real Trip.com data. All
bookings are synthetic and contain no PII.
