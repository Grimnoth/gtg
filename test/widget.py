#!/usr/bin/python3
"""Tests for bin/gtg-widget-snapshot. Never touches the network or live state."""
import importlib.machinery
import importlib.util
import io
import json
import os
import sys
import tempfile
import time

os.environ["TZ"] = "America/New_York"
time.tzset()
REPO = os.path.dirname(os.path.dirname(os.path.realpath(__file__)))
scratch = tempfile.mkdtemp(prefix="gtg-widget-test.")
os.environ["GTG_CONF_DIR"] = os.path.join(scratch, "conf")
os.environ["GTG_STATE_DIR"] = os.path.join(scratch, "state")
os.environ["GTG_WIDGET_APP"] = os.path.join(scratch, "NoSuch.app")
os.makedirs(os.environ["GTG_CONF_DIR"])
loader = importlib.machinery.SourceFileLoader("snap", os.path.join(REPO, "bin/gtg-widget-snapshot"))
spec = importlib.util.spec_from_loader("snap", loader)
snap = importlib.util.module_from_spec(spec)
loader.exec_module(snap)

passed = failed = 0


def is_(name, got, want):
    global passed, failed
    if got == want:
        passed += 1
        print("  ok   " + name)
    else:
        failed += 1
        print("  FAIL %s\n         got:  %r\n         want: %r" % (name, got, want))


def at(s):
    return int(time.mktime(time.strptime(s, "%Y-%m-%d %H:%M")))


def hm(e):
    return time.strftime("%Y-%m-%d %H:%M", time.localtime(e))


TODAY = ("  14:20  peloton walking 20 min\n  14:27  dead hang 40s\n  14:42  dead hang 32s\n\n"
         "  09 10 11 12 13 14 15 16 17 18 19 20 \n   .  .  .  .  .  #  .  .  -  -  -  - \n\n"
         "3 set(s), 1272s today, in 1 of 8 waking hours so far\n")
WEEK = ("2026-11-22  ##             2\n2026-11-23  #####          5\n2026-11-24                 0\n"
        "2026-11-25                 0\n2026-11-26                 0\n2026-11-27  ##             2\n"
        "2026-11-28  ###            3\n")
STATUS = "where: home\npick: ring crunches x12\n\n" + TODAY
PAUSED_STATUS = "where: away\npick: push-ups x10\npaused: Sat 28 Nov 18:00 (sick)\n\n" + TODAY

print("== parsing the hub's text ==")
t = snap.parse_today(TODAY)
is_("three sets with times", [(s["time"], s["text"]) for s in t["sets"]],
    [("14:20", "peloton walking 20 min"), ("14:27", "dead hang 40s"), ("14:42", "dead hang 32s")])
is_("strip covers 09-20", [c["hour"] for c in t["strip"]], list(range(9, 21)))
is_("strip marks", "".join(c["mark"] for c in t["strip"]), ".....#..----")
is_("tally", t["tally"], {"sets": 3, "hours_hit": 1, "hours_so_far": 8})
sk = snap.parse_today("  10:05  pull-ups x5  (skipped)\n\n  09 10 \n   .  . \n\n"
                      "1 set(s) today, in 0 of 2 waking hours so far\n")
is_("a skipped row is flagged and its text kept clean", (sk["sets"][0]["text"], sk["sets"][0]["skipped"]),
    ("pull-ups x5", True))
empty = snap.parse_today("  nothing yet today\n")
is_("nothing yet today parses to no sets", (empty["sets"], empty["strip"]), ([], []))
paused = snap.parse_today("nudges are off until Sat 28 Nov 18:00 (sick)\n\n" + TODAY)
is_("a pause banner above today does not become a set", len(paused["sets"]), 3)
is_("week: seven days", [d["count"] for d in snap.parse_days(WEEK)], [2, 5, 0, 0, 0, 2, 3])
is_("history's '.' and skip note parse", snap.parse_days("2026-11-24                       .\n"
    "2026-11-25  #                    1  (2 skipped)\n"), [{"date": "2026-11-24", "count": 0},
                                                         {"date": "2026-11-25", "count": 1}])
