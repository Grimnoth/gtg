#!/bin/bash
# HTTP face for gtg. Scratch dirs only: this must never see the live log,
# the live plan, or a model.
set -u
cd "$(dirname "$0")/.."
REPO=$PWD

TMP=$(mktemp -d)
SRV_PID=""
# run.sh fingerprints the live files and then points HOME at a scratch dir
# before it calls this script, so $HOME here is not the real one. The passwd
# entry is. This check is the whole window in which the server runs.
REAL_HOME=$(/usr/bin/python3 -c 'import os, pwd; print(pwd.getpwuid(os.getuid()).pw_dir)')
LIVE="$TMP/live-before"
for f in "$REAL_HOME/.local/state/gtg/log.tsv" \
         "$REAL_HOME/.local/state/gtg/history.html" \
         "$REAL_HOME/.local/state/gtg/last-nudge" \
         "$REAL_HOME/.config/gtg/plan.txt" \
         "$REAL_HOME/.config/gtg/token" \
         "$REAL_HOME/.config/gtg/gcal-key.json" \
         "$REAL_HOME/.local/state/gtg/gcal-token.json" \
         "$REAL_HOME/.config/gtg/oura-client.json" \
         "$REAL_HOME/.config/gtg/oura-tokens.json" \
         "$REAL_HOME/.local/state/gtg/oura-energy.json" \
         "$REAL_HOME/.local/state/gtg/oura-pull.json"; do
  printf '%s\t%s\n' "$f" "$(md5 -q "$f" 2>/dev/null || echo ABSENT)" >>"$LIVE"
done
OURA_STUB_PID=""
cleanup() {
  if [ -n "${OURA_STUB_PID:-}" ]; then
    kill "$OURA_STUB_PID" 2>/dev/null || true
    wait "$OURA_STUB_PID" 2>/dev/null || true
  fi
  if [ -n "${SRV_PID:-}" ]; then
    kill "$SRV_PID" 2>/dev/null || true
    wait "$SRV_PID" 2>/dev/null || true
  fi
  rm -rf "$TMP"
}
trap cleanup EXIT

pass=0; fail=0
ok()   { pass=$((pass+1)); printf '  ok   %s\n' "$1"; }
bad()  { fail=$((fail+1)); printf '  FAIL %s\n         got  [%s]\n         want [%s]\n' "$1" "$2" "$3"; }
is()   { [ "$2" = "$3" ] && ok "$1" || bad "$1" "$2" "$3"; }

