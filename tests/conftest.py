"""
Test fixtures for the change-vs-refund calculator.

Runs against real PostgreSQL with real PostgREST in front of it. Two things are
deliberately not faked:

  1. The tool body is executed the way Decagon executes it -- wrapped in
     `_execute_wrapper` with the configured variables injected as locals and
     `Conversation` supplied as a global. The artifact under test is byte-for-byte
     the artifact you paste into the tool editor.

  2. Supabase serves PostgREST behind its gateway at /rest/v1, and the tool has
     that path hardcoded. A bare PostgREST serves at the root, so a small
     forwarding proxy sits in front of it during tests. That way the /rest/v1
     path the demo actually uses is exercised rather than configured away.
"""
import http.server
import json
import os
import socket
import subprocess
import sys
import threading
import urllib.error
import urllib.request
from pathlib import Path

import pytest

REPO_ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(REPO_ROOT))

SCHEMA_FILE = REPO_ROOT / "sql" / "ctrip_calc_demo_schema.sql"
TOOL_FILE = REPO_ROOT / "tools" / "quote_change_or_refund.py"


# ---------------------------------------------------------------------------
# Decagon execution shim
# ---------------------------------------------------------------------------

from decagon_local import LocalConversation, execute_tool_body  # noqa: E402


# ---------------------------------------------------------------------------
# /rest/v1 forwarding proxy
# ---------------------------------------------------------------------------

def _free_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


@pytest.fixture(scope="session")
def rest_gateway(postgrest_base):
    """
    Serve /rest/v1/* by forwarding to a bare PostgREST at the root, mimicking
    the Supabase gateway so the tool's hardcoded path is exercised as-is.
    """
    port = _free_port()

    class Handler(http.server.BaseHTTPRequestHandler):
        def do_POST(self):
            if not self.path.startswith("/rest/v1/"):
                self.send_error(404, "expected a /rest/v1 prefix")
                return
            target = postgrest_base.rstrip("/") + self.path[len("/rest/v1"):]
            length = int(self.headers.get("Content-Length") or 0)
            body = self.rfile.read(length)

            forwarded = urllib.request.Request(target, data=body, method="POST")
            for header in ("apikey", "Authorization", "Content-Type",
                           "Content-Profile", "Accept-Profile"):
                if self.headers.get(header):
                    forwarded.add_header(header, self.headers[header])

            try:
                with urllib.request.urlopen(forwarded, timeout=20) as response:
                    payload, status = response.read(), response.status
            except urllib.error.HTTPError as exc:
                payload, status = exc.read(), exc.code

            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(payload)))
            self.end_headers()
            self.wfile.write(payload)

        def log_message(self, *args):
            pass

    server = http.server.ThreadingHTTPServer(("127.0.0.1", port), Handler)
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    yield f"http://127.0.0.1:{port}"
    server.shutdown()


# ---------------------------------------------------------------------------
# Environment
# ---------------------------------------------------------------------------

def _require_env(name):
    value = os.environ.get(name)
    if not value:
        pytest.skip(
            f"{name} is not set. Start the stack first: source scripts/start_local_stack.sh",
            allow_module_level=True,
        )
    return value


@pytest.fixture(scope="session")
def postgrest_base():
    return _require_env("CTRIP_POSTGREST_BASE")


@pytest.fixture(scope="session")
def supabase_key():
    return _require_env("CTRIP_SUPABASE_KEY")


@pytest.fixture(scope="session")
def psql():
    return os.environ.get("CTRIP_PSQL_BIN", "psql")


@pytest.fixture(scope="session")
def pg_uri():
    return _require_env("CTRIP_PG_URI")


def run_psql(psql_bin, uri, sql, expect_success=True):
    result = subprocess.run(
        [psql_bin, uri, "-v", "ON_ERROR_STOP=1", "-tA", "-c", sql],
        capture_output=True, text=True,
    )
    if expect_success and result.returncode != 0:
        raise AssertionError(f"psql failed: {result.stderr.strip()}")
    return result.stdout.strip()


def apply_schema(psql_bin, uri):
    return subprocess.run(
        [psql_bin, uri, "-v", "ON_ERROR_STOP=1", "-f", str(SCHEMA_FILE)],
        capture_output=True, text=True,
    )


@pytest.fixture(scope="session")
def fresh_seed(psql, pg_uri):
    """
    Apply the schema once at session start.

    The tool lets the database stamp `as_of`, so band selection is relative to
    real now(). Seeded departures sit comfortably inside their bands (the
    tightest margin is TC4M1Q8X at +9h against a 24h boundary), so a freshly
    applied seed keeps every golden value stable. A stale seed does not.
    """
    result = apply_schema(psql, pg_uri)
    assert result.returncode == 0, result.stderr
    return True


