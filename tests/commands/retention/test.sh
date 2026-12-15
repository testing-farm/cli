#!/bin/bash -ex

testinfo() { printf "\n== TEST: %s ==================\n" "$*"; }

# we do not want pipefail for these tests
set +o pipefail

# we need to work in a clean directory, the CWD is a git repo and can mess around with us!
TMPDIR=$(mktemp -d)
pushd "$TMPDIR"

MOCK_PID=""
cleanup() {
    if [ -n "$MOCK_PID" ]; then
        kill "$MOCK_PID" 2>/dev/null || true
    fi
    rm -rf "$TMPDIR"
}
trap cleanup EXIT

REQ_ACTIVE="40cafaa3-0efa-4abf-a20b-a6ad87e84527"
REQ_REMOVED="7c1f3b2e-5d4a-4e8b-9a61-0f2d3c4b5a69"
REQ_NO_RUN="2db3190a-f608-4f69-adf8-2129c1d0d03b"
REQ_MISSING="11111111-1111-4111-8111-111111111111"
REQ_FORBIDDEN="22222222-2222-4222-8222-222222222222"
REQ_DISABLED="33333333-3333-4333-8333-333333333333"
REQ_422_MSG="44444444-4444-4444-8444-444444444444"
REQ_422_DETAIL="55555555-5555-4555-8555-555555555555"

# Start offline mock API server on an ephemeral port
python3 - "$TMPDIR/port" << 'EOF' &
import http.server
import json
import socketserver
import sys

port_file = sys.argv[1]

REQ_ACTIVE = "40cafaa3-0efa-4abf-a20b-a6ad87e84527"
REQ_REMOVED = "7c1f3b2e-5d4a-4e8b-9a61-0f2d3c4b5a69"
REQ_NO_RUN = "2db3190a-f608-4f69-adf8-2129c1d0d03b"
REQ_MISSING = "11111111-1111-4111-8111-111111111111"
REQ_FORBIDDEN = "22222222-2222-4222-8222-222222222222"
REQ_DISABLED = "33333333-3333-4333-8333-333333333333"
REQ_422_MSG = "44444444-4444-4444-8444-444444444444"
REQ_422_DETAIL = "55555555-5555-4555-8555-555555555555"

class ReusableTCPServer(socketserver.TCPServer):
    allow_reuse_address = True

class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, format, *args):
        pass

    def _send_json(self, code, payload):
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.end_headers()
        self.wfile.write(json.dumps(payload).encode("utf-8"))

    def do_GET(self):
        if self.path == "/v0.1/whoami":
            self._send_json(200, {
                "token": {"ranch": "public", "name": "test-tok", "role": "user"},
                "user": {"auth_name": "tester"},
            })
            return

        if self.path == f"/v0.1/requests/{REQ_ACTIVE}":
            self._send_json(200, {
                "id": REQ_ACTIVE,
                "settings": {"artifacts": {"retention": "90d"}},
                "artifacts_expire_at": "2027-03-11T12:00:00",
                "artifacts_removed_at": None,
            })
            return

        if self.path == f"/v0.1/requests/{REQ_REMOVED}":
            self._send_json(200, {
                "id": REQ_REMOVED,
                "settings": {"artifacts": {"retention": "7d"}},
                "artifacts_expire_at": "2026-12-01T12:00:00",
                "artifacts_removed_at": "2026-12-02T03:00:00",
            })
            return

        self._send_json(404, {"message": "Request not found"})

    def do_PATCH(self):
        length = int(self.headers.get("Content-Length", "0"))
        body = json.loads(self.rfile.read(length).decode("utf-8")) if length else {}
        auth = self.headers.get("Authorization", "")

        if auth == "Bearer expired-token":
            self._send_json(401, {"message": "Token has expired"})
            return

        req_id = self.path.rsplit("/", 1)[-1]
        retention = body.get("settings", {}).get("artifacts", {}).get("retention")

        if req_id == REQ_ACTIVE:
            self._send_json(200, {
                "id": REQ_ACTIVE,
                "settings": {"artifacts": {"retention": retention}},
                "artifacts_expire_at": "2027-12-15T00:00:00",
                "artifacts_removed_at": None,
            })
            return

        if req_id == REQ_REMOVED:
            self._send_json(409, {"message": "Request artifacts have already been removed"})
            return

        if req_id == REQ_NO_RUN:
            self._send_json(409, {"message": "Request has no artifacts"})
            return

        if req_id == REQ_FORBIDDEN:
            self._send_json(403, {"message": "Not authorized to update this request"})
            return

        if req_id == REQ_DISABLED:
            self._send_json(400, {"message": "Artifact retention is not enabled for ranch 'public'."})
            return

        if req_id == REQ_422_MSG:
            self._send_json(422, {"message": "Retention period exceeds maximum '10y' for ranch 'redhat'."})
            return

        if req_id == REQ_422_DETAIL:
            self._send_json(422, {"detail": [{"loc": ["body", "settings", "artifacts", "retention"], "msg": "invalid"}]})
            return

        self._send_json(404, {"message": "Request not found"})