# $1 name, $2 file, $3 python expression over the parsed JSON object d
json_ok() {
  local result
  result=$(/usr/bin/python3 -c '
import json, sys
d = json.load(open(sys.argv[1]))
print("yes" if eval(sys.argv[2]) else "no")
' "$2" "$3" 2>&1) || result="error: $result"
  is "$1" "$result" "yes"
}

rows() { wc -l <"$GTG_STATE_DIR/log.tsv" | tr -d ' '; }

# A process that exits on purpose still has to say why. Port 9 is a trap:
# binding there would also fail, so the assertion is the message, not the rc.
refuse() {
  local name="$1" conf="$2"
  GTG_CONF_DIR="$conf" GTG_STATE_DIR="$TMP/refuse-state" GTG_PORT=9 \
    GTG_NO_CALENDAR=1 \
    /usr/bin/python3 "$REPO/bin/gtg-server" >"$TMP/refuse.out" 2>"$TMP/refuse.err" &
  local pid=$! i=0
  # Polled, not a fixed 0.3s: on a loaded machine Python can take longer than
  # that just to start, and the check failed with nothing wrong.
  while [ "$i" -lt 50 ] && kill -0 "$pid" 2>/dev/null; do sleep 0.1; i=$((i + 1)); done
  if kill -0 "$pid" 2>/dev/null; then
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    bad "$name" "still running" "exited"
    return
  fi
  wait "$pid" || true
  if grep -q 'missing or empty' "$TMP/refuse.err"; then
    ok "$name"
  else
    bad "$name" "$(cat "$TMP/refuse.err")" "a missing-or-empty token message"
  fi
}

echo "== gtg-server =="

mkdir -p "$TMP/empty-conf" "$TMP/refuse-state"
: >"$TMP/empty-conf/token"
refuse "empty token refuses to start" "$TMP/empty-conf"

mkdir -p "$TMP/missing-conf"
refuse "missing token refuses to start" "$TMP/missing-conf"

export GTG_CONF_DIR="$TMP/conf" GTG_STATE_DIR="$TMP/state"
export GTG_NO_CALENDAR=1 GTG_NO_PAGE=1
# No INTERPRET=off and no GTG_INTERPRET_CMD. The parent suite sets that
# command to /usr/bin/true; leave it on and this test cannot tell whether
# the server suppressed the model itself. The stub is what `claude` resolves
# to if a log still asks. It prints nothing, so a leak fails open and is
# counted, and it is never the real client.
unset GTG_INTERPRET_CMD
mkdir -p "$TMP/bin" "$GTG_CONF_DIR" "$GTG_STATE_DIR"
cat >"$TMP/bin/claude" <<'EOF'
#!/bin/sh
printf 'called\n' >>"$GTG_STUB_LOG"
EOF
chmod +x "$TMP/bin/claude"
: >"$TMP/stub-log"
export GTG_STUB_LOG="$TMP/stub-log"
export PATH="$TMP/bin:$PATH"
cat >"$GTG_CONF_DIR/plan.txt" <<'P'
WAKE_START=9
WAKE_END=21
every: pull-ups x5 | push-ups x20 | dead hang 30s
away: pull-ups x5 | push-ups x20 | dead hang 30s
P
: >"$GTG_STATE_DIR/log.tsv"
printf '%s\n' 'test-token' >"$GTG_CONF_DIR/token"

cat >"$TMP/oura-stub.py" <<'OURASTUB'
#!/usr/bin/python3
import json
import os
from http.server import BaseHTTPRequestHandler, HTTPServer
from urllib.parse import parse_qs, urlparse

PORT_FILE = os.environ["GTG_OURA_STUB_PORT"]
DAY = os.environ.get("GTG_OURA_STUB_DAY", "2026-10-05")


class H(BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):
        pass

    def _read(self):
        n = int(self.headers.get("Content-Length") or "0")
        return self.rfile.read(n) if n else b""

    def _json(self, status, payload):
        raw = json.dumps(payload).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

    def do_POST(self):
        path = urlparse(self.path).path
        body = self._read().decode("utf-8")
        form = parse_qs(body)
        if path != "/oauth/token":
            self._json(404, {"error": "not found"})
            return
        grant = (form.get("grant_type") or [""])[0]
        mode_file = os.environ.get("GTG_OURA_STUB_MODE_FILE")
        if grant == "refresh_token" and mode_file and os.path.exists(mode_file) \
                and open(mode_file).read().strip() in ("refresh_fail", "unauth_refresh_fail"):
            self._json(400, {"error": "invalid_grant"})
            return
        if grant == "authorization_code":
            if (form.get("code") or [""])[0] != "good-code":
                self._json(400, {"error": "invalid_grant"})
                return
            if (form.get("code_verifier") or [""])[0] == "":
                self._json(400, {"error": "missing_verifier"})
                return
            self._json(200, {
                "token_type": "bearer",
                "access_token": "access-1",
                "refresh_token": "refresh-1",
                "expires_in": 3600,
                "scope": "daily workout",
            })
            return
        if grant == "refresh_token":
            if (form.get("refresh_token") or [""])[0] not in ("refresh-1", "refresh-2"):
                self._json(400, {"error": "invalid_grant"})
                return
            self._json(200, {
                "token_type": "bearer",
                "access_token": "access-2",
                "refresh_token": "refresh-2",
                "expires_in": 7200,
                "scope": "daily workout",
            })
            return
        self._json(400, {"error": "bad_grant"})

    def do_GET(self):
        path = urlparse(self.path).path
        auth = self.headers.get("Authorization") or ""
        if not auth.startswith("Bearer "):
            self._json(401, {"error": "unauthorized"})
            return
        token = auth.split(" ", 1)[1]
        if token not in ("access-1", "access-2"):
            self._json(401, {"error": "unauthorized"})
            return
        qs = parse_qs(urlparse(self.path).query)
        start = (qs.get("start_date") or [DAY])[0]
        end = (qs.get("end_date") or [DAY])[0]
        mode = ""
        mode_file = os.environ.get("GTG_OURA_STUB_MODE_FILE")
        if mode_file and os.path.exists(mode_file):
            mode = open(mode_file).read().strip()
        from datetime import date, timedelta
        yday = (date.fromisoformat(DAY) - timedelta(days=1)).isoformat()

        # Shapes mirror sanitized live rows. Like the real API (verified),
        # daily_activity and sleep treat end_date as exclusive.
        def window(rows, exclusive):
            return [r for r in rows if start <= r["day"] and (r["day"] < end if exclusive else r["day"] <= end)]

        if mode == "unauth_refresh_fail":
            self._json(401, {"error": "unauthorized"})
            return
        if mode == "fail_all":
            self._json(500, {"error": "boom"})
            return
        if path == "/v2/usercollection/daily_readiness":
            rows = [{"id": "r0", "day": yday, "score": 50, "contributors": {"previous_night": 40},
                     "temperature_deviation": 0.1, "temperature_trend_deviation": 0.0,
                     "timestamp": yday + "T00:00:00.000-05:00"}]
            if mode != "no_today":
                rows.append({"id": "r1", "day": DAY, "score": 88,
                             "contributors": {"previous_night": 90, "sleep_balance": 80},
                             "temperature_deviation": 0.1, "temperature_trend_deviation": 0.0,
                             "timestamp": DAY + "T00:00:00.000-05:00"})
            self._json(200, {"data": window(rows, False)})
            return
        if path == "/v2/usercollection/daily_sleep":
            rows = [{"id": "s0", "day": yday, "score": 40, "contributors": {"efficiency": 60},
                     "timestamp": yday + "T00:00:00.000-05:00"}]
            if mode != "no_today":
                rows.append({"id": "s1", "day": DAY, "score": 82,
                             "contributors": {"efficiency": 91, "total_sleep": 85},
                             "timestamp": DAY + "T00:00:00.000-05:00"})
            self._json(200, {"data": window(rows, False)})
            return
        if path == "/v2/usercollection/daily_activity":
            rows = [{"id": "a0", "day": yday, "score": 60, "steps": 1000,
                     "timestamp": yday + "T04:00:00.000-05:00"}]
            if mode == "activity_unscored":
                rows.append({"id": "a1", "day": DAY, "score": None, "steps": 10,
                             "timestamp": DAY + "T04:00:00.000-05:00"})
            elif mode not in ("activity_none", "no_today"):
                rows.append({"id": "a1", "day": DAY, "score": 75, "steps": 500,
                             "timestamp": DAY + "T04:00:00.000-05:00"})
            self._json(200, {"data": window(rows, True)})
            return
        if path == "/v2/usercollection/sleep":
            if mode == "sleep_error":
                self._json(500, {"error": "boom"})
                return
            rows = [{"id": "p0", "day": yday, "type": "long_sleep", "total_sleep_duration": 9000, "efficiency": 60}]
            if mode != "no_today":
                rows += [
                    {"id": "p1", "day": DAY, "type": "sleep", "total_sleep_duration": 1800, "efficiency": 70},
                    {"id": "p2", "day": DAY, "type": "long_sleep", "total_sleep_duration": 23400,
                     "efficiency": None if mode == "main_eff_null" else 92},
                ]
            self._json(200, {"data": window(rows, True)})
            return
        if path == "/v2/usercollection/workout":
            # Yesterday, so every row is past the 2 h settle window.
            # Oura sends UTC-offset stamps; New York wall time, either season.
            from datetime import datetime as _dt
            from zoneinfo import ZoneInfo as _Z

            def at(t):
                return _dt.fromisoformat(yday + "T" + t).replace(tzinfo=_Z("America/New_York")).isoformat()

            def w(wid, act, src, t0, t1):
                return {"id": wid, "activity": act, "source": src, "day": yday,
                        "start_datetime": at(t0), "end_datetime": at(t1),
                        "intensity": "easy", "label": None, "calories": 100}
            rows = [
                w("w-walk", "walking", "confirmed", "10:00", "10:30"),
                w("w-walk-dup", "walking", "workout_heart_rate", "10:05", "10:25"),
                w("w-ride", "cycling", "confirmed", "12:00", "12:30"),
                w("w-after-ride", "walking", "confirmed", "12:37", "13:00"),
                w("w-auto", "walking", "autodetected", "15:00", "15:20"),
                w("w-hand", "walking", "manual", "17:55", "18:20"),
                w("w-short", "walking", "confirmed", "20:00", "20:03"),
            ]
            self._json(200, {"data": window(rows, True)})
            return
        if path == "/v2/usercollection/rest_mode_period":
            self._json(200, {"data": []})
            return
        self._json(404, {"error": "not found"})


httpd = HTTPServer(("127.0.0.1", 0), H)
with open(PORT_FILE, "w", encoding="utf-8") as fh:
    fh.write(str(httpd.server_address[1]))
httpd.serve_forever()
OURASTUB

export GTG_OURA_STUB_PORT="$TMP/oura-stub.port"
export GTG_OURA_STUB_MODE_FILE="$TMP/oura-mode"
: >"$GTG_OURA_STUB_MODE_FILE"
export GTG_OURA_STUB_DAY="$(/usr/bin/python3 -c 'from datetime import datetime; from zoneinfo import ZoneInfo; print(datetime.now(ZoneInfo("America/New_York")).date().isoformat())')"
/usr/bin/python3 "$TMP/oura-stub.py" >/dev/null 2>&1 &
OURA_STUB_PID=$!
i=0
while [ "$i" -lt 50 ] && [ ! -s "$GTG_OURA_STUB_PORT" ]; do sleep 0.1; i=$((i+1)); done
OURA_PORT=$(cat "$GTG_OURA_STUB_PORT")
export GTG_OURA_API="http://127.0.0.1:$OURA_PORT"
export GTG_OURA_AUTH="http://127.0.0.1:$OURA_PORT"

PORT=$(/usr/bin/python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()')
export GTG_PORT="$PORT"
/usr/bin/python3 "$REPO/bin/gtg-server" >"$TMP/server.out" 2>"$TMP/server.err" &
SRV_PID=$!

BASE="http://127.0.0.1:$PORT"
AUTH=( -H "Authorization: Bearer test-token" )
ready=0
i=0
while [ "$i" -lt 50 ]; do
  code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "$BASE/" || true)
  if [ -n "$code" ] && [ "$code" != "000" ]; then ready=1; break; fi
  if ! kill -0 "$SRV_PID" 2>/dev/null; then break; fi
  i=$((i + 1))
  sleep 0.2
done
if [ "$ready" != 1 ]; then
  echo "server did not start on $PORT" >&2
  cat "$TMP/server.err" >&2
  exit 1
fi

code=$(curl -s -o "$TMP/body" -w '%{http_code}' --max-time 15 \
  -X POST "$BASE/api/log" -H 'Content-Type: application/json' \
  -d '{"text":"pull-ups x5"}')
is "missing token is 401" "$code" "401"
is "  and it logged nothing" "$(rows)" "0"

code=$(curl -s -o "$TMP/body" -w '%{http_code}' --max-time 15 \
  -X POST "$BASE/api/log" -H 'Authorization: Bearer nope' \
  -H 'Content-Type: application/json' -d '{"text":"pull-ups x5"}')
is "wrong token is 401" "$code" "401"
is "  and it logged nothing" "$(rows)" "0"

code=$(curl -s -o "$TMP/body" -w '%{http_code}' --max-time 15 \
  -X POST "$BASE/gtg/mcp" -H 'Content-Type: application/json' \
  -d '{"jsonrpc":"2.0","id":1,"method":"tools/list"}')
is "mcp without a token is 401" "$code" "401"

code=$(curl -s -o "$TMP/body" -w '%{http_code}' --max-time 15 \
  -X POST "$BASE/api/log" "${AUTH[@]}" -H 'Content-Type: application/json' \
  -d '{"text":"pull-ups x5"}')
is "known movement is 200" "$code" "200"
json_ok "  body ok and names the set" "$TMP/body" 'd["ok"] is True and "pull-ups" in d["output"]'
is "  one new row" "$(rows)" "1"
is "  movement column" "$(cut -f2 "$GTG_STATE_DIR/log.tsv")" "pull-ups"
is "  reps column" "$(cut -f3 "$GTG_STATE_DIR/log.tsv")" "5"

code=$(curl -s -o "$TMP/body" -w '%{http_code}' --max-time 15 \
  -X POST "$BASE/gtg/api/log" "${AUTH[@]}" -H 'Content-Type: application/json' \
  -d '{"text":"sled push x5"}')
is "unknown movement is 422" "$code" "422"
json_ok "  refused, and the known list names pull-ups" "$TMP/body" \
  'd["ok"] is False and "unknown movement" in (d["error"] or "") and "pull-ups" in (d.get("known") or "")'
is "  no row added" "$(rows)" "1"
is "  and no model was asked" "$(wc -l <"$TMP/stub-log" | tr -d ' ')" "0"

code=$(curl -s -o "$TMP/body" -w '%{http_code}' --max-time 15 \
  "${AUTH[@]}" "$BASE/gtg/api/summary?period=today")
is "summary today is 200" "$code" "200"
json_ok "  today mentions the set" "$TMP/body" 'd["ok"] is True and "pull-ups" in d["output"]'

code=$(curl -s -o "$TMP/body" -w '%{http_code}' --max-time 15 \
  -X POST "$BASE/mcp" "${AUTH[@]}" -H 'Content-Type: application/json' \
  -d '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26","capabilities":{},"clientInfo":{"name":"test","version":"0"}}}')
is "initialize is 200" "$code" "200"
json_ok "  echoes the protocol and names itself gtg" "$TMP/body" \
  'd["result"]["protocolVersion"]=="2025-03-26" and d["result"]["serverInfo"]["name"]=="gtg" and d["result"]["capabilities"]=={"tools":{}}'

code=$(curl -s -o "$TMP/body" -w '%{http_code}' --max-time 15 \
  -X POST "$BASE/mcp" "${AUTH[@]}" -H 'Content-Type: application/json' \
  -d '{"jsonrpc":"2.0","id":4,"method":"initialize","params":{"protocolVersion":"1999-01-01"}}')
json_ok "  unknown protocol falls back" "$TMP/body" 'd["result"]["protocolVersion"]=="2025-06-18"'

code=$(curl -s -o "$TMP/nobody" -w '%{http_code}' --max-time 15 \
  -X POST "$BASE/mcp" "${AUTH[@]}" -H 'Content-Type: application/json' \
  -d '{"jsonrpc":"2.0","method":"notifications/initialized"}')
is "initialized notification is 202" "$code" "202"
is "  and the body is empty" "$(wc -c <"$TMP/nobody" | tr -d ' ')" "0"

code=$(curl -s -o "$TMP/body" -w '%{http_code}' --max-time 15 \
  -X POST "$BASE/mcp" "${AUTH[@]}" -H 'Content-Type: application/json' \
  -d '{"jsonrpc":"2.0","id":2,"method":"tools/list"}')
is "tools/list is 200" "$code" "200"
json_ok "  five tools" "$TMP/body" \
  'sorted(t["name"] for t in d["result"]["tools"])==["get_summary","list_movements","log_sets","pause","resume"]'

code=$(curl -s -o "$TMP/body" -w '%{http_code}' --max-time 15 \
  -X POST "$BASE/mcp" "${AUTH[@]}" -H 'Content-Type: application/json' \
  -d '{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"log_sets","arguments":{"text":"push-ups x20"}}}')
is "tools/call log_sets is 200" "$code" "200"
json_ok "  tool result is the logged set" "$TMP/body" \
  'd["result"]["isError"] is False and "push-ups" in d["result"]["content"][0]["text"]'
is "  and it wrote a row" "$(rows)" "2"
is "  that row is push-ups" "$(cut -f2 "$GTG_STATE_DIR/log.tsv" | tail -1)" "push-ups"

before=$(rows)
code=$(curl -s -o "$TMP/body" -w '%{http_code}' --max-time 15 \
  -X POST "$BASE/api/log" "${AUTH[@]}" -H 'Content-Type: application/json' \
  -d '{"text":"sled push x5","new":true}')
is "new=true logs an unknown name" "$code" "200"
is "  one more row" "$(rows)" "$((before + 1))"
is "  named as typed" "$(tail -1 "$GTG_STATE_DIR/log.tsv" | cut -f2)" "sled push"

code=$(curl -s -o "$TMP/body" -w '%{http_code}' --max-time 15 \
  -X POST "$BASE/api/off" "${AUTH[@]}" -H 'Content-Type: application/json' \
  -d '{"for":"2h","reason":"sick"}')
is "off is 200" "$code" "200"
code=$(curl -s -o "$TMP/body" -w '%{http_code}' --max-time 15 \
  "${AUTH[@]}" "$BASE/api/summary?period=status")
is "status after off is 200" "$code" "200"
json_ok "  status shows paused" "$TMP/body" '"paused:" in d["output"]'

code=$(curl -s -o "$TMP/body" -w '%{http_code}' --max-time 15 \
  -X POST "$BASE/api/on" "${AUTH[@]}" -H 'Content-Type: application/json' \
  -d '{}')
is "on is 200" "$code" "200"
json_ok "  on says they are back" "$TMP/body" '"back on" in d["output"]'
code=$(curl -s -o "$TMP/body" -w '%{http_code}' --max-time 15 \
  "${AUTH[@]}" "$BASE/api/summary?period=status")
json_ok "  status no longer paused" "$TMP/body" '"paused:" not in d["output"]'

code=$(curl -s -o "$TMP/page" -w '%{http_code}' --max-time 20 "$BASE/")
is "dashboard is 200" "$code" "200"
if grep -qi '<!doctype html>' "$TMP/page"; then ok "  dashboard is html"; else
  bad "  dashboard is html" "$(head -c 80 "$TMP/page")" "<!doctype html>"
fi

code=$(curl -s -o "$TMP/agent" -w '%{http_code}' --max-time 15 "$BASE/agent.md")
is "agent.md is 200 without a token" "$code" "200"
if grep -qF '<hub>.<tailnet>.ts.net/gtg' "$TMP/agent"; then
  ok "  agent.md names the hub"
else
  bad "  agent.md names the hub" "$(head -c 120 "$TMP/agent")" "the tailnet base url"
fi

if grep -qF '/api/energy' "$TMP/agent" && grep -qi 'Energy' "$TMP/agent"; then
  ok "  agent.md mentions energy"
else
  bad "  agent.md mentions energy" "$(grep -n energy "$TMP/agent" | head -3)" "/api/energy"
fi

if grep -qiE '[A-Za-z0-9.-]+\.ts\.net' "$TMP/agent"; then
  bad "  agent.md has no real tailnet hostname" "$(grep -iE '[A-Za-z0-9.-]+\.ts\.net' "$TMP/agent" | head -3)" "only the <hub>.<tailnet>.ts.net placeholder"
else
  ok "  agent.md has no real tailnet hostname"
fi

# Tracked and non-ignored untracked files. ship runs tests before git add -A,
# so an untracked leak would otherwise pass and then be published. The
# <hub>.<tailnet>.ts.net placeholder does not match this pattern. DNS is
# case-insensitive; git grep exit 1 is "no matches", anything else is a
# failed scan, not a clean tree.
ts_net_pat='[A-Za-z0-9.-]+\.ts\.net'
git -C "$REPO" grep -I -i -n -E "$ts_net_pat" -- . >"$TMP/ts-net-hits" 2>"$TMP/ts-net-err"
rc=$?
if [ "$rc" -eq 1 ]; then
  : >"$TMP/ts-net-hits"
elif [ "$rc" -ne 0 ]; then
  bad "no real tailnet hostname in the tree" "git grep failed ($rc): $(tr '\n' ' ' <"$TMP/ts-net-err")" "scan ran"
else
  :
fi
if [ "$rc" -eq 0 ] || [ "$rc" -eq 1 ]; then
  while IFS= read -r -d '' f; do
    [ -f "$f" ] || continue
    grep -I -i -n -E "$ts_net_pat" -- "$f" >>"$TMP/ts-net-hits" || true
  done < <(git -C "$REPO" ls-files -z --others --exclude-standard)
  if [ -s "$TMP/ts-net-hits" ]; then
    bad "no real tailnet hostname in the tree" "$(head -c 400 "$TMP/ts-net-hits")" "only the <hub>.<tailnet>.ts.net placeholder"
  else
    ok "no real tailnet hostname in the tree"
  fi
fi

# --- Oura energy (stubbed; never hits api.ouraring.com) ---------------------

code=$(curl -s -o "$TMP/body" -w '%{http_code}' --max-time 15 \
  "${AUTH[@]}" "$BASE/api/oura/status")
is "oura status without client is 200" "$code" "200"
json_ok "  reports not configured" "$TMP/body" \
  'd["ok"] is True and d["configured"] is False and d["connected"] is False and "oura-client.json" in (d["error"] or "")'

code=$(curl -s -o "$TMP/body" -w '%{http_code}' --max-time 15 \
  "${AUTH[@]}" "$BASE/api/energy")
is "energy without client is 200" "$code" "200"
json_ok "  disconnected, no invented scores" "$TMP/body" \
  'd["ok"] is False and d["connected"] is False and d["readiness"]["score"] is None and d["coaching"]["band"]=="unknown" and "oura-client.json" in (d["error"] or "")'

/usr/bin/python3 -c '
import json, os
path = os.path.join(os.environ["GTG_CONF_DIR"], "oura-client.json")
payload = {"client_id": "test-client", "client_secret": "test-secret"}
fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
os.write(fd, json.dumps(payload).encode())
os.close(fd)
'
code=$(curl -s -o "$TMP/body" -w '%{http_code}' --max-time 15 \
  "${AUTH[@]}" "$BASE/api/oura/authorize")
is "authorize without redirect_uri is 400" "$code" "400"
json_ok "  missing redirect_uri is explicit" "$TMP/body" \
  'd["ok"] is False and d["authorize_url"] is None and "redirect_uri" in (d["error"] or "")'
code=$(curl -s -o "$TMP/body" -w '%{http_code}' --max-time 15 \
  "${AUTH[@]}" "$BASE/api/energy")
is "energy without redirect_uri still 200" "$code" "200"
json_ok "  energy fails clearly, no invented scores" "$TMP/body" \
  'd["ok"] is False and d["connected"] is False and d["readiness"]["score"] is None and "redirect_uri" in (d["error"] or "")'
code=$(curl -s -o "$TMP/body" -w '%{http_code}' --max-time 15 \
  "${AUTH[@]}" "$BASE/api/summary?period=status")
is "the rest of the server still runs" "$code" "200"

/usr/bin/python3 -c '
import json, os, sys
path = os.path.join(os.environ["GTG_CONF_DIR"], "oura-client.json")
payload = {
  "client_id": "test-client",
  "client_secret": "test-secret",
  "redirect_uri": sys.argv[1] + "/oura/callback",
}
fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
os.write(fd, json.dumps(payload).encode())
os.close(fd)
' "$BASE"

code=$(curl -s -o "$TMP/body" -w '%{http_code}' --max-time 15 \
  "${AUTH[@]}" "$BASE/api/oura/status")
is "oura status with client, no tokens is 200" "$code" "200"
json_ok "  configured but not connected" "$TMP/body" \
  'd["ok"] is True and d["configured"] is True and d["connected"] is False and "authorize" in (d["error"] or "")'

code=$(curl -s -o "$TMP/body" -w '%{http_code}' --max-time 15 \
  "${AUTH[@]}" "$BASE/api/energy")
is "energy not connected is 200" "$code" "200"
json_ok "  asks Ben to connect, scores null" "$TMP/body" \
  'd["ok"] is False and d["connected"] is False and d["readiness"]["score"] is None and "authorize" in (d["error"] or "")'

code=$(curl -s -o "$TMP/body" -w '%{http_code}' --max-time 15 \
  "${AUTH[@]}" "$BASE/api/oura/authorize")
is "authorize is 200" "$code" "200"
json_ok "  authorize_url has client and daily scope" "$TMP/body" \
  'd["ok"] is True and "client_id=test-client" in d["authorize_url"] and "scope=daily" in d["authorize_url"] and "code_challenge=" in d["authorize_url"]'
AUTH_URL=$(/usr/bin/python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["authorize_url"])' "$TMP/body")
STATE=$(/usr/bin/python3 -c 'from urllib.parse import urlparse, parse_qs; import sys; print(parse_qs(urlparse(sys.argv[1]).query)["state"][0])' "$AUTH_URL")

code=$(curl -s -o "$TMP/cb" -w '%{http_code}' --max-time 15 \
  "$BASE/oura/callback?code=good-code&state=$STATE&scope=daily")
is "callback without bearer is 200" "$code" "200"
if grep -q 'Oura connected' "$TMP/cb"; then ok "  callback html says connected"; else
  bad "  callback html says connected" "$(head -c 200 "$TMP/cb")" "Oura connected"
fi
if grep -Eiq 'access-1|refresh-1|test-secret' "$TMP/cb"; then
  bad "  callback leaked secrets" "$(cat "$TMP/cb")" "no tokens"
else
  ok "  callback did not leak tokens"
fi
is "  tokens file mode 600" "$(stat -f '%Lp' "$GTG_CONF_DIR/oura-tokens.json")" "600"

code=$(curl -s -o "$TMP/body" -w '%{http_code}' --max-time 15 \
  "${AUTH[@]}" "$BASE/api/oura/status")
json_ok "status connected after callback" "$TMP/body" \
  'd["ok"] is True and d["connected"] is True and "daily" in d["scopes"]'

code=$(curl -s -o "$TMP/body" -w '%{http_code}' --max-time 15 \
  "${AUTH[@]}" "$BASE/api/energy")
is "energy connected is 200" "$code" "200"
json_ok "  high band from readiness 88" "$TMP/body" \
  'd["ok"] is True and d["connected"] is True and d["readiness"]["score"]==88 and d["sleep"]["score"]==82 and d["sleep"]["total_sleep_hours"]==7.0 and d["activity"]["score"]==75 and d["coaching"]["band"]=="high" and d["error"] is None'
json_ok "  measurement days are today, nothing missing" "$TMP/body" \
  '(lambda t: d["readiness"]["day"]==t and d["sleep"]["day"]==t and d["sleep"]["hours_day"]==t and d["activity"]["day"]==t and d["readiness"]["missing"] is None and d["activity"]["missing"] is None and d["sleep"]["hours_missing"] is None and d["sleep"]["efficiency"]==92 and d["sleep"]["efficiency_source"]=="sleep_period" and d["data_fresh"] is True and "cache" in d)(__import__("os").environ["GTG_OURA_STUB_DAY"])'
is "  energy cache written" "$(test -f "$GTG_STATE_DIR/oura-energy.json" && echo yes || echo no)" "yes"

code=$(curl -s -o "$TMP/body2" -w '%{http_code}' --max-time 15 \
  "${AUTH[@]}" "$BASE/api/energy")
is "energy cache hit is 200" "$code" "200"
json_ok "  cache still high" "$TMP/body2" 'd["ok"] is True and d["coaching"]["band"]=="high"'
json_ok "  cache hit is labeled with fetch time" "$TMP/body2" 'd["cache"]["hit"] is True and d["cache"]["fetched_at"]==d["as_of"] and d["cache"]["age_seconds"] is not None'
curl -s -o "$TMP/body" --max-time 15 "${AUTH[@]}" "$BASE/api/oura/status"
json_ok "  status: success == attempt, data is today" "$TMP/body" \
  'd["last_attempt_ok"] is True and d["last_success_at"]==d["last_attempt_at"] and d["cached_data_is_today"] is True and d["last_error"] is None'

oura_force() {
  printf '%s' "$1" >"$GTG_OURA_STUB_MODE_FILE"
  curl -s -o "$TMP/body" --max-time 15 -X POST "${AUTH[@]}" "$BASE/api/oura/refresh" \
    -H 'Content-Type: application/json' -d '{}'
}

oura_force ""
curl -s -o "$TMP/ok0" --max-time 15 "${AUTH[@]}" "$BASE/api/oura/status"
oura_force sleep_error
json_ok "sleep collection error is reported, not swallowed" "$TMP/body" \
  'd["ok"] is True and d["sleep"]["total_sleep_hours"] is None and (d["sleep"]["hours_missing"] or "").startswith("oura_request_failed") and d["sleep"]["efficiency_source"]=="daily_sleep_contributor" and d["sleep"]["efficiency"]==91 and bool(d["partial_errors"])'
curl -s -o "$TMP/body" --max-time 15 "${AUTH[@]}" "$BASE/api/oura/status"
json_ok "  partial pull: not a full success, data time advances" "$TMP/body" \
  '(lambda o: d["last_attempt_status"]=="partial" and d["last_attempt_ok"] is False and d["last_success_at"]==o["last_success_at"] and d["last_data_at"]==d["last_attempt_at"] and "sleep" in (d["last_error"] or ""))(json.load(open("'"$TMP"'/ok0")))'

oura_force main_eff_null
json_ok "main sleep without efficiency: nap not used, daily fallback" "$TMP/body" \
  'd["sleep"]["efficiency"]==91 and d["sleep"]["efficiency_source"]=="daily_sleep_contributor" and d["sleep"]["total_sleep_hours"]==7.0'

oura_force activity_none
json_ok "activity with no row today: null + reason, yesterday not substituted" "$TMP/body" \
  'd["activity"]["score"] is None and d["activity"]["day"] is None and d["activity"]["missing"].startswith("no_row_for_today") and "not used" in d["activity"]["missing"]'

oura_force activity_unscored
json_ok "unfinished activity row: not_scored_yet" "$TMP/body" \
  'd["activity"]["score"] is None and d["activity"]["day"]==__import__("os").environ["GTG_OURA_STUB_DAY"] and d["activity"]["missing"]=="not_scored_yet"'

oura_force no_today
json_ok "no rows for today: no stale scores, data_fresh false" "$TMP/body" \
  'd["readiness"]["score"] is None and d["sleep"]["score"] is None and d["sleep"]["total_sleep_hours"] is None and d["data_fresh"] is False and d["coaching"]["band"]=="unknown"'

oura_force ""
curl -s -o "$TMP/ok" --max-time 15 "${AUTH[@]}" "$BASE/api/oura/status"
oura_force fail_all
json_ok "failed pull returns no scores and last success time" "$TMP/body" \
  'd["ok"] is False and d["readiness"]["score"] is None and d["data_fresh"] is False and d["last_success_at"]'
curl -s -o "$TMP/body" --max-time 15 "${AUTH[@]}" "$BASE/api/oura/status"
json_ok "  status separates failed attempt from last success" "$TMP/body" \
  '(lambda o: d["last_attempt_ok"] is False and bool(d["last_error"]) and d["last_attempt_at"]>=d["last_success_at"] and d["last_success_at"]==o["last_success_at"] and bool(d["error"]))(json.load(open("'"$TMP"'/ok")))'
oura_force ""
curl -s -o "$TMP/ok" --max-time 15 "${AUTH[@]}" "$BASE/api/oura/status"
oura_force refresh_fail
curl -s -o "$TMP/body" --max-time 15 "${AUTH[@]}" "$BASE/api/oura/status"
json_ok "OAuth refresh failure is recorded as a failed attempt" "$TMP/body" \
  '(lambda o: d["last_attempt_status"]=="failed" and d["last_success_at"]==o["last_success_at"] and "refresh" in (d["last_error"] or "").lower())(json.load(open("'"$TMP"'/ok")))'

rm -f "$GTG_STATE_DIR/oura-energy.json"
printf '%s' unauth_refresh_fail >"$GTG_OURA_STUB_MODE_FILE"
curl -s -o "$TMP/body" --max-time 15 "${AUTH[@]}" "$BASE/api/energy"
json_ok "401 then failed refresh keeps the refresh cause" "$TMP/body" \
  'd["ok"] is False and "refresh failed" in (d["error"] or "") and "unauthorized" in (d["error"] or "") and d["readiness"]["score"] is None'

: >"$GTG_OURA_STUB_MODE_FILE"
oura_force ""
LEGACY_AT=$(/usr/bin/python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["as_of"])' "$GTG_STATE_DIR/oura-energy.json")
rm -f "$GTG_STATE_DIR/oura-pull.json"
oura_force fail_all
curl -s -o "$TMP/body" --max-time 15 "${AUTH[@]}" "$BASE/api/oura/status"
json_ok "upgrade: first failed pull keeps legacy complete success time" "$TMP/body" \
  'd["last_attempt_status"]=="failed" and d["last_success_at"]=="'"$LEGACY_AT"'"'

conc=$(/usr/bin/python3 - "$PWD/bin/gtg-server" <<'PY'
import importlib.machinery as m, importlib.util as u, json, sys, threading
l = m.SourceFileLoader("g", sys.argv[1]); spec = u.spec_from_loader("g", l)
g = u.module_from_spec(spec); l.exec_module(g)
stamps = iter(["2026-01-01T00:00:%02d-05:00" % i for i in range(60)])
lock = threading.Lock()
kind = {}
seen = []
def fake_now():
    with lock:
        st = next(stamps)
        seen.append((st, kind[threading.get_ident()]))
        return st
def run(err):
    kind[threading.get_ident()] = err
    g.oura_record_attempt(err)
g.oura_iso_now = fake_now
import os
os.makedirs(g.STATE_DIR, exist_ok=True)
try: os.unlink(g.oura_pull_meta_path())
except OSError: pass
ts = [threading.Thread(target=run, args=(None if i % 2 else "boom",)) for i in range(40)]
[t.start() for t in ts]; [t.join() for t in ts]
meta = json.load(open(g.oura_pull_meta_path()))
# The newest successful stamp and the newest attempt must both win.
want_ok = max(st for st, err in seen if err is None)
want_any = max(st for st, err in seen)
print("ok" if meta["last_success_at"] == want_ok and meta["last_attempt_at"] == want_any
      else "bad %r" % meta)
PY
)
is "concurrent attempt records keep the newest success" "$conc" "ok"

rm -f "$GTG_STATE_DIR/oura-energy.json" "$GTG_STATE_DIR/oura-pull.json"
oura_force sleep_error
curl -s -o "$TMP/body" --max-time 15 "${AUTH[@]}" "$BASE/api/oura/status"
json_ok "first pull partial: no last_success_at" "$TMP/body" \
  'd["last_attempt_status"]=="partial" and d["last_success_at"] is None and d["last_data_at"]'
: >"$GTG_OURA_STUB_MODE_FILE"

code=$(curl -s -o "$TMP/body" -w '%{http_code}' --max-time 15 \
  -X POST "${AUTH[@]}" "$BASE/api/oura/refresh" -H 'Content-Type: application/json' -d '{}')
is "oura refresh is 200" "$code" "200"
json_ok "  refresh still returns energy" "$TMP/body" 'd["ok"] is True and d["connected"] is True and d["cache"]["hit"] is False'

code=$(curl -s -o "$TMP/cb" -w '%{http_code}' --max-time 15 \
  "$BASE/oura/callback?code=good-code&state=nope")
is "callback bad state is 400" "$code" "400"

# --- Oura workouts: fill gaps, never double count ---------------------------
YDAY=$(/usr/bin/python3 -c 'import os; from datetime import date, timedelta; print((date.fromisoformat(os.environ["GTG_OURA_STUB_DAY"]) - timedelta(days=1)).isoformat())')
post_log() {
  curl -s -o /dev/null --max-time 15 -X POST "$BASE/api/log" "${AUTH[@]}" \
    -H 'Content-Type: application/json' -d "$1"
}
# Peloton logs at the start; a hand log is stamped when typed, after the walk.
post_log '{"text": "peloton cycling 30 min", "at": "'"$YDAY"' 12:01", "new": true}'
post_log '{"text": "walk 24 min", "at": "'"$YDAY"' 18:40", "new": true}'
post_log '{"text": "dead hang 30s", "at": "'"$YDAY"' 10:10"}'
before=$(rows)
wk() {
  curl -s -o "$TMP/body" -w '%{http_code}' --max-time 30 -X POST "${AUTH[@]}" \
    -H 'Content-Type: application/json' -d "$1" "$BASE/api/oura/workouts"
}
is "oura workouts dry run is 200" "$(wk '{"dry_run": true}')" "200"
json_ok "  dry run: the walk and the separate post-ride walk would import" "$TMP/body" \
  '[w["id"] for w in d["imported"]]==["w-walk", "w-after-ride"] and d["imported"][0]["text"]=="walk 30 min" and d["dry_run"] is True'
json_ok "  peloton ride and hand-logged walk are skipped as logged" "$TMP/body" \
  '(lambda s: "peloton cycling" in s["w-ride"] and "walk at" in s["w-hand"] and "this run" in s["w-walk-dup"] and "5 min" in s["w-short"])({w["id"]: w["reason"] for w in d["skipped"]})'
json_ok "  unconfirmed autodetected walk waits" "$TMP/body" \
  '[w["id"] for w in d["waiting"]]==["w-auto"]'
is "  dry run wrote nothing" "$(rows)" "$before"
is "  dry run kept no ids" "$(test -f "$GTG_STATE_DIR/oura-workouts.json" && echo yes || echo no)" "no"

is "oura workouts import is 200" "$(wk '{}')" "200"
json_ok "  imported the two uncovered walks" "$TMP/body" '[w["id"] for w in d["imported"]]==["w-walk", "w-after-ride"] and d["ok"] is True'
is "  two rows added" "$(rows)" "$((before + 2))"
is "  walk row at its start, 30 min" "$(grep -c "^${YDAY}T10:00.*walk.*1800" "$GTG_STATE_DIR/log.tsv")" "1"
is "  logged under the plain name walk" "$(awk -F'\t' -v d="${YDAY}T12:37" 'index($1, d) == 1 {print $2}' "$GTG_STATE_DIR/log.tsv")" "walk"
is "  ids file mode 600" "$(stat -f '%Lp' "$GTG_STATE_DIR/oura-workouts.json")" "600"

is "oura workouts rerun is 200" "$(wk '{}')" "200"
json_ok "  rerun imports nothing" "$TMP/body" \
  'd["imported"]==[] and any(w["id"]=="w-walk" and "already imported" in w["reason"] for w in d["skipped"])'
is "  rerun added no rows" "$(rows)" "$((before + 2))"

is "oura workouts bad days is 400" "$(wk '{"days": 99}')" "400"
/usr/bin/python3 - "$GTG_CONF_DIR/oura-tokens.json" <<'NOSCOPE'
import json, sys
p = sys.argv[1]
d = json.load(open(p))
d["scope"] = "daily"
json.dump(d, open(p, "w"))
NOSCOPE
is "oura workouts without workout scope is 409" "$(wk '{}')" "409"
json_ok "  and says to re-authorize" "$TMP/body" '"re-authorize" in d["error"]'
is "  and logged nothing" "$(rows)" "$((before + 2))"

unset GTG_OURA_API GTG_OURA_AUTH GTG_OURA_STUB_PORT GTG_OURA_STUB_DAY

# --- edit / delete / undo one row --------------------------------------------
TODAY=$(date '+%Y-%m-%d')
post_log '{"text": "bulgarian split squats x10 @ 5 lb", "new": true}'
post_log '{"text": "ring dips x7", "new": true}'
req() { # METHOD PATH [BODY]
  curl -s -o "$TMP/body" -w '%{http_code}' --max-time 15 -X "$1" "${AUTH[@]}" \
    -H 'Content-Type: application/json' ${3:+-d "$3"} "$BASE$2"
}
jq_() { /usr/bin/python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(eval(sys.argv[2]))' "$TMP/body" "$1"; }
sets_today() { curl -s --max-time 15 "${AUTH[@]}" "$BASE/api/summary?period=today" \
  | /usr/bin/python3 -c 'import json,sys,re; m=re.search(r"(\d+) set\(s\)", json.load(sys.stdin)["output"]); print(m.group(1) if m else 0)'; }

is "rows today is 200" "$(req GET "/api/log/rows?date=$TODAY")" "200"
SQ=$(jq_ '[r["id"] for r in d["rows"] if r["movement"]=="bulgarian split squats"][0]')
DIPS=$(jq_ '[r["id"] for r in d["rows"] if r["reps"]==7][0]')
json_ok "  rows carry 12-hex ids and parsed fields" "$TMP/body" \
  'all(len(r["id"])==12 for r in d["rows"]) and any(r["weight"]=="5lb" and r["reps"]==10 for r in d["rows"])'
req GET "/api/log/rows?date=$TODAY" >/dev/null
is "  ids are stable across reads" "$(jq_ '[r["id"] for r in d["rows"] if r["movement"]=="bulgarian split squats"][0]')" "$SQ"
before_sets=$(sets_today); before_rows=$(rows)

is "edit weight to bodyweight is 200" "$(req PATCH "/api/log/$SQ" '{"weight": null}')" "200"
EDIT=$(jq_ 'd["change"]'); SQ2=$(jq_ 'd["id"]')
json_ok "  before 5lb, after none" "$TMP/body" 'd["before"]["weight"]=="5lb" and d["row"]["weight"] is None and d["id"]!=d["before"]["id"]'
is "  row count unchanged" "$(rows)" "$before_rows"
is "  log row now has no weight" "$(awk -F'\t' '$2=="bulgarian split squats" && $3=="10" && $5==""' "$GTG_STATE_DIR/log.tsv" | wc -l | tr -d ' ')" "1"
is "same edit again is a no-op" "$(req PATCH "/api/log/$SQ2" '{"weight": null}')" "200"
json_ok "  and records nothing" "$TMP/body" 'd["unchanged"] is True and d["change"] is None'
is "the old id is gone" "$(req PATCH "/api/log/$SQ" '{"weight": "5 lb"}')" "404"
is "edit weight to 25 lb" "$(req PATCH "/api/log/$SQ2" '{"weight": "25 lb"}')" "200"
EDIT2=$(jq_ 'd["change"]'); SQ3=$(jq_ 'd["id"]')
json_ok "  normalized to 25lb" "$TMP/body" 'd["row"]["weight"]=="25lb"'

is "delete is 200" "$(req DELETE "/api/log/$DIPS")" "200"
DEL=$(jq_ 'd["change"]')
is "  one row fewer" "$(rows)" "$((before_rows - 1))"
is "  summary drops the set" "$(sets_today)" "$((before_sets - 1))"
is "  retired line kept for ingest" "$(grep -c $'\tring dips\t7\t' "$GTG_STATE_DIR/log-retired.tsv")" "1"
is "deleting it again is 404" "$(req DELETE "/api/log/$DIPS")" "404"

is "undo delete is 200" "$(req POST /api/log/undo "{\"change\": \"$DEL\"}")" "200"
json_ok "  restores the same row and id" "$TMP/body" 'd["row"]["reps"]==7 and d["id"]=="'"$DIPS"'"'
is "  row is back" "$(rows)" "$before_rows"
is "  summary counts it again" "$(sets_today)" "$before_sets"
is "undo the same change twice is 409" "$(req POST /api/log/undo "{\"change\": \"$DEL\"}")" "409"

is "undo the second edit is 200" "$(req POST /api/log/undo "{\"change\": \"$EDIT2\"}")" "200"
json_ok "  back to bodyweight" "$TMP/body" 'd["row"]["weight"] is None and d["id"]=="'"$SQ2"'"'
is "undo the first edit is 200" "$(req POST /api/log/undo "{\"change\": \"$EDIT\"}")" "200"
json_ok "  back to 5lb under the original id" "$TMP/body" 'd["row"]["weight"]=="5lb" and d["id"]=="'"$SQ"'"'
UNDO=$(jq_ 'd["change"]')
is "an undo can itself be undone" "$(req POST /api/log/undo "{\"change\": \"$UNDO\"}")" "200"
json_ok "  bodyweight again" "$TMP/body" 'd["row"]["weight"] is None'
is "undo of an edit whose row moved on is 409" "$(req POST /api/log/undo "{\"change\": \"$EDIT2\"}")" "409"
is "  and the log was not touched" "$(rows)" "$before_rows"

is "changes list is 200" "$(req GET '/api/log/changes?limit=10')" "200"
json_ok "  newest first, undone flagged" "$TMP/body" \
  '[c["action"] for c in d["changes"]][:2]==["undo","undo"] and any(c["change"]=="'"$DEL"'" and c["undone"] for c in d["changes"])'
is "  audit file has every change" "$(wc -l <"$GTG_STATE_DIR/log-edits.jsonl" | tr -d ' ')" "7"
is "  a same-day backup exists" "$(ls "$GTG_STATE_DIR"/log.tsv.bak-edit-* 2>/dev/null | wc -l | tr -d ' ')" "1"

# Two identical rows: each id names its own row.
TWIN=$(printf '%sT06:00:00\tplank\t\thome\t\t30' "$TODAY")
printf '%s\n%s\n' "$TWIN" "$TWIN" >>"$GTG_STATE_DIR/log.tsv"
before_rows=$((before_rows + 2))
req GET "/api/log/rows?date=$TODAY" >/dev/null
T1=$(jq_ '[r["id"] for r in d["rows"] if r["movement"]=="plank"][0]')
T2=$(jq_ '[r["id"] for r in d["rows"] if r["movement"]=="plank"][1]')
is "twins get different ids" "$([ "$T1" != "$T2" ] && echo yes)" "yes"
is "edit the second twin" "$(req PATCH "/api/log/$T2" '{"secs": 45}')" "200"
is "  the first is untouched under its id" "$(req PATCH "/api/log/$T1" '{"secs": 30}')" "200"
json_ok "  (a no-op)" "$TMP/body" 'd["unchanged"] is True'
is "  and the log has one 30s and one 45s plank" \
  "$(awk -F'\t' '$2=="plank"{print $6}' "$GTG_STATE_DIR/log.tsv" | sort | paste -sd, -)" "30,45"
is "surrogate text is 400" "$(req PATCH "/api/log/$T1" '{"movement": "\ud800"}')" "400"

is "unknown field is 400" "$(req PATCH "/api/log/$DIPS" '{"colour": "red"}')" "400"
is "bad weight is 400" "$(req PATCH "/api/log/$DIPS" '{"weight": "heavy"}')" "400"
is "bad time is 400" "$(req PATCH "/api/log/$DIPS" '{"at": "2026-02-31T10:00:00"}')" "400"
is "tab in movement is 400" "$(req PATCH "/api/log/$DIPS" '{"movement": "a\tb"}')" "400"
is "empty edit is 400" "$(req PATCH "/api/log/$DIPS" '{}')" "400"
is "malformed id is 404" "$(req DELETE '/api/log/nope')" "404"
is "unknown id is 404" "$(req DELETE '/api/log/0123456789ab')" "404"
is "undo without change is 400" "$(req POST /api/log/undo '{}')" "400"
is "undo of unknown change is 404" "$(req POST /api/log/undo '{"change": "ffffffffffff"}')" "404"
is "rows bad days is 400" "$(req GET '/api/log/rows?days=0')" "400"
code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 15 -X DELETE "$BASE/api/log/$DIPS")
is "delete without bearer is 401" "$code" "401"
code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 15 -X PATCH -H 'Authorization: Bearer wrong' \
  -H 'Content-Type: application/json' -d '{"reps": 1}' "$BASE/api/log/$DIPS")
