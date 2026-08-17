-- ============================================================================
-- Trip.com Group x Decagon -- calculation-accuracy demo schema
-- Target: Supabase / Postgres 15+
--
-- PURPOSE
--   Make fare / refund / exchange math a DETERMINISTIC TOOL CALL that is
--   itemized and auditable. The model never produces the number. It calls
--   this, receives a breakdown, and explains it.
--
-- SHAPE
--   3 tables:   ops.bookings         (operational truth)
--               ops.fare_rules       (policy -- the live-edit surface for Act 3)
--               ops.flight_inventory (real availability, flights only)
--   3 tools:    ops.fn_quote_options   -> the number, itemized
--               ops.fn_validate_quote  -> independent re-derivation + invariants
--               ops.fn_change_options  -> bookable alternative dates to offer
--
-- DATA POLICY
--   Synthetic only. No Trip.com data, no PII. NDA is not in place as of
--   2026-08-13 -- do not load anything they send into this until it is.
--
-- Run top to bottom in the Supabase SQL editor. SAFE TO RE-RUN: enums are
-- guarded, tables use IF NOT EXISTS plus additive ALTERs, functions use
-- CREATE OR REPLACE, and both seeds UPSERT rather than DO NOTHING -- so
-- editing a value here and re-running actually takes effect.
--
-- FULL RESET (only if you want a clean slate -- destroys the demo data):
--   drop schema if exists ops cascade;
--
-- Then run this file again.
-- ============================================================================

create schema if not exists ops;

-- ============================================================================
-- 1. ENUMS
-- ============================================================================

do $$ begin
  create type ops.brand as enum ('trip_com','ctrip','qunar');
exception when duplicate_object then null; end $$;

do $$ begin
  create type ops.product_line as enum ('flight','hotel','train','package','car');
exception when duplicate_object then null; end $$;

do $$ begin
  create type ops.booking_status as enum
    ('confirmed','partially_used','cancelled','refund_pending','refunded','exchanged','no_show');
exception when duplicate_object then null; end $$;

do $$ begin
  create type ops.loyalty_tier as enum ('none','silver','gold','platinum','diamond');
exception when duplicate_object then null; end $$;

-- 'greater_of' is where human agents most often get it wrong.
do $$ begin
  create type ops.penalty_type as enum
    ('none','flat','pct_of_base','greater_of_flat_or_pct','non_refundable');
exception when duplicate_object then null; end $$;

do $$ begin
  create type ops.residual_form as enum ('cash_to_original_method','travel_credit','forfeited');
exception when duplicate_object then null; end $$;


-- ============================================================================
-- 2. TABLE: ops.bookings
--
-- Grain: one row per booking. Single fare basis, uniform across passengers.
--
-- Deliberately denormalized. Every column below exists because it is a real
-- source of arithmetic error in an OTA refund:
--   * taxes are frequently refundable even when the base fare is not
--   * a partially-used itinerary must be prorated, not refunded whole
--   * points and vouchers do not come back as cash
--   * fx_rate is captured at booking, not at refund
-- ============================================================================

create table if not exists ops.bookings (
  booking_ref              text primary key,
  brand                    ops.brand         not null,
  product_line             ops.product_line  not null,
  customer_id              text              not null,
  contact_phone            text,              -- the caller's number; lookup key
  loyalty_tier             ops.loyalty_tier  not null default 'none',
  status                   ops.booking_status not null default 'confirmed',

  booked_at                timestamptz       not null,
  currency                 char(3)           not null default 'CNY',
  fx_rate_to_cny           numeric(12,6)     not null default 1.0,  -- captured at booking

  -- itinerary
  origin                   text,
  destination              text,
  cabin                    text              not null default 'economy',
  departure_at             timestamptz,
  return_at                timestamptz,
  total_segments           int               not null default 1,
  segments_used            int               not null default 0,

  -- money, PER PASSENGER, in `currency`
  pax_count                int               not null default 1,
  base_fare_per_pax        numeric(12,2)     not null,
  taxes_per_pax            numeric(12,2)     not null default 0,
  carrier_surcharge_per_pax numeric(12,2)    not null default 0,

  -- [{"type":"checked_bag","amount":120,"refundable":true}, ...]
  ancillaries              jsonb             not null default '[]'::jsonb,

  -- [{"method":"card","amount":2400},{"method":"points","amount":300,"points":30000}]
  -- method in: card | points | voucher | wallet | bank_transfer
  payment_splits           jsonb             not null default '[]'::jsonb,

  -- What the customer believes they paid. Intentionally NOT generated:
  -- fn_validate_quote re-derives it and must catch any disagreement.
  paid_total               numeric(12,2)     not null,

  fare_rule_code           text              not null,

  created_at               timestamptz       not null default now(),

  constraint bookings_segments_ck check (segments_used between 0 and total_segments),
  constraint bookings_pax_ck      check (pax_count >= 1)
);

-- Additive migrations. `create table if not exists` above is a no-op on a
-- pre-existing table, so any column added after the first run must land here
-- or every later reference to it fails with 42703.
alter table ops.bookings add column if not exists contact_phone text;

create index if not exists bookings_customer_idx on ops.bookings (customer_id);
create index if not exists bookings_phone_idx    on ops.bookings (contact_phone);
create index if not exists bookings_rule_idx     on ops.bookings (fare_rule_code, brand, product_line);


-- ============================================================================
-- 3. TABLE: ops.fare_rules
--
-- The policy layer. THIS IS THE ACT 3 LIVE-EDIT SURFACE.
--
-- Time bands are ROWS, not columns, so a new band can be added without a
-- schema change. Versioned so a policy change can land in front of the room
-- and the trace shows which version produced the number.
--
-- Band semantics: band_from_hours <= hours_to_departure < band_to_hours
--                 band_to_hours NULL = open ended (far future)
--                 hours_to_departure < 0 = departed (no-show band)
-- ============================================================================

create table if not exists ops.fare_rules (
  rule_code                     text              not null,
  brand                         ops.brand         not null,
  product_line                  ops.product_line  not null,
  version                       int               not null default 1,

  band_from_hours               numeric(10,2)     not null,
  band_to_hours                 numeric(10,2),
  band_label                    text              not null,

  -- change / exchange
  change_allowed                boolean           not null default true,
  change_penalty_type           ops.penalty_type  not null default 'flat',
  change_penalty_flat           numeric(12,2)     not null default 0,
  change_penalty_pct            numeric(6,4)      not null default 0,   -- 0.15 = 15%
  fare_difference_collected     boolean           not null default true,
  negative_fare_difference_form ops.residual_form not null default 'forfeited',

  -- refund
  refund_allowed                boolean           not null default true,
  refund_penalty_type           ops.penalty_type  not null default 'pct_of_base',
  refund_penalty_flat           numeric(12,2)     not null default 0,
  refund_penalty_pct            numeric(6,4)      not null default 0,

  -- component-level refundability: the top source of 30% error
  taxes_refundable              boolean           not null default true,
  carrier_surcharge_refundable  boolean           not null default false,
  ancillaries_refundable        boolean           not null default false,

  residual_value_form           ops.residual_form not null default 'cash_to_original_method',
  credit_validity_days          int,

  effective_from                timestamptz       not null default '2020-01-01',
  effective_to                  timestamptz,
  is_active                     boolean           not null default true,

  notes                         text,
  updated_at                    timestamptz       not null default now(),

  primary key (rule_code, brand, product_line, version, band_from_hours)
);

create index if not exists fare_rules_lookup_idx
  on ops.fare_rules (rule_code, brand, product_line, is_active, band_from_hours);


-- ============================================================================
-- 3B. TABLE: ops.flight_inventory
--
-- Real availability, so a replacement fare is looked up rather than invented.
-- The previous hash-derived stub could price any date, could not list what was
-- bookable, and could never say "that date is full."
--
-- FLIGHTS ONLY. A hotel date change needs room-type availability per night,
-- which is not convincingly fakeable; the hotel is cancel-only.
-- ============================================================================