is_("status", snap.parse_status(STATUS), {"where": "home", "pick": "ring crunches x12", "paused": None})
is_("status paused", snap.parse_status(PAUSED_STATUS)["paused"], "Sat 28 Nov 18:00 (sick)")

print("== plan/next ==")
is_("no plan is no suggestion", snap.plan_suggestion({"ok": True, "plan": None, "slot": None, "items": []}), None)
p = snap.plan_suggestion({"ok": True, "slot": "2026-11-28T15", "why": "Stay submax", "note": "easy",
                          "items": [{"movement": "Push-Ups", "reps": 15},
                                    {"movement": "kettlebell back stretch", "seconds": 30}]})
is_("plan slot to text", (p["hour"], p["text"], p["why"]),
    (15, "Push-Ups x15 and kettlebell back stretch 30s", "Stay submax"))
is_("a malformed slot is ignored", snap.plan_suggestion({"slot": "tomorrow", "items": []}), None)

print("== next window: the nudge's own rules ==")
W = lambda now, last=0, ps=0, ws=9, we=21: [hm(e) for e in snap.windows(at(now), at(last) if last else 0, ws, we, 2400, ps, 3)]
is_("no recent nudge: the next :20/:50", W("2026-11-28 16:28"), ["2026-11-28 16:50", "2026-11-28 17:20", "2026-11-28 17:50"])
is_("on the minute counts", W("2026-11-28 16:50")[0], "2026-11-28 16:50")
is_("debounce: answered 16:20 skips 16:50 (40 min)", W("2026-11-28 16:30", "2026-11-28 16:20")[0], "2026-11-28 17:20")
is_("debounce: answered 16:05 still allows 16:50", W("2026-11-28 16:30", "2026-11-28 16:05")[0], "2026-11-28 16:50")
is_("WAKE_END exclusive: 20:50 is the last", W("2026-11-28 20:30"), ["2026-11-28 20:50", "2026-11-29 09:20", "2026-11-29 09:50"])
is_("after hours rolls to tomorrow's 9:20", W("2026-11-28 22:10")[0], "2026-11-29 09:20")
is_("before WAKE_START: 9:20 first, never 9:00 or earlier", W("2026-11-28 06:00")[0], "2026-11-28 09:20")
is_("a pause pushes the window past its end", [hm(e) for e in snap.windows(at("2026-11-28 16:00"), 0, 9, 21, 2400, at("2026-11-28 18:00"), 1)], ["2026-11-28 18:20"])
is_("custom WAKE from plan.txt", W("2026-11-28 06:00", ws=7, we=8), ["2026-11-28 07:20", "2026-11-28 07:50", "2026-11-29 07:20"])
dst = [hm(e) for e in snap.windows(at("2026-03-08 00:30"), 0, 1, 4, 2400, 0, 6)]
is_("spring-forward: no 02:xx, no duplicates, ascending", dst,
    ["2026-03-08 01:20", "2026-03-08 01:50", "2026-03-08 03:20", "2026-03-08 03:50",
     "2026-03-09 01:20", "2026-03-09 01:50"])
fb = snap.windows(at("2026-11-01 00:30"), 0, 1, 2, 2400, 0, 4)
is_("fall-back: both 01:20s and both 01:50s, in time order",
    ([hm(e) for e in fb], fb == sorted(fb), len(set(fb))),
    (["2026-11-01 01:20", "2026-11-01 01:50", "2026-11-01 01:20", "2026-11-01 01:50"], True, 4))
is_("DEBOUNCE_SECS comes from gtg-lib.sh", snap.debounce_secs(), 2400)