@pytest.fixture(scope="session")
def tool_source():
    return TOOL_FILE.read_text()


@pytest.fixture
def conversation():
    return LocalConversation(verbose=False)


@pytest.fixture
def call_tool(tool_source, rest_gateway, supabase_key, conversation, fresh_seed):
    """Invoke the tool body exactly as Decagon would."""
    def _call(booking_ref, new_date=None, url=None, key=None):
        return execute_tool_body(
            tool_source,
            {
                "booking_ref": booking_ref,
                "new_date": new_date,
                "supabase_url": url if url is not None else rest_gateway,
                "supabase_reservation_secret": key if key is not None else supabase_key,
            },
            conversation,
        )
    return _call


@pytest.fixture
def call_options(rest_gateway, supabase_key, conversation, fresh_seed):
    """
    Invoke tools/list_change_options.py the way Decagon would.

    window_days and limit are not tool inputs -- the tool uses the SQL defaults.
    Tests that need a different window call the RPC with overrides instead, which
    is why those two are threaded through here rather than into the tool.
    """
    source = (REPO_ROOT / "tools" / "list_change_options.py").read_text()

    def _call(booking_ref, window_days=None, limit=None, url=None, key=None):
        if window_days is None and limit is None:
            return execute_tool_body(
                source,
                {
                    "booking_ref": booking_ref,
                    "supabase_url": url if url is not None else rest_gateway,
                    "supabase_reservation_secret": key if key is not None else supabase_key,
                },
                conversation,
            )
        # Overridden window/limit: exercise the SQL directly.
        payload = {"p_booking_ref": booking_ref}
        if window_days is not None:
            payload["p_window_days"] = window_days
        if limit is not None:
            payload["p_limit"] = limit
        request = urllib.request.Request(
            f"{rest_gateway}/rest/v1/rpc/fn_change_options",
            data=json.dumps(payload).encode(),
            headers={
                "apikey": supabase_key,
                "Authorization": f"Bearer {supabase_key}",
                "Content-Type": "application/json",
                "Content-Profile": "ops",
                "Accept-Profile": "ops",
            },
            method="POST",
        )
        with urllib.request.urlopen(request, timeout=20) as response:
            return json.loads(response.read())
    return _call


@pytest.fixture
def call_validate(rest_gateway, supabase_key):
    """
    Call ops.fn_validate_quote directly with an arbitrary quote.

    Needed to prove an assertion can fail: the tool only ever passes quotes the
    database just produced, so a deliberately doctored one has to go in by hand.
    """
    def _call(quote):
        request = urllib.request.Request(
            f"{rest_gateway}/rest/v1/rpc/fn_validate_quote",
            data=json.dumps({"p_quote": quote}).encode(),
            headers={
                "apikey": supabase_key,
                "Authorization": f"Bearer {supabase_key}",
                "Content-Type": "application/json",
                "Content-Profile": "ops",
                "Accept-Profile": "ops",
            },
            method="POST",
        )
        with urllib.request.urlopen(request, timeout=20) as response:
            return json.loads(response.read())
    return _call


@pytest.fixture
def raw_quote(rest_gateway, supabase_key, fresh_seed):
    """Fetch a quote straight from SQL, bypassing the tool's key filtering."""
    def _call(booking_ref, new_date=None):
        request = urllib.request.Request(
            f"{rest_gateway}/rest/v1/rpc/fn_quote_options",
            data=json.dumps({
                "p_booking_ref": booking_ref, "p_new_date": new_date
            }).encode(),
            headers={
                "apikey": supabase_key,
                "Authorization": f"Bearer {supabase_key}",
                "Content-Type": "application/json",
                "Content-Profile": "ops",
                "Accept-Profile": "ops",
            },
            method="POST",
        )
        with urllib.request.urlopen(request, timeout=20) as response:
            return json.loads(response.read())
    return _call


@pytest.fixture(scope="session")
def snapshot():
    """
    Compare against a committed snapshot, writing it on first run.

    One file per snapshot: sharing a file across tests means one test's new key
    breaks another test's equality check.
    """
    def _snapshot(name, captured):
        path = REPO_ROOT / "tests" / "snapshots" / f"{name}.json"
        path.parent.mkdir(parents=True, exist_ok=True)
        if not path.exists():
            path.write_text(json.dumps(captured, indent=2, sort_keys=True) + "\n")
            pytest.skip(f"{path.name} written; re-run to assert against it.")
        return json.loads(path.read_text()), path
    return _snapshot
