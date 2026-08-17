#!/usr/bin/env bash
#
# Bring up a real PostgreSQL + PostgREST stack for the test suite and the
# rehearsal CLI. No mocks: the suite talks to the same transport the demo uses.
#
#   source scripts/start_local_stack.sh     # exports CTRIP_* into your shell
#   ./scripts/start_local_stack.sh          # starts it, prints the exports
#
# Requires postgresql@15 and postgrest. On macOS:
#   brew install postgresql@15 postgrest
#
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

PG_BIN="${CTRIP_PG_BIN:-/opt/homebrew/opt/postgresql@15/bin}"
POSTGREST_BIN="${CTRIP_POSTGREST_BIN:-postgrest}"

PG_PORT="${CTRIP_PG_PORT:-55432}"
API_PORT="${CTRIP_API_PORT:-3999}"
PG_DB="${CTRIP_PG_DB:-ctrip_calc}"

STATE_DIR="${CTRIP_STATE_DIR:-${TMPDIR:-/tmp}/ctrip-calc-stack}"
PGDATA="$STATE_DIR/pgdata"
# The Unix socket path has a 103-byte ceiling, so keep it short and out of
# $STATE_DIR, which may be deeply nested.
SOCKET_DIR="${CTRIP_SOCKET_DIR:-/tmp/ctpg}"

# Local-only JWT secret. The real Supabase key never lives in this repo.
JWT_SECRET="${CTRIP_JWT_SECRET:-ctrip-demo-local-jwt-secret-not-a-real-one-0123456789}"

mkdir -p "$STATE_DIR" "$SOCKET_DIR"

# ── PostgreSQL ──
if [ ! -f "$PGDATA/PG_VERSION" ]; then
    echo "initdb -> $PGDATA"
    "$PG_BIN/initdb" -D "$PGDATA" -U postgres --locale=C -E UTF8 >/dev/null
fi

if ! "$PG_BIN/pg_isready" -h 127.0.0.1 -p "$PG_PORT" -q 2>/dev/null; then
    echo "starting postgres on $PG_PORT"
    "$PG_BIN/pg_ctl" -D "$PGDATA" \
        -o "-p $PG_PORT -k $SOCKET_DIR" \
        -l "$STATE_DIR/postgres.log" start >/dev/null
    for _ in $(seq 1 30); do
        "$PG_BIN/pg_isready" -h 127.0.0.1 -p "$PG_PORT" -q 2>/dev/null && break
        sleep 0.5
    done
fi

PG_URI="postgres://postgres@127.0.0.1:$PG_PORT/$PG_DB"

if ! "$PG_BIN/psql" "$PG_URI" -c 'select 1' >/dev/null 2>&1; then
    echo "createdb $PG_DB"
    "$PG_BIN/createdb" -h 127.0.0.1 -p "$PG_PORT" -U postgres "$PG_DB"
fi

# The API roles Supabase provides out of the box. The schema grants SELECT and
# EXECUTE to these; RLS keeps the tables read-only.
"$PG_BIN/psql" "$PG_URI" -q -c \
    "do \$\$ begin
        if not exists (select 1 from pg_roles where rolname = 'anon') then create role anon nologin; end if;
        if not exists (select 1 from pg_roles where rolname = 'authenticated') then create role authenticated nologin; end if;
     end \$\$;"

echo "applying sql/ctrip_calc_demo_schema.sql"
"$PG_BIN/psql" "$PG_URI" -q -v ON_ERROR_STOP=1 \
    -f "$REPO_ROOT/sql/ctrip_calc_demo_schema.sql"

# ── PostgREST ──
cat > "$STATE_DIR/postgrest.conf" <<EOF
db-uri = "$PG_URI"
db-schemas = "ops"
db-anon-role = "anon"
jwt-secret = "$JWT_SECRET"
server-host = "127.0.0.1"
server-port = $API_PORT
EOF

if ! curl -fsS "http://127.0.0.1:$API_PORT/" >/dev/null 2>&1; then
    echo "starting postgrest on $API_PORT"
    "$POSTGREST_BIN" "$STATE_DIR/postgrest.conf" > "$STATE_DIR/postgrest.log" 2>&1 &
    sleep 3
fi

# Supabase anon keys are HS256 JWTs signed with the project secret, so mint the
# local key the same way rather than inventing a different auth scheme.
ANON_JWT="$(
    python3 - "$JWT_SECRET" <<'PY'
import base64, hashlib, hmac, json, sys

def b64(raw):
    return base64.urlsafe_b64encode(raw).rstrip(b"=")

secret = sys.argv[1].encode()
header = b64(json.dumps({"alg": "HS256", "typ": "JWT"}, separators=(",", ":")).encode())
payload = b64(json.dumps({"role": "anon"}, separators=(",", ":")).encode())
signing_input = header + b"." + payload
signature = b64(hmac.new(secret, signing_input, hashlib.sha256).digest())
print((signing_input + b"." + signature).decode())
PY
)"

# ── /rest/v1 gateway ──
# The tool has Supabase's /rest/v1 path hardcoded, because that is what
# production looks like. A bare PostgREST serves at the root, so stand a
# forwarding gateway in front of it and let the tool run unmodified.
GATEWAY_PORT="${CTRIP_GATEWAY_PORT:-3996}"
if ! curl -fsS "http://127.0.0.1:$GATEWAY_PORT/rest/v1/" >/dev/null 2>&1; then
    echo "starting /rest/v1 gateway on $GATEWAY_PORT"
    python3 "$REPO_ROOT/scripts/rest_gateway.py" \
        --upstream "http://127.0.0.1:$API_PORT" --port "$GATEWAY_PORT" \
        > "$STATE_DIR/gateway.log" 2>&1 &
    sleep 1
fi

# The suite runs its own in-process gateway, so it wants the raw PostgREST base.
export CTRIP_POSTGREST_BASE="http://127.0.0.1:$API_PORT"
# The CLI talks to the gateway, exactly as it would talk to Supabase.
export CTRIP_SUPABASE_URL="http://127.0.0.1:$GATEWAY_PORT"
export CTRIP_SUPABASE_KEY="$ANON_JWT"
export CTRIP_PG_URI="$PG_URI"
export CTRIP_PSQL_BIN="$PG_BIN/psql"

cat <<EOF

stack up.

  export CTRIP_POSTGREST_BASE="$CTRIP_POSTGREST_BASE"
  export CTRIP_SUPABASE_URL="$CTRIP_SUPABASE_URL"
  export CTRIP_SUPABASE_KEY="$CTRIP_SUPABASE_KEY"
  export CTRIP_PG_URI="$CTRIP_PG_URI"
  export CTRIP_PSQL_BIN="$CTRIP_PSQL_BIN"

  pytest tests/ -v
  python cli.py TC7K2P9M --new-date 2026-09-09

stop postgres with:
  $PG_BIN/pg_ctl -D $PGDATA stop
EOF