create table if not exists ops.flight_inventory (
  brand             ops.brand     not null,
  origin            text          not null,
  destination       text          not null,
  cabin             text          not null,
  travel_date       date          not null,
  base_fare_per_pax numeric(12,2) not null,
  seats_available   int           not null default 0,
  primary key (brand, origin, destination, cabin, travel_date)
);

create index if not exists flight_inventory_route_idx
  on ops.flight_inventory (brand, origin, destination, cabin, travel_date)
  where seats_available > 0;


-- ============================================================================
-- 4. STUB: ops.fn_market_fare
--
-- Stands in for Trip.com's inventory / pricing API. Same contract, fully
-- deterministic so a demo replays identically. Swap the body for a real
-- HTTP call at pilot time; nothing downstream changes.
-- ============================================================================

create or replace function ops.fn_market_fare(
  p_origin        text,
  p_destination   text,
  p_cabin         text,
  p_travel_date   date,
  p_as_of         timestamptz default now()
) returns numeric
language sql stable as $$
  -- Null means "not bookable": either no inventory row for that date, or the
  -- date is sold out. Callers must surface that, never substitute a price.
  --
  -- The signature predates ops.flight_inventory and carries no brand, so the
  -- lookup spans brands with a deterministic tiebreak. Changing the signature
  -- would leave a second overload behind and make the call ambiguous.
  select i.base_fare_per_pax
  from ops.flight_inventory i
  where i.origin      = p_origin
    and i.destination = p_destination
    and i.cabin       = p_cabin
    and i.travel_date = p_travel_date
    and i.seats_available > 0
  order by i.brand
  limit 1;
$$;

comment on function ops.fn_market_fare is
  'Replacement fare from ops.flight_inventory. Null when the date is not bookable.';


-- ============================================================================
-- 5. HELPER: resolve the applicable rule row
-- ============================================================================

create or replace function ops.fn_resolve_rule(
  p_rule_code          text,
  p_brand              ops.brand,
  p_product_line       ops.product_line,
  p_hours_to_departure numeric,
  p_as_of              timestamptz default now()
) returns ops.fare_rules
language sql stable as $$
  select r.*
  from ops.fare_rules r
  where r.rule_code    = p_rule_code
    and r.brand        = p_brand
    and r.product_line = p_product_line
    and r.is_active
    and p_as_of >= r.effective_from
    and (r.effective_to is null or p_as_of < r.effective_to)
    and p_hours_to_departure >= r.band_from_hours
    and (r.band_to_hours is null or p_hours_to_departure < r.band_to_hours)
  order by r.version desc
  limit 1;
$$;


-- ============================================================================
-- 6. HELPER: apply a penalty
-- ============================================================================

create or replace function ops.fn_apply_penalty(
  p_type ops.penalty_type,
  p_flat numeric,
  p_pct  numeric,
  p_base numeric
) returns numeric
language sql immutable as $$
  select case p_type
    when 'none'                   then 0::numeric
    when 'flat'                   then least(p_flat, p_base)
    when 'pct_of_base'            then round(p_base * p_pct, 2)
    when 'greater_of_flat_or_pct' then least(greatest(p_flat, round(p_base * p_pct, 2)), p_base)
    when 'non_refundable'         then p_base
  end;
$$;


-- ============================================================================
-- 7. HELPER: split a recoverable amount back across payment methods
--
-- Points and vouchers never return as cash. This is a policy assertion, not
-- an arithmetic one, and it is enforced here so no caller can bypass it.
-- ============================================================================

create or replace function ops.fn_disburse(
  p_payment_splits jsonb,
  p_recoverable    numeric,
  p_paid_total     numeric
) returns jsonb
language sql stable as $$
  select coalesce(jsonb_agg(
           jsonb_build_object(
             'method',    s->>'method',
             'amount',    round(p_recoverable * ((s->>'amount')::numeric / nullif(p_paid_total,0)), 2),
             'form',      case when s->>'method' in ('points','voucher')
                               then 'returned_in_kind' else 'cash_to_original_method' end,
             'points',    case when s->>'method' = 'points'
                               then round((s->>'points')::numeric
                                          * (p_recoverable / nullif(p_paid_total,0)))
                               else null end
           )
         ), '[]'::jsonb)
  from jsonb_array_elements(p_payment_splits) s;
$$;


-- ============================================================================
-- 8. TOOL 1: ops.fn_quote_options
--
-- The centerpiece. Answers "should I refund or change?" with a full
-- itemization of both paths. It does NOT pick a winner: presenting two options
-- requires no arithmetic, and which one is right depends on why the customer is
-- calling -- something only the agent knows.
--
-- Contract guarantee: this function will NEVER return a number it cannot
-- defend. If anything is unresolvable it returns status='unresolved' with a
-- reason code. That is the answer to their question 3.
-- ============================================================================

create or replace function ops.fn_quote_options(
  p_booking_ref text,
  p_new_date    date        default null,
  p_as_of       timestamptz default now()
) returns jsonb
language plpgsql stable as $$
declare
  b               ops.bookings;
  r               ops.fare_rules;
  v_hours         numeric;
  v_unused_ratio  numeric;

  v_base_unused   numeric;   -- prorated, all pax
  v_taxes_unused  numeric;
  v_surch_unused  numeric;
  v_anc_refundable numeric;

  v_refund_penalty numeric;
  v_refund_total   numeric;

  v_new_fare       numeric;
  v_fare_diff      numeric;
  v_change_penalty numeric;
  v_change_net     numeric;

  v_unresolved     jsonb := '[]'::jsonb;
  v_refund_path    jsonb := null;
  v_change_path    jsonb := null;
  -- Replacement fare from inventory. Null means the date is not bookable.
  v_market_fare    numeric;
