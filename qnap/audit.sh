#!/bin/sh
# Run from the QNAP over SSH. Pass the verified dashboard snapshot basename.
set -eu
case "${1:-}" in dashboard-*.db) ;; *) echo "Expected dashboard-<timestamp>.db"; exit 1;; esac
case "$1" in *[!a-z0-9.-]*) exit 1;; esac
cd /share/Container/ting-recorder
root=$(pwd -P)
[ -f "archive/$1" ] && [ -f data/ting.db ] || { echo "Missing snapshot or Recorder database"; exit 1; }
image=$(docker inspect -f '{{.Image}}' ting-recorder)
docker run --rm -i --network none --read-only --cap-drop ALL --security-opt no-new-privileges:true \
    --tmpfs /tmp:rw,nosuid,nodev,noexec,mode=1777,size=128m \
    --mount "type=bind,source=$root/archive/$1,target=/snapshot.db,readonly" \
    --mount "type=bind,source=$root/data,target=/data,readonly" \
    --entrypoint python "$image" - <<'PY'
import sqlite3, math, time, sys
from datetime import datetime
from zoneinfo import ZoneInfo
from itertools import groupby

def read(path):
    db=sqlite3.connect("file:"+path+"?mode=ro",uri=True,timeout=20)
    db.row_factory=sqlite3.Row
    db.execute("PRAGMA query_only=ON")
    db.execute("BEGIN")
    if db.execute("PRAGMA quick_check").fetchone()[0]!="ok":
        sys.exit("Database integrity check failed")
    return db

def stamp(ts):
    return datetime.fromtimestamp(ts,ZoneInfo("America/New_York")).isoformat(timespec="milliseconds")

def expected(rows):
    n=sum(r['n'] for r in rows)
    def avg(key):
        return math.fsum(r[key]*r['n'] for r in rows)/n
    def quality(key,scale=1):
        count=sum(r[key+'_n'] for r in rows)
        return math.fsum(r[key+'_total'] for r in rows)/count/scale if count else None
    freq=[r for r in rows if r['frequency_n']]
    inside=0
    for r in rows:
        if 114<=r['v_min']<=r['v_max']<=126:
            inside+=r['n']
        elif r['v_max']>=114 and r['v_min']<=126:
            inside=None
            break
    return dict(n=n,v_min=min(r['v_min'] for r in rows),v_max=max(r['v_max'] for r in rows),
        v_avg=avg('v_avg'),in_range=inside,hifi_min=None,hifi_max=max(r['peak_max'] for r in rows),
        hifi_avg=avg('peak_avg'),f_min=min((r['frequency_min'] for r in freq),default=None),
        f_max=max((r['frequency_max'] for r in freq),default=None),f_avg=quality('frequency'),
        thd=quality('thd',100))

src=read('/snapshot.db')
dst=read('/data/ting.db')
print('SQLite quick checks passed')
(serial,),=src.execute("SELECT DISTINCT station FROM voltage")
first,last=dst.execute("SELECT min(ts_ms),max(ts_ms) FROM samples WHERE serial=? AND voltage IS NOT NULL",(serial,)).fetchone()
if first is None: sys.exit("No matching live voltage samples")
cut=first//60000*60
actual={r['minute_ms']:r for r in dst.execute("SELECT * FROM minutes WHERE serial=? AND minute_ms<?",(serial,cut*1000))}
old=src.execute("SELECT * FROM voltage WHERE station=? AND ts<? AND n>0 ORDER BY ts",(serial,cut))
seen=set()
missing=bad=before=after=gaps=0
previous=None
for key,group in groupby(old,lambda r:r['ts']//60*60000):
    rows=list(group)
    for r in rows:
        if previous is not None and r['ts']-previous>5:
            gaps+=1
            if gaps<=3: print('Source bucket gap between',stamp(previous),stamp(r['ts']))
        previous=r['ts']
    exp=expected(rows)
    seen.add(key)
    before+=exp['n']
    if key not in actual:
        missing+=1
        if missing<=3: print('Missing minute',stamp(key/1000))
        continue
    got=actual[key]
    after+=got['n']
    diff=[k for k,v in exp.items() if got[k]!=v and not (
        v is not None and got[k] is not None and math.isclose(got[k],v,rel_tol=1e-10,abs_tol=1e-10))]
    if diff:
        bad+=1
        if bad<=3: print('Different fields',stamp(key/1000),','.join(diff))
extra=len(actual.keys()-seen)
print('Eligible minutes',len(seen),'missing',missing,'unexpected',extra,'mismatched',bad)
print('Voltage observations represented: source',before,'Recorder',after)
print('Pre-existing source bucket gaps (>5 s):',gaps)
print('Last imported bucket starts',stamp(previous) if previous is not None else 'none')
print('First native voltage',stamp(first/1000),'latest',stamp(last/1000))
print('Latest voltage age (s)',round(time.time()-last/1000,1))
full,partial=src.execute("""SELECT coalesce(sum(CASE WHEN (ts+5)*1000<=? THEN n ELSE 0 END),0),
 coalesce(sum(CASE WHEN ts*1000<? AND (ts+5)*1000>? THEN n ELSE 0 END),0)
 FROM voltage WHERE station=? AND ts>=? AND ts<?""",(first,first,first,serial,cut,cut+60)).fetchone()
print('First live minute: seconds before first sample',round(first/1000-cut,3))
print('Old observations in wholly skipped buckets:',full,'in overlapping bucket (uncertain):',partial)
if previous is not None and cut-previous>5: print('Source history ends early by seconds:',cut-previous-5)
prev=None
interruptions=0
for ts, in dst.execute("SELECT ts_ms FROM samples WHERE serial=? AND voltage IS NOT NULL ORDER BY ts_ms",(serial,)):
    if prev is not None and ts-prev>1000:
        interruptions+=1
        if interruptions<=3: print('Live voltage interval >1 s',stamp(prev/1000),stamp(ts/1000))
    prev=ts
print('Live voltage intervals >1 s:',interruptions)
if not seen or missing or bad or extra or before!=after:
    sys.exit("REVIEW: historical comparison failed")
print("PASS: eligible historical minute summaries match. Review cutover and gaps separately.")
PY
