#!/usr/bin/env python3
"""Compare a Relay health report with Intervals.icu, ride by ride.

usage: compare_health.py <health-report.json> <Secrets.xcconfig> <days> [bundle id prefix, default emtb.Relay]

The report comes from Relay's debug autopilot (-relay-export-health). Pass another app's bundle ID
to check that app's copies against the same data. Exits 1 when a ride is missing or differs.
"""
import base64, datetime as dt, json, re, sys, urllib.error, urllib.request

report_path, secrets_path, days = sys.argv[1], sys.argv[2], int(sys.argv[3])
bundle = sys.argv[4] if len(sys.argv) > 4 else "emtb.Relay"
secrets = dict(re.findall(r"^(INTERVALS_\w+)\s*=\s*(\S+)", open(secrets_path).read(), re.M))
auth = base64.b64encode(f"API_KEY:{secrets['INTERVALS_API_KEY']}".encode()).decode()


def get(path):
    request = urllib.request.Request("https://intervals.icu/api/v1/" + path, headers={
        "Authorization": "Basic " + auth, "User-Agent": "relay-verify"})  # Python's own user agent gets a 403.
    return json.load(urllib.request.urlopen(request, timeout=60))


def parse(date):
    return dt.datetime.fromisoformat(date.replace("Z", "+00:00"))


def present(stream, low, high):
    return [v for v in stream or [] if v is not None and low <= v <= high]


now = dt.datetime.now(dt.timezone.utc)
since = now - dt.timedelta(days=days)
workouts = [w for w in json.load(open(report_path)) if w["bundleID"].startswith(bundle)]
activities = [
    a for a in get(f"athlete/{secrets['INTERVALS_ATHLETE_ID']}/activities?oldest={since.date()}")
    if a.get("type") and not a.get("_note") and a.get("source") != "STRAVA"
    and not (a.get("device_name") or "").startswith("Watch") and parse(a["start_date"]) > since
]
failures = 0
for a in activities:
    start = parse(a["start_date"])
    copies = [w for w in workouts if abs((parse(w["start"]) - start).total_seconds()) <= 300]
    title = f"{start:%Y-%m-%d %H:%M} {a['type']}"
    if len(copies) != 1:
        failures += 1
        print(f"FAIL {title}: {len(copies)} copies in Health")
        continue
    w, linked = copies[0], copies[0]["linked"]
    items = get(f"activity/{a['id']}/streams?types=time,heartrate,watts,cadence,velocity_smooth,distance,latlng")
    streams = {s["type"]: s for s in items}
    data = {k: s.get("data") for k, s in streams.items()}
    problems = []

    def check(label, actual, expected, tolerance):
        if expected and (actual is None or abs(actual - expected) > tolerance * abs(expected)):
            problems.append(f"{label} {actual} (expected {expected:.1f})")

    for label, key, low, high in [("Heart rate", "heartrate", 1, 300), ("Cycling power", "watts", 0, 3000),
                                  ("Cycling cadence", "cadence", 1, 300), ("Cycling speed", "velocity_smooth", 0, 50)]:
        values = present(data.get(key), low, high)
        if values:
            stats = linked.get(label) or {}
            check(label + " points", stats.get("points"), len(values), 0.01)
            check(label + " mean", stats.get("mean"), sum(values) / len(values), 0.01)
    check("distance", (linked.get("Distance (cycling)") or {}).get("sum"), a.get("distance"), 0.02)
    check("energy", (linked.get("Active energy") or {}).get("sum"), a.get("calories"), 0.02)
    time = data.get("time") or []
    paused = sum(b - a for a, b in zip(time, time[1:]) if b - a >= 10)
    check("duration", w["duration"], a["elapsed_time"] - paused, 0.01)
    indoor = a.get("trainer") or a["type"].startswith("Virtual")
    points = 0 if indoor else len([1 for v in (data.get("latlng") or []) if v is not None])
    check("route points", w["routePoints"], points, 0.02)
    if indoor and w["routePoints"]:
        problems.append("indoor ride has a route")
    failures += bool(problems)
    print(f"{'FAIL' if problems else 'ok  '} {title}, {len(time)} s, {paused} s paused"
          + "".join("\n       " + p for p in problems))
print(f"{len(activities) - failures} of {len(activities)} match")
sys.exit(1 if failures or not activities else 0)