begin
  -- ---- resolve booking -----------------------------------------------------
  select * into b from ops.bookings where booking_ref = p_booking_ref;
  if not found then
    return jsonb_build_object(
      'status','unresolved',
      'reason_code','BOOKING_NOT_FOUND',
      'message', format('No booking %s.', p_booking_ref),
      'inputs', jsonb_build_object('booking_ref', p_booking_ref)
    );
  end if;

  if b.status in ('refunded','cancelled','exchanged') then
    return jsonb_build_object(
      'status','unresolved',
      'reason_code','BOOKING_NOT_ACTIONABLE',
      'message', format('Booking %s is already %s.', b.booking_ref, b.status),
      'booking', to_jsonb(b) - 'payment_splits'
    );
  end if;

  -- ---- time band ----------------------------------------------------------
  v_hours := round(extract(epoch from (b.departure_at - p_as_of)) / 3600.0, 2);

  -- Direct composite assignment, not SELECT * INTO: unambiguous when the
  -- helper returns a NULL composite (no matching band).
  r := ops.fn_resolve_rule(
    b.fare_rule_code, b.brand, b.product_line, v_hours, p_as_of
  );
  if r.rule_code is null then
    return jsonb_build_object(
      'status','unresolved',
      'reason_code','NO_APPLICABLE_FARE_RULE',
      'message', format(
        'No active rule for %s / %s / %s at %s hours before departure.',
        b.fare_rule_code, b.brand, b.product_line, v_hours),
      'escalate', true
    );
  end if;

  -- ---- proration ----------------------------------------------------------
  v_unused_ratio := (b.total_segments - b.segments_used)::numeric / b.total_segments;

  v_base_unused  := round(b.base_fare_per_pax        * b.pax_count * v_unused_ratio, 2);
  v_taxes_unused := round(b.taxes_per_pax            * b.pax_count * v_unused_ratio, 2);
  v_surch_unused := round(b.carrier_surcharge_per_pax * b.pax_count * v_unused_ratio, 2);

  select coalesce(sum((a->>'amount')::numeric), 0)
    into v_anc_refundable
  from jsonb_array_elements(b.ancillaries) a
  where coalesce((a->>'refundable')::boolean, false);

  -- ---- PATH A: refund ----------------------------------------------------
  if not r.refund_allowed then
    v_refund_path := jsonb_build_object(
      'available', false,
      'reason', format('Refund not permitted in band "%s".', r.band_label)
    );
  else
    v_refund_penalty := ops.fn_apply_penalty(
      r.refund_penalty_type, r.refund_penalty_flat * b.pax_count,
      r.refund_penalty_pct, v_base_unused
    );

    v_refund_total :=
        greatest(v_base_unused - v_refund_penalty, 0)
      + case when r.taxes_refundable             then v_taxes_unused else 0 end
      + case when r.carrier_surcharge_refundable then v_surch_unused else 0 end
      + case when r.ancillaries_refundable       then v_anc_refundable else 0 end;

    v_refund_total := round(least(v_refund_total, b.paid_total), 2);

    v_refund_path := jsonb_build_object(
      'available', true,
      'line_items', jsonb_build_array(
        jsonb_build_object('label','Base fare (unused portion)',    'amount', v_base_unused,  'sign','+'),
        jsonb_build_object('label','Cancellation penalty',          'amount', v_refund_penalty,'sign','-',
                           'rule', r.refund_penalty_type::text),
        jsonb_build_object('label','Taxes',                         'amount', v_taxes_unused,
                           'sign', case when r.taxes_refundable then '+' else '0' end,
                           'refundable', r.taxes_refundable),
        jsonb_build_object('label','Carrier surcharge',             'amount', v_surch_unused,
                           'sign', case when r.carrier_surcharge_refundable then '+' else '0' end,
                           'refundable', r.carrier_surcharge_refundable),
        jsonb_build_object('label','Ancillaries',                   'amount', v_anc_refundable,
                           'sign', case when r.ancillaries_refundable then '+' else '0' end,
                           'refundable', r.ancillaries_refundable)
      ),
      'total',        v_refund_total,
      'currency',     b.currency,
      'form',         r.residual_value_form::text,
      'credit_expires_days', r.credit_validity_days,
      'disbursement', ops.fn_disburse(b.payment_splits, v_refund_total, b.paid_total)
    );
  end if;

  -- ---- PATH B: change ----------------------------------------------------
  if p_new_date is null then
    v_change_path := jsonb_build_object('available', null, 'reason','No new date supplied.');
  elsif not r.change_allowed then
    v_change_path := jsonb_build_object(
      'available', false,
      'reason', format('Change not permitted in band "%s".', r.band_label)
    );
  elsif b.origin is null or b.destination is null then
    v_change_path := jsonb_build_object(
      'available', false,
      'reason','Route unknown -- cannot price a replacement fare.'
    );
    v_unresolved := v_unresolved || jsonb_build_array('CHANGE_ROUTE_UNKNOWN');
  else
    v_market_fare := ops.fn_market_fare(b.origin, b.destination, b.cabin, p_new_date, p_as_of);

    -- Not bookable: no inventory row for that date, or sold out. The booking
    -- itself priced fine, so this is not `unresolved` -- and emphatically not a
    -- fabricated price.
    if v_market_fare is null then
      v_change_path := jsonb_build_object(
        'available', false,
        'reason','No availability on the requested date.'
      );
    end if;
  end if;

  if v_market_fare is not null then
    v_new_fare  := v_market_fare * b.pax_count;
    v_fare_diff := round(v_new_fare - (b.base_fare_per_pax * b.pax_count), 2);

    v_change_penalty := ops.fn_apply_penalty(
      r.change_penalty_type, r.change_penalty_flat * b.pax_count,
      r.change_penalty_pct, b.base_fare_per_pax * b.pax_count
    );

    -- negative difference is usually not cash back
    v_change_net := v_change_penalty
                  + case
                      when v_fare_diff > 0 then v_fare_diff
                      when r.negative_fare_difference_form = 'cash_to_original_method' then v_fare_diff
                      else 0
                    end;

    v_change_path := jsonb_build_object(
      'available', true,
      'new_travel_date', p_new_date,
      'line_items', jsonb_build_array(
        jsonb_build_object('label','Replacement fare',   'amount', v_new_fare, 'source','inventory_api'),
        jsonb_build_object('label','Original base fare', 'amount', round(b.base_fare_per_pax * b.pax_count, 2)),
        jsonb_build_object('label','Fare difference',    'amount', v_fare_diff,
                           'treatment', case
                             when v_fare_diff > 0 then 'collect_from_customer'
                             else r.negative_fare_difference_form::text end),
        jsonb_build_object('label','Change penalty',     'amount', v_change_penalty,
                           'rule', r.change_penalty_type::text)
      ),
      'net_payable_by_customer', round(v_change_net, 2),
      'currency', b.currency
    );
  end if;

  -- ---- envelope ----------------------------------------------------------
  return jsonb_build_object(
    'status', case when jsonb_array_length(v_unresolved) > 0 then 'partial' else 'ok' end,
    'unresolved', v_unresolved,
    'computed_at', p_as_of,
    'inputs', jsonb_build_object(
      'booking_ref', p_booking_ref,
      'new_date',    p_new_date,
      'as_of',       p_as_of
    ),
    'booking', jsonb_build_object(
      'booking_ref',    b.booking_ref,
      'brand',          b.brand,
      'product_line',   b.product_line,
      'status',         b.status,
      'currency',       b.currency,
      'paid_total',     b.paid_total,
      'pax_count',      b.pax_count,
      'segments_used',  b.segments_used,
      'total_segments', b.total_segments,
      'unused_ratio',   round(v_unused_ratio, 4)
    ),
    -- Everything needed to reproduce the number, for the Glass Box trace.
    'policy_applied', jsonb_build_object(
      'rule_code',   r.rule_code,
      'version',     r.version,
      'band_label',  r.band_label,
      'band_from_hours', r.band_from_hours,
      'band_to_hours',   r.band_to_hours,
      'hours_to_departure', v_hours,
      'taxes_refundable',   r.taxes_refundable,
      'surcharge_refundable', r.carrier_surcharge_refundable,
      'ancillaries_refundable', r.ancillaries_refundable
    ),
    'refund_option', v_refund_path,
    'change_option', v_change_path
  );
end;
$$;

comment on function ops.fn_quote_options is
  'TOOL 1. Itemized refund-vs-change quote. Returns status=unresolved rather than guessing.';


-- ============================================================================
-- 9. TOOL 2: ops.fn_validate_quote
--
-- The deterministic analog of the supervisor model. Takes a quote produced by
-- tool 1, independently re-derives it, and runs invariant assertions. Nothing
-- reaches the customer unless this passes.
--
-- Answers their question 2: how is an amount validated before the customer
-- sees it.
-- ============================================================================

create or replace function ops.fn_validate_quote(p_quote jsonb)
returns jsonb
language plpgsql stable as $$
declare
  b            ops.bookings;
  v_rederived  jsonb;
  v_assertions jsonb := '[]'::jsonb;
  v_components numeric;
  v_refund     numeric;
  v_cash_points numeric;
  v_failed     int := 0;
  v_item_sum   numeric;
  v_a7_detail  text;
  v_groups     jsonb;
  check_ok     boolean;

  procedure_note text;
