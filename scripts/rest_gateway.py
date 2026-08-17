#!/usr/bin/env python3
"""
Serve /rest/v1/* by forwarding to a bare PostgREST at the root.

Supabase puts PostgREST behind a gateway at /rest/v1, and the tool has that path
hardcoded because that is what production looks like. Locally PostgREST serves
at the root, so this stands in for the gateway -- letting the CLI and the tool
run unmodified against the local stack.

    python scripts/rest_gateway.py --upstream http://127.0.0.1:3997 --port 3996
"""
import argparse
import http.server
import urllib.error
import urllib.request

FORWARDED_HEADERS = (
    "apikey", "Authorization", "Content-Type", "Content-Profile", "Accept-Profile",
)


def build_handler(upstream):
    class Handler(http.server.BaseHTTPRequestHandler):
        def do_POST(self):
            if not self.path.startswith("/rest/v1/"):
                self.send_error(404, "expected a /rest/v1 prefix")
                return

            target = upstream.rstrip("/") + self.path[len("/rest/v1"):]
            length = int(self.headers.get("Content-Length") or 0)
            body = self.rfile.read(length)

            forwarded = urllib.request.Request(target, data=body, method="POST")
            for header in FORWARDED_HEADERS:
                if self.headers.get(header):
                    forwarded.add_header(header, self.headers[header])

            try:
                with urllib.request.urlopen(forwarded, timeout=20) as response:
                    payload, status = response.read(), response.status
            except urllib.error.HTTPError as exc:
                payload, status = exc.read(), exc.code
            except Exception as exc:  # upstream down
                payload, status = f'{{"message":"{exc}"}}'.encode(), 502

            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(payload)))
            self.end_headers()
            self.wfile.write(payload)

        def log_message(self, *args):
            pass

    return Handler


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--upstream", required=True, help="bare PostgREST base URL")
    parser.add_argument("--port", type=int, required=True)
    args = parser.parse_args()

    server = http.server.ThreadingHTTPServer(
        ("127.0.0.1", args.port), build_handler(args.upstream)
    )
    server.serve_forever()


if __name__ == "__main__":
    main()
