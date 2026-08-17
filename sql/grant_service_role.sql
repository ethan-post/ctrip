-- Fix for: 403 {"code":"42501","message":"permission denied for schema ops"}
-- Only needed if supabase_reservation_secret is the service_role key.
-- Using the anon key instead requires no SQL at all.
-- Safe to re-run.
grant usage on schema ops to service_role;

grant select on ops.bookings, ops.fare_rules, ops.flight_inventory to service_role;

grant execute on function
  ops.fn_quote_options(text, date, timestamptz),
  ops.fn_validate_quote(jsonb),
  ops.fn_change_options(text, int, int, timestamptz),
  ops.fn_find_bookings(text, boolean, timestamptz),
  ops.fn_issue_challenge(text),
  ops.fn_verify_identity(text, text, text),
  ops.fn_city(text),
  ops.fn_market_fare(text, text, text, date, timestamptz),
  ops.fn_resolve_rule(text, ops.brand, ops.product_line, numeric, timestamptz)
  to service_role;