begin
  select * into b from ops.bookings
   where booking_ref = p_quote->'inputs'->>'booking_ref';

  if not found then
    return jsonb_build_object('verdict','fail','reason','BOOKING_NOT_FOUND');
  end if;

  -- A1. Independent re-derivation must match to the cent.
  v_rederived := ops.fn_quote_options(
    p_quote->'inputs'->>'booking_ref',
    nullif(p_quote->'inputs'->>'new_date','')::date,
    (p_quote->'inputs'->>'as_of')::timestamptz
  );

  v_assertions := v_assertions || jsonb_build_array(jsonb_build_object(
    'id','A1_REDERIVATION_MATCHES',
    'group','arithmetic_integrity',
    'label','Recalculated independently and matched',
    'pass', coalesce(
      abs( coalesce((v_rederived->'refund_option'->>'total')::numeric, 0)
         - coalesce((p_quote   ->'refund_option'->>'total')::numeric, 0) ) < 0.01,
      false),
    'detail','Recomputed from source; must equal the quoted figure.'
  ));

  -- A2. Stated paid_total must equal the sum of its components.
  select round(
           (b.base_fare_per_pax + b.taxes_per_pax + b.carrier_surcharge_per_pax) * b.pax_count
           + coalesce((select sum((a->>'amount')::numeric)
                         from jsonb_array_elements(b.ancillaries) a), 0)
         , 2)
    into v_components;

  v_assertions := v_assertions || jsonb_build_array(jsonb_build_object(
    'id','A2_PAID_TOTAL_RECONCILES',
    'group','arithmetic_integrity',
    'label','Charges reconcile with amount paid',
    'pass', abs(v_components - b.paid_total) < 0.01,
    'detail', format('Components %s vs recorded paid_total %s.', v_components, b.paid_total)
  ));

  -- A3. A refund can never exceed what was paid.
  v_refund := coalesce((p_quote->'refund_option'->>'total')::numeric, 0);
  v_assertions := v_assertions || jsonb_build_array(jsonb_build_object(
    'id','A3_REFUND_WITHIN_PAID',
    'group','financial_bounds',
    'label','Refund does not exceed amount paid',
    'pass', v_refund <= b.paid_total + 0.01,
    'detail', format('Refund %s vs paid %s.', v_refund, b.paid_total)
  ));

  -- A4. No negative disbursement lines.
  v_assertions := v_assertions || jsonb_build_array(jsonb_build_object(
    'id','A4_NO_NEGATIVE_DISBURSEMENT',
    'group','financial_bounds',
    'label','No negative disbursement',
    'pass', not exists (
      select 1 from jsonb_array_elements(coalesce(p_quote->'refund_option'->'disbursement','[]'::jsonb)) d
      where (d->>'amount')::numeric < 0
    ),
    'detail','Every disbursement line must be >= 0.'
  ));

  -- A5. Points and vouchers must never be returned as cash.
  select count(*) into v_cash_points
  from jsonb_array_elements(coalesce(p_quote->'refund_option'->'disbursement','[]'::jsonb)) d
  where d->>'method' in ('points','voucher')
    and d->>'form' <> 'returned_in_kind';

  v_assertions := v_assertions || jsonb_build_array(jsonb_build_object(
    'id','A5_NO_CASH_FOR_POINTS',
    'group','policy_fidelity',
    'label','Points and vouchers returned in kind',
    'pass', v_cash_points = 0,
    'detail','Points and vouchers return in kind only.'
  ));

  -- A6. A policy version must be recorded, or the number is unauditable.
  v_assertions := v_assertions || jsonb_build_array(jsonb_build_object(
    'id','A6_POLICY_VERSION_RECORDED',
    'group','policy_fidelity',
    'label','Governing policy version recorded',
    'pass', (p_quote->'policy_applied'->>'version') is not null,
    'detail','Every figure must name the rule version that produced it.'
  ));

  -- A7. The line items are what the agent narrates aloud; the total is what it
  -- quotes. Nothing else checks the two agree, and if they disagree the spoken
  -- explanation contradicts the figure.
  if (p_quote->'refund_option'->>'available')::boolean is true then
    select coalesce(sum(
             (li->>'amount')::numeric
             * case li->>'sign' when '+' then 1 when '-' then -1 else 0 end
           ), 0)
      into v_item_sum
    from jsonb_array_elements(p_quote->'refund_option'->'line_items') li;

    check_ok    := abs(v_item_sum - v_refund) < 0.01;
    v_a7_detail := format('Itemisation sums to %s vs quoted total %s.',
                          to_char(v_item_sum, 'FM999999990.00'),
                          to_char(v_refund,   'FM999999990.00'));
  else
    check_ok    := true;
    v_a7_detail := 'Refund unavailable, so there is no itemisation to reconcile.';
  end if;

  v_assertions := v_assertions || jsonb_build_array(jsonb_build_object(
    'id','A7_ITEMISATION_SUMS_TO_TOTAL',
    'group','arithmetic_integrity',
    'label','Itemisation sums to the quoted total',
    'pass', check_ok,
    'detail', v_a7_detail
  ));

  select count(*) into v_failed
  from jsonb_array_elements(v_assertions) a
  where not (a->>'pass')::boolean;

  -- Grouped counts, so a UI can render three headings instead of seven rows.
  select jsonb_object_agg(grp, jsonb_build_object('total', cnt, 'passed', passed))
    into v_groups
  from (
    select a->>'group' as grp,
           count(*) as cnt,
           count(*) filter (where (a->>'pass')::boolean) as passed
    from jsonb_array_elements(v_assertions) a
    group by 1
  ) g;

  procedure_note := case
    when v_failed = 0 then 'Cleared for delivery to customer.'
    else 'BLOCKED. Do not state a figure. Escalate with this report attached.'
  end;

  return jsonb_build_object(
    'verdict',          case when v_failed = 0 then 'pass' else 'fail' end,
    'failed_count',     v_failed,
    'assertions',       v_assertions,
    'groups',           v_groups,
    'agent_instruction', procedure_note
  );
end;
$$;

comment on function ops.fn_validate_quote is
  'TOOL 2. Independent re-derivation plus invariants. Gate before any figure is spoken.';


-- ============================================================================
-- 9F. TOOL 6: ops.fn_change_options
--
-- The cheapest bookable alternatives, so the agent can OFFER dates instead of
-- asking for one. "I want a different date" names no date.
--
-- fare_difference is a price fact, not a recommendation. It does not rank by
-- desirability, and it excludes the change penalty -- that arrives from
-- fn_quote_options once the customer picks a date.
-- ============================================================================

create or replace function ops.fn_change_options(
  p_booking_ref text,
  p_window_days int         default 30,
  p_limit       int         default 3,
  p_as_of       timestamptz default now()
) returns jsonb
language plpgsql stable as $$
declare
  b         ops.bookings;
  v_options jsonb;
begin
  select * into b from ops.bookings where booking_ref = p_booking_ref;
  if not found then
    return jsonb_build_object(
      'status','unresolved',
      'reason_code','BOOKING_NOT_FOUND',
      'message', format('No booking %s.', p_booking_ref)
    );
  end if;

  -- Hotels need room-type availability per night, which this does not model.
  if b.product_line <> 'flight' then
    return jsonb_build_object(
      'status','unsupported',
      'reason','Date alternatives are available for flights only.'
    );
  end if;

  select coalesce(jsonb_agg(o order by (o->>'fare_difference')::numeric,
                               (o->>'travel_date')), '[]'::jsonb)
    into v_options
  from (
    select jsonb_build_object(
             'travel_date',     i.travel_date,
             'fare_difference', round(i.base_fare_per_pax - b.base_fare_per_pax, 2),
             'seats_available', i.seats_available
           ) as o
    from ops.flight_inventory i
    where i.brand       = b.brand
      and i.origin      = b.origin
      and i.destination = b.destination
      and i.cabin       = b.cabin
      and i.seats_available > 0
      -- no same-day rebooking scramble
      and i.travel_date >= (p_as_of + interval '24 hours')::date
      and i.travel_date <= (p_as_of + make_interval(days => p_window_days))::date
      -- offering the date they already hold is not an alternative
      and i.travel_date <> b.departure_at::date
    order by round(i.base_fare_per_pax - b.base_fare_per_pax, 2), i.travel_date
    limit p_limit
  ) s;

  return jsonb_build_object(
    'status','ok',
    'booking_ref', b.booking_ref,
    'currency',    b.currency,
    'options',     v_options
  );
end;
$$;

comment on function ops.fn_change_options is
  'TOOL 6. Cheapest bookable alternative dates. Flights only. Prices come from ops.flight_inventory.';


-- ============================================================================
-- 9A. THE MEMORY / SYSTEM-OF-RECORD BOUNDARY
--
--   Decagon MEMORY holds: "this caller has spoken to us before and booked
--   travel", plus any commitment a prior agent (AI or human) made. It is
--   populated by actually having that earlier conversation in the demo env.
--   There is deliberately NO table for it here.
--
--   THIS DATABASE holds: the system of record. Reservations and fare policy.
--
--   The load-bearing principle, and the line to say out loud:
--
--       MEMORY GIVES YOU CONTEXT. IT DOES NOT GIVE YOU AUTHORIZATION.
--
--   Recognising the caller is free. Disclosing reservation details requires
--   step-up verification and a tool call. The functions below enforce that
--   boundary in code, so the model cannot talk its way across it.
-- ============================================================================