server = ReusableTCPServer(("localhost", 0), Handler)
with open(port_file, "w") as f:
    f.write(str(server.server_address[1]))
server.serve_forever()
EOF
MOCK_PID=$!

for _ in $(seq 1 50); do
    if [ -s "$TMPDIR/port" ]; then
        break
    fi
    sleep 0.1
done
PORT=$(cat "$TMPDIR/port")
export TESTING_FARM_API_URL="http://localhost:$PORT"
unset TESTING_FARM_API_TOKEN

testinfo "help"
testing-farm retention --help | tee output
grep -Ei "request_id.*duration" output

testinfo "missing arguments"
rc=0
testing-farm retention > output 2>&1 || rc=$?
cat output
test "$rc" -ne 0
grep -Ei "Missing argument" output

testinfo "invalid request id"
rc=0
testing-farm retention not-a-uuid > output 2>&1 || rc=$?
cat output
test "$rc" -eq 255
grep -E "^⛔ Could not find a valid Testing Farm request id in 'not-a-uuid'\.$" output

testinfo "inspect active request without token"
testing-farm retention "$REQ_ACTIVE" | tee output
grep -E "Request ID\s+$REQ_ACTIVE" output
grep -E "Retention Period\s+90d" output
grep -E "Expiration Date\s+2027-03-11 at 12:00:00 UTC" output
grep -E "Artifacts Removed\s+N/A" output

testinfo "inspect via URL"
testing-farm retention "https://api.testing-farm.io/v0.1/requests/$REQ_REMOVED" | tee output
grep -E "Request ID\s+$REQ_REMOVED" output
grep -E "Retention Period\s+7d" output
grep -E "Artifacts Removed\s+2026-12-02 at 03:00:00 UTC" output

testinfo "inspect 404"
rc=0
testing-farm retention "$REQ_MISSING" > output 2>&1 || rc=$?
cat output
test "$rc" -eq 255
grep -E "Request '$REQ_MISSING' was not found" output

testinfo "update requires token"
rc=0
testing-farm retention "$REQ_ACTIVE" 1y > output 2>&1 || rc=$?
cat output
test "$rc" -eq 255
grep -E "^⛔ No API token found" output

export TESTING_FARM_API_TOKEN="valid-token"

testinfo "reject extra arguments"
rc=0
testing-farm retention "$REQ_ACTIVE" 30d extra > output 2>&1 || rc=$?
cat output
test "$rc" -ne 0
grep -Ei "unexpected extra argument" output

testinfo "single update"
testing-farm retention "$REQ_ACTIVE" 1y | tee output
grep -E "✅ Retention period updated to 1y\." output
grep -E "Request ID\s+$REQ_ACTIVE" output
grep -E "Expiration Date\s+2027-12-15 at 00:00:00 UTC" output

testinfo "API errors 400 / 401 / 403 / 404 / 409 / 422"
rc=0
testing-farm retention "$REQ_DISABLED" 30d > output 2>&1 || rc=$?
cat output
test "$rc" -eq 255
grep -E "Artifact retention is not enabled for ranch 'public'" output

rc=0
TESTING_FARM_API_TOKEN="expired-token" testing-farm retention "$REQ_ACTIVE" 30d > output 2>&1 || rc=$?
cat output
test "$rc" -eq 255
grep -E "^⛔ API token has expired\." output

rc=0
testing-farm retention "$REQ_FORBIDDEN" 30d > output 2>&1 || rc=$?
cat output
test "$rc" -eq 255
grep -E "Permission denied for request '$REQ_FORBIDDEN'" output

rc=0
testing-farm retention "$REQ_MISSING" 30d > output 2>&1 || rc=$?
cat output
test "$rc" -eq 255
grep -E "Request '$REQ_MISSING' was not found" output

rc=0
testing-farm retention "$REQ_NO_RUN" 30d > output 2>&1 || rc=$?
cat output
test "$rc" -eq 255
grep -E "Cannot update retention for request '$REQ_NO_RUN': Request has no artifacts" output

rc=0
testing-farm retention "$REQ_422_MSG" 100y > output 2>&1 || rc=$?
cat output
test "$rc" -eq 255
grep -E "Retention period exceeds maximum '10y'" output

rc=0
testing-farm retention "$REQ_422_DETAIL" 30d > output 2>&1 || rc=$?
cat output
test "$rc" -eq 255
grep -E "Validation error:.*invalid" output