is "edit with a wrong bearer is 401" "$code" "401"
code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 15 "$BASE/api/log/rows")
is "rows without bearer is 401" "$code" "401"
is "  and nothing changed" "$(rows)" "$before_rows"

before=$(rows)
code=$(curl -s -o "$TMP/body" -w '%{http_code}' --max-time 15 \
  -X POST "$BASE/api/log" "${AUTH[@]}" -H 'Content-Type: application/json' \
  -d 'not json')
is "bad json is 400" "$code" "400"
is "  and it logged nothing" "$(rows)" "$before"

/usr/bin/python3 -c 'import sys; sys.stdout.write("x" * 70000)' >"$TMP/big"
code=$(curl -s -o "$TMP/body" -w '%{http_code}' --max-time 15 \
  -X POST "$BASE/api/log" "${AUTH[@]}" -H 'Content-Type: application/json' \
  -H 'Expect:' --data-binary @"$TMP/big" || true)
is "body over 64KB is 413" "$code" "413"
is "  and it logged nothing" "$(rows)" "$before"

if [ "$fail" -ne 0 ]; then
  echo "-- server stderr --" >&2
  cat "$TMP/server.err" >&2
fi

mutated=0
while IFS="$(printf '\t')" read -r f want; do
  now=$(md5 -q "$f" 2>/dev/null || echo ABSENT)
  [ "$now" = "$want" ] || { mutated=$((mutated + 1)); echo "         MUTATED: $f"; }
done <"$LIVE"
is "live log, page, plan, token, key, oura and cache unchanged" "$mutated" "0"

printf '\nserver: %d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