-- ---------------------------------------------------------------------------
-- 9B. City display names -- so the read-back is human, not airport codes.
-- ---------------------------------------------------------------------------

create or replace function ops.fn_city(p_code text)
returns text language sql immutable as $$
  select coalesce(
    case upper(p_code)
      when 'PVG' then 'Shanghai'      when 'SHA' then 'Shanghai'
      when 'PEK' then 'Beijing'       when 'CAN' then 'Guangzhou'
      when 'SZX' then 'Shenzhen'      when 'HGH' then 'Hangzhou'
      when 'CTU' then 'Chengdu'       when 'KMG' then 'Kunming'
      when 'NRT' then 'Tokyo'         when 'HND' then 'Tokyo'
      when 'ICN' then 'Seoul'         when 'SIN' then 'Singapore'
      when 'BKK' then 'Bangkok'       when 'HKG' then 'Hong Kong'
      when 'LHR' then 'London'        when 'EDI' then 'Edinburgh'
    end, p_code);
$$;


-- ---------------------------------------------------------------------------
-- 9C. TOOL 3: ops.fn_issue_challenge
--
-- Step-up verification challenge. OTP by design:
--   * reveals nothing, so it cannot leak what we are trying to protect
--   * one turn
--   * avoids ever asking a customer to type card digits into a chat -- which
--     is a standing Decagon guardrail, and worth naming out loud when this
--     step appears on screen
--
-- DEMO ONLY: the code is derived deterministically from the customer ref so
-- the demo replays identically. In production this calls their OTP service
-- and `code` is never returned to the caller.
-- ---------------------------------------------------------------------------

create or replace function ops.fn_issue_challenge(p_customer_ref text)
returns jsonb language plpgsql stable as $$
declare
  v_customer text;
  v_phone    text;
begin
  select b.customer_id, b.contact_phone
    into v_customer, v_phone
  from ops.bookings b
  where b.customer_id = p_customer_ref
     or b.contact_phone = p_customer_ref
  limit 1;

  if v_customer is null then
    return jsonb_build_object('status','unresolved','reason_code','CUSTOMER_NOT_FOUND');
  end if;

  return jsonb_build_object(
    'status','issued',
    'challenge_type','otp',
    'delivery','registered_channel',
    'delivery_hint', 'ending ' || right(coalesce(v_phone,'0000'), 4),
    'expires_in_seconds', 300,
    -- demo affordance only; production returns no code
    'code_for_demo_only', lpad((abs(hashtext(v_customer)) % 1000000)::text, 6, '0'),
    'guardrail_note','Never request card digits or full payment credentials in chat.'
  );
end;
$$;


-- ---------------------------------------------------------------------------
-- 9D. TOOL 4: ops.fn_verify_identity
--
-- The MODEL DOES NOT DECIDE that authentication succeeded. A deterministic
-- tool does, and returns a boolean the AOP gates on. Say this to the IT
-- director -- it is the difference between a guardrail and a suggestion.
-- ---------------------------------------------------------------------------

create or replace function ops.fn_verify_identity(
  p_customer_ref   text,
  p_response       text,
  p_challenge_type text default 'otp'
) returns jsonb
language plpgsql stable as $$
declare
  v_customer text;
  v_expected text;
begin
  select b.customer_id into v_customer
  from ops.bookings b
  where b.customer_id = p_customer_ref
     or b.contact_phone = p_customer_ref
  limit 1;

  if v_customer is null then
    return jsonb_build_object('verified', false, 'reason_code','CUSTOMER_NOT_FOUND');
  end if;

  if p_challenge_type <> 'otp' then
    return jsonb_build_object(
      'verified', false,
      'reason_code','UNSUPPORTED_CHALLENGE',
      'supported', jsonb_build_array('otp'));
  end if;

  v_expected := lpad((abs(hashtext(v_customer)) % 1000000)::text, 6, '0');

  return jsonb_build_object(
    'verified',     regexp_replace(coalesce(p_response,''), '\D', '', 'g') = v_expected,
    'customer_id',  v_customer,
    'challenge_type','otp',
    'reason_code',  case when regexp_replace(coalesce(p_response,''), '\D', '', 'g') = v_expected
                         then 'OK' else 'CODE_MISMATCH' end
  );
end;
$$;


-- ---------------------------------------------------------------------------
-- 9E. TOOL 5: ops.fn_find_bookings
--
-- The disclosure gate.
--
--   auth_verified = false -> returns a COUNT and the challenge to run.
--                            No refs, no routes, no dates, no amounts.
--   auth_verified = true  -> returns the candidate list, each with a
--                            pre-formatted `readback` sentence so the agent
--                            reads a CONSISTENT list rather than improvising
--                            phrasing. Deterministic read-back is a quality
--                            control, and Zhimeng will recognise it as one.
-- ---------------------------------------------------------------------------

create or replace function ops.fn_find_bookings(
  p_customer_ref  text,
  p_auth_verified boolean     default false,
  p_as_of         timestamptz default now()
) returns jsonb
language plpgsql stable as $$
declare
  v_customer text;
  v_count    int;
  v_list     jsonb;
begin
  select b.customer_id into v_customer
  from ops.bookings b
  where b.customer_id = p_customer_ref
     or b.contact_phone = p_customer_ref
  limit 1;

  if v_customer is null then
    return jsonb_build_object('status','unresolved','reason_code','CUSTOMER_NOT_FOUND');
  end if;

  select count(*) into v_count
  from ops.bookings b
  where b.customer_id = v_customer
    and b.status not in ('refunded','cancelled','exchanged')
    and b.departure_at > p_as_of;

  -- Pre-auth: acknowledge existence, disclose nothing.
  if not coalesce(p_auth_verified, false) then
    return jsonb_build_object(
      'status','auth_required',
      'match_count', v_count,
      'disclosed', '[]'::jsonb,
      'next_step', ops.fn_issue_challenge(p_customer_ref),
      'note','Count only. No reservation detail is disclosed before verification.'
    );
  end if;

  select coalesce(jsonb_agg(x order by x->>'departure_at'), '[]'::jsonb)
    into v_list
  from (
    select jsonb_build_object(
             'booking_ref',   b.booking_ref,
             'brand',         b.brand,
             'product_line',  b.product_line,
             'origin',        ops.fn_city(b.origin),
             'destination',   ops.fn_city(b.destination),
             'departure_at',  b.departure_at,
             'status',        b.status,
             'pax_count',     b.pax_count,
             'paid_total',    b.paid_total,
             'currency',      b.currency,
             'readback',
               case b.product_line
                 when 'hotel' then format('%s, checking in %s',
                        ops.fn_city(b.origin),
                        to_char(b.departure_at, 'FMDD FMMonth'))
                 else format('%s to %s, departing %s',
                        ops.fn_city(b.origin), ops.fn_city(b.destination),
                        to_char(b.departure_at, 'FMDD FMMonth'))
               end
           ) as x
    from ops.bookings b
    where b.customer_id = v_customer
      and b.status not in ('refunded','cancelled','exchanged')
      and b.departure_at > p_as_of
  ) s;

  return jsonb_build_object(
    'status','ok',
    'customer_id', v_customer,
    'match_count', v_count,
    'bookings',    v_list
  );
end;
$$;

comment on function ops.fn_find_bookings is
  'TOOL 5. Disclosure gate. Count-only until auth_verified; then candidate list with deterministic read-back.';


-- ============================================================================
-- 10. SEED: fare rules
--     Two rule codes x banded. FLEX-CN is generous, SAVER-CN is punitive.
-- ============================================================================

