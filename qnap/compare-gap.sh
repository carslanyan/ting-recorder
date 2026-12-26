#!/bin/sh
# Compare one minute around an ISO timestamp on a single-sensor QNAP deployment.
set -eu
PATH="$PATH:/share/CACHEDEV1_DATA/.qpkg/container-station/bin"
export PATH
[ "$#" = 1 ] || { echo "Usage: sh compare-gap.sh YYYY-MM-DDTHH:MM:SS-05:00"; exit 1; }
for name in ting-recorder ting-dashboard; do
    docker exec -i "$name" python - "$name" "$1" <<'PY'
import datetime as dt, sqlite3, json, sys
name, when = sys.argv[1:]
date = dt.datetime.fromisoformat(when)
if date.tzinfo is None:
    sys.exit("Include the UTC offset in the timestamp")
def fmt(t):
    return dt.datetime.fromtimestamp(t,date.tzinfo).isoformat(timespec="milliseconds").split("T")[1][:12] if t is not None else "open"
anchor=int(date.timestamp())
lo=anchor-anchor%5-15
hi=lo+75
a,b=lo-90,hi+90
db=sqlite3.connect("file:/data/ting.db?mode=ro",uri=True,timeout=5)
db.execute("BEGIN")
print(name, date.isoformat())
if name=="ting-recorder":
    sensor=db.execute("SELECT serial FROM samples ORDER BY serial LIMIT 1").fetchone()
    if not sensor: sys.exit("No raw samples")
    counts=dict((k,(v,f)) for k,v,f in db.execute(
        "SELECT (ts_ms/5000)*5 AS k,count(voltage),count(frequency) FROM samples "
        "WHERE serial=? AND ts_ms>=? AND ts_ms<? GROUP BY k ORDER BY k",
        (sensor[0],lo*1000,hi*1000)))
    sessions=db.execute("SELECT ts_ms,kind,detail FROM sessions WHERE ts_ms BETWEEN ? AND ? ORDER BY ts_ms",(a*1000,b*1000)).fetchall()
    print("Session changes:",len(sessions))
    for t,kind,detail in sessions:
        print(fmt(t/1000),kind,json.loads(detail or "{}").get("reason",""))
    for start,end,kind in db.execute("SELECT start_ms,end_ms,kind FROM events WHERE start_ms<=? AND end_ms>=?",(hi*1000,lo*1000)):
        print("Recorder inference:",kind,fmt(start/1000),fmt(end/1000))
    for t,kind in db.execute("SELECT ts_ms,event_type FROM notifications WHERE ts_ms BETWEEN ? AND ?",(a*1000,b*1000)):
        print("Ting alert:",fmt(t/1000),kind)
else:
    counts={t:(n,f) for t,n,f in db.execute("SELECT ts,n,frequency_n FROM voltage WHERE ts>=? AND ts<?",(lo,hi))}
    if db.execute("SELECT 1 FROM sqlite_master WHERE name='sample_gaps'").fetchone():
        for start,end in db.execute("SELECT last_ts,first_ts FROM sample_gaps WHERE last_ts<=? AND (first_ts IS NULL OR first_ts>=?)",(hi,lo)):
            print("Dashboard gap:",fmt(start),fmt(end))
print("5s starting   Voltage  Frequency")
for t in range(lo,hi,5):
    v,f=counts.get(t,("-","-"))
    print(f"{fmt(t)}  {v:>6}  {f:>9}")
print()
PY
done
