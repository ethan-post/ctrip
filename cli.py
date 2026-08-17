#!/usr/bin/env python3
"""
Rehearsal CLI for quote_change_or_refund.

    python cli.py TC7K2P9M
    python cli.py TC7K2P9M --new-date 2026-09-09

Executes the tool body exactly as Decagon does, with secrets read from the
environment, and pretty-prints the payload the agent would receive.

Point it at Supabase (CTRIP_SUPABASE_URL=https://<ref>.supabase.co) to rehearse
against the real project, or at the local stack via scripts/start_local_stack.sh.
"""
import argparse
import json
import os
import sys
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent
sys.path.insert(0, str(REPO_ROOT))

from decagon_local import LocalConversation, execute_tool_body

TOOL_FILE = REPO_ROOT / "tools" / "quote_change_or_refund.py"


def load_dotenv(path=REPO_ROOT / ".env"):
    """Minimal .env reader. Real values never live in the repo."""
    if not path.exists():
        return
    for line in path.read_text().splitlines():
        line = line.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        key, value = line.split("=", 1)
        os.environ.setdefault(key.strip(), value.strip().strip('"').strip("'"))


def main():
    parser = argparse.ArgumentParser(
        description="Quote a change against a refund for one booking.",
    )
    parser.add_argument("booking_ref", help="e.g. TC7K2P9M")
    parser.add_argument(
        "--new-date",
        default=None,
        help="Requested new travel date, YYYY-MM-DD. Omit to price the refund only.",
    )
    args = parser.parse_args()

    load_dotenv()

    url = os.environ.get("CTRIP_SUPABASE_URL")
    key = os.environ.get("CTRIP_SUPABASE_KEY")
    if not url or not key:
        parser.error(
            "CTRIP_SUPABASE_URL and CTRIP_SUPABASE_KEY must be set. "
            "Copy .env.example to .env, or run: source scripts/start_local_stack.sh"
        )

    result = execute_tool_body(
        TOOL_FILE.read_text(),
        {
            "booking_ref": args.booking_ref,
            "new_date": args.new_date,
            "supabase_url": url,
            "supabase_reservation_secret": key,
        },
        LocalConversation(),
    )

    print(json.dumps(result, indent=2, sort_keys=False))

    # Exit non-zero on anything the agent could not quote from, so the CLI is
    # usable as a smoke check during rehearsal.
    return 0 if result.get("status") == "ok" else 1


if __name__ == "__main__":
    sys.exit(main())