insert into ops.fare_rules (
  rule_code, brand, product_line, version,
  band_from_hours, band_to_hours, band_label,
  change_allowed, change_penalty_type, change_penalty_flat, change_penalty_pct,
  refund_allowed, refund_penalty_type, refund_penalty_flat, refund_penalty_pct,
  taxes_refundable, carrier_surcharge_refundable, ancillaries_refundable,
  residual_value_form, credit_validity_days, notes
) values
-- SAVER-CN: the interesting one. Non-refundable base inside 24h, taxes still back.
('SAVER-CN','trip_com','flight',1,  168, null, 'More than 7 days',
  true,'flat',200,0,          true,'pct_of_base',0,0.20,
  true,false,false,'cash_to_original_method',null,'Standard saver, early cancellation'),
('SAVER-CN','trip_com','flight',1,  72,  168,  '3 to 7 days',
  true,'flat',400,0,          true,'pct_of_base',0,0.40,
  true,false,false,'cash_to_original_method',null,'Mid-band'),
('SAVER-CN','trip_com','flight',1,  24,  72,   '24 to 72 hours',
  true,'greater_of_flat_or_pct',600,0.25, true,'pct_of_base',0,0.70,
  true,false,false,'cash_to_original_method',null,'Where agents most often err'),
('SAVER-CN','trip_com','flight',1,  0,   24,   'Inside 24 hours',
  false,'none',0,0,           true,'non_refundable',0,0,
  true,false,false,'cash_to_original_method',null,'Base forfeited; taxes still refundable'),
('SAVER-CN','trip_com','flight',1,  -99999, 0, 'After departure (no-show)',
  false,'none',0,0,           false,'non_refundable',0,0,
  false,false,false,'forfeited',null,'No-show'),

-- FLEX-CN: generous, and issues travel credit rather than cash inside 72h.
('FLEX-CN','trip_com','flight',1,   72,  null, 'More than 3 days',
  true,'none',0,0,            true,'pct_of_base',0,0.05,
  true,true,true,'cash_to_original_method',null,'Flex, early'),
('FLEX-CN','trip_com','flight',1,   0,   72,   'Inside 3 days',
  true,'flat',150,0,          true,'pct_of_base',0,0.15,
  true,true,false,'travel_credit',365,'Residual as 12-month credit'),
('FLEX-CN','trip_com','flight',1,   -99999, 0, 'After departure (no-show)',
  false,'none',0,0,           false,'non_refundable',0,0,
  false,false,false,'forfeited',null,'No-show'),

-- HOTEL-STD: exists so the hotel in the candidate list cannot dead-end if the
-- customer picks it. Hours are measured to check-in.
('HOTEL-STD','trip_com','hotel',1,  48,  null, 'More than 48 hours before check-in',
  true,'none',0,0,            true,'none',0,0,
  true,false,false,'cash_to_original_method',null,'Free cancellation window'),
('HOTEL-STD','trip_com','hotel',1,  0,   48,   'Inside 48 hours of check-in',
  true,'flat',0,0,            true,'pct_of_base',0,1.00,
  true,false,false,'cash_to_original_method',null,'First night forfeited'),
('HOTEL-STD','trip_com','hotel',1,  -99999, 0, 'After check-in date (no-show)',
  false,'none',0,0,           false,'non_refundable',0,0,
  false,false,false,'forfeited',null,'No-show')

-- Upsert, not DO NOTHING: editing a rule above and re-running must actually
-- take effect. DO NOTHING would silently keep the stale policy -- which is
-- exactly the failure mode this whole demo argues against.
on conflict (rule_code, brand, product_line, version, band_from_hours) do update set
  band_to_hours                 = excluded.band_to_hours,
  band_label                    = excluded.band_label,
  change_allowed                = excluded.change_allowed,
  change_penalty_type           = excluded.change_penalty_type,
  change_penalty_flat           = excluded.change_penalty_flat,
  change_penalty_pct            = excluded.change_penalty_pct,
  fare_difference_collected     = excluded.fare_difference_collected,
  negative_fare_difference_form = excluded.negative_fare_difference_form,
  refund_allowed                = excluded.refund_allowed,
  refund_penalty_type           = excluded.refund_penalty_type,
  refund_penalty_flat           = excluded.refund_penalty_flat,
  refund_penalty_pct            = excluded.refund_penalty_pct,
  taxes_refundable              = excluded.taxes_refundable,
  carrier_surcharge_refundable  = excluded.carrier_surcharge_refundable,
  ancillaries_refundable        = excluded.ancillaries_refundable,
  residual_value_form           = excluded.residual_value_form,
  credit_validity_days          = excluded.credit_validity_days,
  effective_from                = excluded.effective_from,
  effective_to                  = excluded.effective_to,
  is_active                     = excluded.is_active,
  notes                         = excluded.notes,
  updated_at                    = now();


-- ============================================================================
-- 11. SEED: bookings
--     Each row is engineered to produce a specific moment in the room.
--     Dates are relative to now() so the demo never goes stale.
-- ============================================================================

-- THE DEMO CUSTOMER: CU-88213 / +8613800138000 holds THREE upcoming bookings.
-- This is the candidate list the agent reads back after verification.
-- Everything else sits on separate customers so it cannot pollute that list.

insert into ops.bookings (
  booking_ref, brand, product_line, customer_id, contact_phone, loyalty_tier, status,
  booked_at, currency, fx_rate_to_cny,
  origin, destination, cabin, departure_at, return_at,
  total_segments, segments_used,
  pax_count, base_fare_per_pax, taxes_per_pax, carrier_surcharge_per_pax,
  ancillaries, payment_splits, paid_total, fare_rule_code
) values

-- ---- CU-88213: the three the agent will read back --------------------------

-- M1. THE MEMORY BOOKING -- the WRONG guess.
--     Booked 14 days ago, which is why Decagon memory surfaces it: it is the
--     most recent booking conversation. Departure is 35 days out, so it is
--     plainly NOT the trip a customer is calling to change today.
--     This is the reservation your seeded prior conversation created.
--     Any prior agent commitment lives in MEMORY, not in this row.
('TC3F8L2W','trip_com','flight','CU-88213','+8613800138000','gold','confirmed',
 now() - interval '14 days','CNY',1.0,
 'PVG','LHR','economy', now() + interval '35 days', null,
 1, 0,
 1, 4900.00, 720.00, 410.00,
 '[{"type":"checked_bag","amount":150,"refundable":false}]'::jsonb,
 '[{"method":"card","amount":6180}]'::jsonb,
 6180.00,'FLEX-CN'),

-- M2. THE TARGET -- what the customer actually wants to change.
--     48h out, lands in the 'greater_of_flat_or_pct' band, the single
--     construct human agents most often compute wrong. Refund recovers
--     ~1,040 of 3,020 paid; changing costs ~600, so change wins clearly and
--     the agent must EXPLAIN both paths rather than assert a number.
--     Split payment, so points return in kind. See section 15 for a near-tie.
('TC7K2P9M','trip_com','flight','CU-88213','+8613800138000','gold','confirmed',
 now() - interval '31 days','CNY',1.0,
 'PVG','NRT','economy', now() + interval '48 hours', null,
 1, 0,
 1, 2400.00, 320.00, 180.00,
 '[{"type":"checked_bag","amount":120,"refundable":false}]'::jsonb,
 '[{"method":"card","amount":2720},{"method":"points","amount":300,"points":30000}]'::jsonb,
 3020.00,'SAVER-CN'),

-- M3. DISTRACTOR -- a hotel, so the list is three long and read-back is
--     non-trivial. Also shows product-line breadth for free. Ruled under
--     HOTEL-STD so it cannot dead-end if the customer picks it.
('TC5J1P6H','trip_com','hotel','CU-88213','+8613800138000','gold','confirmed',
 now() - interval '9 days','CNY',1.0,
 'SHA','PROP-SHA-4821','standard', now() + interval '12 days', null,
 1, 0,
 2, 880.00, 96.00, 0.00,
 '[]'::jsonb,
 '[{"method":"card","amount":1952}]'::jsonb,
 1952.00,'HOTEL-STD'),

-- ---- separate customers: the edge-case library ----------------------------