print("== pause ==")
is_("hub pause text to epoch", hm(snap.pause_epoch("Sat 28 Nov 18:00 (sick)", at("2026-11-28 16:00"))), "2026-11-28 18:00")
is_("year rolls over at New Year", hm(snap.pause_epoch("Fri 1 Jan 09:00", at("2026-12-31 20:00"))), "2027-01-01 09:00")
is_("garbage is no pause", snap.pause_epoch("soon", at("2026-11-28 16:00")), 0)

print("== assembling ==")
RAW = {"today": {"ok": True, "output": TODAY}, "week": {"ok": True, "output": WEEK},
       "status": {"ok": True, "output": STATUS},
       "plan_next": {"ok": True, "plan": None, "slot": None, "items": [], "why": "", "note": ""}}
got = {k: snap.parse_section(k, v) for k, v in RAW.items()}
now = at("2026-11-28 16:28")
s = snap.build(now, got, [], None, 0, 0, 9, 21, 2400)
is_("snapshot fields", (s["version"], s["hub_ok"], s["pick"], s["where"], s["plan_next"], hm(s["next_window"])),
    (1, True, "ring crunches x12", "home", None, "2026-11-28 16:50"))
is_("today is dated", s["today"]["date"], "2026-11-28")
fail = snap.build(now + 60, {}, ["today: URLError"], s, 0, 0, 9, 21, 2400)
is_("a failed read keeps the last good data and says so",
    (fail["hub_ok"], fail["today"]["tally"]["sets"], fail["data_at"], fail["error"]),
    (False, 3, now, "today: URLError"))
tomorrow = snap.build(at("2026-11-29 08:00"), {}, ["x"], s, 0, 0, 9, 21, 2400)
is_("yesterday's sets are never shown as today", (tomorrow["today"]["date"], tomorrow["today"]["sets"]),
    ("2026-11-29", []))
is_("only volatile fields differ between two same-data runs",
    snap.stable(s) == snap.stable(snap.build(now + 30, got, [], s, 0, 0, 9, 21, 2400)), True)
is_("a new set is a change", snap.stable(s) == snap.stable(snap.build(
    now, dict(got, today=snap.parse_today("  16:30  pull-ups x5\n" + TODAY)), [], s, 0, 0, 9, 21, 2400)), False)
is_("a window passing is not a change", snap.stable(s) == snap.stable(snap.build(
    at("2026-11-28 16:55"), got, [], s, 0, 0, 9, 21, 2400)), True)
part = snap.build(now + 600, {"plan_next": None}, ["today: URLError"], s, 0, 0, 9, 21, 2400)
is_("one healthy endpoint does not refresh data_at", part["data_at"], now)
ps = snap.build(at("2026-11-28 16:00"), dict(got, status=snap.parse_status(PAUSED_STATUS)), [], None, 0, 0, 9, 21, 2400)
is_("a hub pause holds the next window past its end", (ps["paused"], hm(ps["next_window"])),
    ("Sat 28 Nov 18:00 (sick)", "2026-11-28 18:20"))
ex = snap.build(at("2026-11-28 19:00"), dict(got, status=snap.parse_status(PAUSED_STATUS)), [], None, 0, 0, 9, 21, 2400)
is_("an expired hub pause is not shown", (ex["paused"], hm(ex["next_window"])), (None, "2026-11-28 19:20"))
mid = snap.build(at("2026-11-29 00:00") + 5, got, [], None, 0, 0, 9, 21, 2400)
is_("today is labeled with the hub's date, not the Mac's", mid["today"]["date"], "2026-11-28")
is_("an empty log is an empty week, not a failure", snap.parse_section("week", {"ok": True, "output": "nothing logged yet\n"}), [])
res = snap.build(at("2026-11-28 16:00"), got, [], None, 0, at("2026-11-28 18:00"), 9, 21, 2400)
is_("hub says not paused: a stale local mirror does not hold the window", hm(res["next_window"]), "2026-11-28 16:20")
nost = snap.build(at("2026-11-28 16:00"), {}, ["status: URLError"], None, 0, at("2026-11-28 18:00"), 9, 21, 2400)
is_("status unreachable: the local mirror's pause still counts", hm(nost["next_window"]), "2026-11-28 18:20")
try:
    snap.parse_section("status", {"ok": True, "output": ""})
    is_("an empty status is rejected, not read as a resume", "accepted", "raised")