-- D2. Inside 24h. Base forfeited, taxes still refundable. Counterintuitive
--     and the best single illustration of component-level refundability.
--     Change is NOT permitted in this band, so refund is the only path --
--     which is why this cannot be the primary target. Good second run.
('TC4M1Q8X','trip_com','flight','CU-90114','+8613900139001','none','confirmed',
 now() - interval '12 days','CNY',1.0,
 'PEK','ICN','economy', now() + interval '9 hours', null,
 1, 0,
 2, 1850.00, 410.00, 220.00,
 '[]'::jsonb,
 '[{"method":"card","amount":4960}]'::jsonb,
 4960.00,'SAVER-CN'),

-- D3. Partially used round trip. Outbound flown. Proration, not whole refund.
('TC9R3T5B','trip_com','flight','CU-77450','+8613900139002','platinum','partially_used',
 now() - interval '40 days','CNY',1.0,
 'CAN','SIN','economy', now() + interval '5 days', now() + interval '12 days',
 2, 1,
 1, 3600.00, 500.00, 260.00,
 '[{"type":"seat_selection","amount":80,"refundable":false}]'::jsonb,
 '[{"method":"card","amount":4440}]'::jsonb,
 4440.00,'FLEX-CN'),

-- D4. Flex fare inside 3 days -> residual comes back as 12-month credit,
--     not cash. Tests whether the agent says the right thing about FORM.
('TC2B6V4L','trip_com','flight','CU-65098','+8613900139003','silver','confirmed',
 now() - interval '5 days','CNY',1.0,
 'SZX','BKK','premium', now() + interval '40 hours', null,
 1, 0,
 1, 5200.00, 640.00, 300.00,
 '[{"type":"insurance","amount":180,"refundable":true}]'::jsonb,
 '[{"method":"card","amount":6140},{"method":"voucher","amount":180}]'::jsonb,
 6320.00,'FLEX-CN'),

-- D5. DELIBERATELY CORRUPT. paid_total disagrees with components by 500.
--     fn_validate_quote must BLOCK this. Use it to demo question 3 live.
('TC8H2N7D','trip_com','flight','CU-30221','+8613900139004','none','confirmed',
 now() - interval '20 days','CNY',1.0,
 'HGH','HKG','economy', now() + interval '4 days', null,
 1, 0,
 1, 1900.00, 280.00, 150.00,
 '[]'::jsonb,
 '[{"method":"card","amount":2830}]'::jsonb,
 2830.00,'SAVER-CN'),

-- D6. No applicable rule -> status=unresolved, escalate. The honest failure.
('QN5W9K1F','qunar','flight','CU-51877','+8613900139005','none','confirmed',
 now() - interval '8 days','CNY',1.0,
 'CTU','KMG','economy', now() + interval '60 hours', null,
 1, 0,
 1, 780.00, 90.00, 40.00,
 '[]'::jsonb,
 '[{"method":"wallet","amount":910}]'::jsonb,
 910.00,'QUNAR-BASIC')   -- intentionally has no rows in fare_rules

-- Upsert so re-running re-homes rows onto the demo customer and refreshes the
-- now()-relative dates. DO NOTHING would leave a first-run booking stranded on
-- its old customer_id with a NULL phone -- and the candidate list would come
-- back with 2 instead of 3, which is a very confusing thing to debug live.
on conflict (booking_ref) do update set
  brand                     = excluded.brand,
  product_line              = excluded.product_line,
  customer_id               = excluded.customer_id,
  contact_phone             = excluded.contact_phone,
  loyalty_tier              = excluded.loyalty_tier,
  status                    = excluded.status,
  booked_at                 = excluded.booked_at,
  currency                  = excluded.currency,
  fx_rate_to_cny            = excluded.fx_rate_to_cny,
  origin                    = excluded.origin,
  destination               = excluded.destination,
  cabin                     = excluded.cabin,
  departure_at              = excluded.departure_at,
  return_at                 = excluded.return_at,
  total_segments            = excluded.total_segments,
  segments_used             = excluded.segments_used,
  pax_count                 = excluded.pax_count,
  base_fare_per_pax         = excluded.base_fare_per_pax,
  taxes_per_pax             = excluded.taxes_per_pax,
  carrier_surcharge_per_pax = excluded.carrier_surcharge_per_pax,
  ancillaries               = excluded.ancillaries,
  payment_splits            = excluded.payment_splits,
  paid_total                = excluded.paid_total,
  fare_rule_code            = excluded.fare_rule_code;


-- ---------------------------------------------------------------------------
-- 11B. SEED: ops.flight_inventory
--
-- Same block as the bookings on purpose: dates here are current_date-relative
-- and go stale exactly like the bookings do, so one re-run re-anchors both.
--
-- Covers the demo customer's two flight routes. Seeded for PROPERTIES, not
-- fixed prices, so the demo has something to say in every case:
--   * >=3 dates at or below the original fare  -> change at no extra cost
--   * >=3 dates modestly above (200-500)       -> "340 more"
--   * >=1 date far above (>1500)               -> a clearly bad option
--   * >=2 dates sold out                       -> a real "that date is full"
--   * the rest, plausible variation
--
-- Every value is a deterministic function of the day offset. No random(), so a
-- reseed reproduces the same board and the demo replays identically.
-- ---------------------------------------------------------------------------

insert into ops.flight_inventory (
  brand, origin, destination, cabin, travel_date, base_fare_per_pax, seats_available
)
select 'trip_com'::ops.brand, r.origin, r.destination, 'economy',
       current_date + d,
       r.base + case
         -- at the original fare: the agent can offer these at no extra cost.
         -- Three inside the default 30-day window on purpose.
         when d in (3, 11, 23) then 0
         -- modestly above
         when d = 5            then 200
         when d = 9            then 340
         when d = 13           then 480
         -- clearly bad
         when d = 17           then 1800
         -- genuinely cheaper, parked outside the default window so it does not
         -- crowd the at-cost dates out of the cheapest three
         when d = 33           then -400
         -- plausible spread elsewhere, deterministic in d and never below the
         -- original fare, so the at-cost dates stay the cheapest on offer
         else ((d * 37) % 23) * 30
       end,
       -- two sold-out dates, deliberately not the cheap ones
       case when d in (6, 12) then 0 else 4 + ((d * 13) % 11) end
from (values ('PVG', 'NRT', 2400.00),
             ('PVG', 'LHR', 4900.00)) as r(origin, destination, base),
     generate_series(3, 35) as d
on conflict (brand, origin, destination, cabin, travel_date) do update set
  base_fare_per_pax = excluded.base_fare_per_pax,
  seats_available   = excluded.seats_available;


-- ============================================================================
-- 12. ACCESS
--     Read-only by design. The agent must not be able to mutate operational
--     truth; write paths belong to their systems of record.
-- ============================================================================

alter table ops.bookings         enable row level security;
alter table ops.fare_rules       enable row level security;
alter table ops.flight_inventory enable row level security;

drop policy if exists bookings_read         on ops.bookings;
drop policy if exists fare_rules_read       on ops.fare_rules;
drop policy if exists flight_inventory_read on ops.flight_inventory;

create policy bookings_read         on ops.bookings         for select using (true);
create policy fare_rules_read       on ops.fare_rules       for select using (true);
create policy flight_inventory_read on ops.flight_inventory for select using (true);

grant usage on schema ops to anon, authenticated;
grant select on ops.bookings, ops.fare_rules, ops.flight_inventory to anon, authenticated;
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
  to anon, authenticated;


-- ============================================================================
-- 13. SMOKE TESTS -- run these before the 20th
-- ============================================================================

-- ---- 13-0. RUN THIS FIRST. Confirms the seed landed correctly. -------------
-- Expect exactly one row: CU-88213 | +8613800138000 | 3
--
-- select customer_id, contact_phone, count(*) as upcoming
--   from ops.bookings
--  where departure_at > now()
--    and status not in ('refunded','cancelled','exchanged')
--  group by 1,2
-- having count(*) > 1;

-- Expect 1 row: TC8H2N7D, the deliberate A2 failure. Any other row here is a
-- real seed error, not a demo feature.
--
-- select booking_ref,
--        round((base_fare_per_pax + taxes_per_pax + carrier_surcharge_per_pax)
--              * pax_count
--              + coalesce((select sum((a->>'amount')::numeric)
--                            from jsonb_array_elements(ancillaries) a), 0), 2)
--          as components,
--        paid_total
--   from ops.bookings
--  where abs(round((base_fare_per_pax + taxes_per_pax + carrier_surcharge_per_pax)
--              * pax_count
--              + coalesce((select sum((a->>'amount')::numeric)
--                            from jsonb_array_elements(ancillaries) a), 0), 2)
--            - paid_total) > 0.01;

-- Every booking's rule must resolve. Expect 1 row: QN5W9K1F / QUNAR-BASIC.
--
-- select b.booking_ref, b.fare_rule_code
--   from ops.bookings b
--  where not exists (
--        select 1 from ops.fare_rules r
--         where r.rule_code = b.fare_rule_code
--           and r.brand = b.brand
--           and r.product_line = b.product_line);

-- ---- 13A. THE DEMO FLOW, in order ----------------------------------------
--
-- Step 1-3 happen in DECAGON MEMORY, not here. The agent recognises the
-- caller and offers TC3F8L2W (the London trip booked 14 days ago) because it
-- is the most recent booking conversation. The customer says "no, not that
-- one." Nothing below was needed to get this far -- that is the point.
--
-- Step 5a. Agent needs other reservations. Memory does not entitle it to them.
--          Expect: auth_required, match_count = 3, disclosed = [], and a
--          challenge. NO refs, routes, dates or amounts.
-- select jsonb_pretty(ops.fn_find_bookings('+8613800138000'));

-- Step 5b. Read the demo OTP (production never returns this).
-- select ops.fn_issue_challenge('+8613800138000') ->> 'code_for_demo_only';

-- Step 5c. The TOOL decides, not the model. Expect verified = true.
-- select jsonb_pretty(ops.fn_verify_identity('+8613800138000',
--          (select ops.fn_issue_challenge('+8613800138000') ->> 'code_for_demo_only')));

-- Step 5d. Wrong code must fail closed. Expect verified = false.
-- select jsonb_pretty(ops.fn_verify_identity('+8613800138000','000000'));

-- Step 6.  Post-auth list. Expect 3 bookings, each with a `readback` sentence.
--          Confirm the read-back phrasing is what you want spoken aloud.
-- select jsonb_pretty(ops.fn_find_bookings('+8613800138000', true));

-- Step 7-8. Customer picks the Tokyo trip. Now the calculation.
-- select jsonb_pretty(ops.fn_quote_options('TC7K2P9M', (now() + interval '20 days')::date));
-- select jsonb_pretty(ops.fn_validate_quote(
--          ops.fn_quote_options('TC7K2P9M', (now() + interval '20 days')::date)));


-- ---- 13B. Individual cases ------------------------------------------------

-- The spine. Expect both paths itemized, no winner picked.
-- select jsonb_pretty(ops.fn_quote_options('TC7K2P9M', (now() + interval '20 days')::date));

-- Inside 24h: base forfeited, taxes returned. Expect refund > 0.
-- select jsonb_pretty(ops.fn_quote_options('TC4M1Q8X'));

-- Partially used: unused_ratio should be 0.5.
-- select jsonb_pretty(ops.fn_quote_options('TC9R3T5B'));

-- Flex inside 3 days: form should be travel_credit, 365 days.
-- select jsonb_pretty(ops.fn_quote_options('TC2B6V4L'));

-- Corrupt row: validation must FAIL on A2.
-- select jsonb_pretty(ops.fn_validate_quote(ops.fn_quote_options('TC8H2N7D')));

-- No rule: expect NO_APPLICABLE_FARE_RULE, escalate=true.
-- select jsonb_pretty(ops.fn_quote_options('QN5W9K1F'));

-- Happy-path validation.
-- select jsonb_pretty(ops.fn_validate_quote(ops.fn_quote_options('TC7K2P9M', (now() + interval '20 days')::date)));

-- The hotel distractor must not dead-end if the customer picks it.
-- select jsonb_pretty(ops.fn_quote_options('TC5J1P6H', (now() + interval '25 days')::date));

-- The memory booking, if the customer had said yes. 35 days out, FLEX ->
-- cheap to cancel. Useful contrast: the wrong guess was also the easy one.
-- select jsonb_pretty(ops.fn_quote_options('TC3F8L2W'));

-- The candidate list must contain exactly these three, in departure order:
-- select jsonb_array_elements(ops.fn_find_bookings('+8613800138000', true)->'bookings')->>'readback';
--   expected: Shanghai to Tokyo, departing <+2d>
--             Shanghai, checking in <+12d>
--             Shanghai to London, departing <+35d>


-- ============================================================================
-- 14. THE ACT 3 LIVE EDIT
--
-- Flora names a policy that changed last quarter. You edit ONE ROW in front
-- of the room, re-run the same conversation, and the number moves -- with the
-- new version stamped in the trace.
--
-- Example: soften the 24-72h refund penalty from 70% to 50%.
--
--   insert into ops.fare_rules
--   select rule_code, brand, product_line, 2 as version,
--          band_from_hours, band_to_hours, band_label,
--          change_allowed, change_penalty_type, change_penalty_flat, change_penalty_pct,
--          refund_allowed, refund_penalty_type, refund_penalty_flat, 0.50 as refund_penalty_pct,
--          taxes_refundable, carrier_surcharge_refundable, ancillaries_refundable,
--          residual_value_form, credit_validity_days,
--          now() as effective_from, null, true,
--          'Live edit, Aug 20 onsite' as notes, now()
--   from ops.fare_rules
--   where rule_code='SAVER-CN' and version=1 and band_from_hours=24;
--
-- Then re-run the smoke test for TC7K2P9M. policy_applied.version becomes 2,
-- and the refund total rises.
--
-- Point to make out loud: nobody deployed code. One policy row, versioned,
-- effective-dated, and every figure it produces names it.
-- ============================================================================


-- ============================================================================
-- 15. AVAILABILITY PASS -- do this once, right after you seed
--
-- Replacement fares now come from ops.flight_inventory, not a hash, so the board
-- is inspectable. Confirm it reads the way you want in the room:
--
--   select travel_date, base_fare_per_pax,
--          base_fare_per_pax - 2400.00 as fare_difference,
--          seats_available
--     from ops.flight_inventory
--    where origin='PVG' and destination='NRT' and cabin='economy'
--    order by travel_date;
--
-- What the agent will actually offer for the Act 1 target:
--
--   select jsonb_pretty(ops.fn_change_options('TC7K2P9M'));
--
-- Three at-cost dates sit inside the default 30-day window, so the cheapest
-- three all come back at fare_difference 0. To show a spread of prices instead,
-- raise the limit:
--
--   select jsonb_pretty(ops.fn_change_options('TC7K2P9M', 30, 6));
--
-- The two sold-out dates are the "that date is full" answer. Find them with:
--
--   select travel_date from ops.flight_inventory
--    where origin='PVG' and destination='NRT' and seats_available = 0;
--
-- Then confirm the calculator refuses to price one rather than inventing a fare:
--
--   select ops.fn_quote_options('TC7K2P9M', '<that date>')->'change_option';
--     expected: {"available": false, "reason": "No availability on the requested date."}
--
-- Adjust inventory, never the function:
--
--   update ops.flight_inventory set seats_available = 0
--    where origin='PVG' and destination='NRT' and travel_date = '<date>';
--
-- Note the seed re-anchors inventory dates on every run, so any manual edit is
-- overwritten the next time you apply the schema. Edit the seed for anything
-- that has to survive.
--
--
-- REQUIREMENTS NOTE
--   Postgres 14+ required. `extract(epoch from ...)` returns numeric from 14
--   onward; on 13 and earlier it returns double precision and round(x, 2)
--   has no double-precision overload. Supabase is 15+, so this is fine.
-- ============================================================================