except ValueError:
    is_("an empty status is rejected, not read as a resume", "raised", "raised")
print("== malformed hub replies keep the last good section ==")
for name, body in [("null output", {"ok": True, "output": None}), ("not ok", {"ok": False, "output": ""}),
                   ("not a dict", ["x"])]:
    try:
        snap.parse_section("today", body)
        is_("rejects " + name, "accepted", "raised")
    except Exception:
        is_("rejects " + name, "raised", "raised")

print("== the hub is only ever read ==")
seen = []


class Resp(io.BytesIO):
    def __enter__(self):
        return self

    def __exit__(self, *a):
        return False


def opener(req, timeout=0):
    seen.append((req.get_method(), req.full_url, req.get_header("Authorization")))
    return Resp(json.dumps({"ok": True, "output": WEEK}).encode())


snap.fetch("https://hub.example/gtg/", "TESTTOKEN", opener=opener)
is_("four GETs, nothing else", sorted(m for m, _u, _a in seen), ["GET"] * 4)
is_("never /api/route", any("/api/route" in u for _m, u, _a in seen), False)
is_("bearer sent", all(a == "Bearer TESTTOKEN" for _m, _u, a in seen), True)


def boom(req, timeout=0):
    raise OSError("Authorization: Bearer TESTTOKEN leaked?")


_g, errs = snap.fetch("https://hub.example/gtg", "TESTTOKEN", opener=boom)
is_("errors never carry exception text (no token echo)", any("TESTTOKEN" in e for e in errs), False)

import urllib.error
redirected = []


def redirect_server():
    """A local server that 302s to /api/route; the helper must not follow."""
    import http.server, threading

    class H(http.server.BaseHTTPRequestHandler):
        def do_GET(self):
            redirected.append((self.path, self.headers.get("Authorization")))
            self.send_response(302)
            self.send_header("Location", "/gtg/api/route")
            self.end_headers()

        def log_message(self, *a):
            pass

    srv = http.server.HTTPServer(("127.0.0.1", 0), H)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    return srv


srv = redirect_server()
_g, errs = snap.fetch("http://127.0.0.1:%d/gtg" % srv.server_port, "TESTTOKEN")
srv.shutdown()
is_("a redirect is refused, not followed", ([p for p, _a in redirected if "route" in p], len(errs)), ([], 4))

print("== writing ==")
out = os.path.join(scratch, "state/widget/snapshot.json")
snap.write_atomic(s, out)
is_("written file round-trips", json.load(open(out))["pick"], "ring crunches x12")
is_("world-readable for the sandboxed widget", oct(os.stat(out).st_mode & 0o777), "0o644")
is_("no temp files left", [f for f in os.listdir(os.path.dirname(out)) if f.startswith(".")], [])
is_("no token in the snapshot", "TESTTOKEN" in open(out).read(), False)

with open(os.path.join(os.environ["GTG_CONF_DIR"], "plan.txt"), "w") as fh:
    fh.write("WAKE_START=9\nWAKE_END=21\n")
rc = snap.main(["--no-reload"])
written = json.load(open(os.path.join(os.environ["GTG_STATE_DIR"], "widget/snapshot.json")))
is_("no HUB_URL/token: still writes, flagged", (rc, written["hub_ok"], written["error"]),
    (0, False, "no HUB_URL or token"))
is_("missing host app is not an error", snap.reload_widget(), "no host app")

print("\n%d passed, %d failed" % (passed, failed))
sys.exit(1 if failed else 0)
