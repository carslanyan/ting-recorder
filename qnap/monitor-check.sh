#!/bin/sh
# QNAP, single sensor, installed with qnap/install.sh. Never reboots the host.
set -eu
umask 077
PATH="$PATH:/share/CACHEDEV1_DATA/.qpkg/container-station/bin"
export PATH
cd /share/Container/ting-recorder
root=$(pwd -P)
tmp=$(mktemp -d /tmp/rec-check.XXXXXX)
export DOCKER_CONFIG="$tmp"
trap 'rm -rf "$tmp"' EXIT
rec=ting-recorder
fail(){ echo "$*" >&2; exit 1; }
docker info >/dev/null || fail "Container Station is unavailable"
probe=$(cat <<'PY'
import sqlite3, ssl, time, json, urllib.request, sys
tls=ssl.create_default_context(cafile="/run/secrets/ting/server.crt")
with urllib.request.urlopen("https://127.0.0.1:3004/health",context=tls,timeout=4) as response:
    if json.load(response).get("ok") is not True:
        sys.exit("HTTPS health check failed")
db=sqlite3.connect("file:/data/ting.db?mode=ro",uri=True,timeout=3)
db.execute("BEGIN")
row=db.execute("SELECT serial FROM samples ORDER BY serial LIMIT 1").fetchone()
if not row:
    sys.exit("Waiting for voltage")
now=int(time.time()*1000)
def latest(table,col):
    r=db.execute(f"SELECT ts_ms FROM {table} WHERE serial=? AND ts_ms BETWEEN ? AND ? AND {col} IS NOT NULL ORDER BY ts_ms DESC LIMIT 1",(row[0],now-3600000,now+5000)).fetchone()
    return r[0] if r else 0
v,f,t=latest("samples","voltage"),latest("samples","frequency"),latest("thd","tavg")
print("Voltage / frequency / THD age in seconds:",*(round((now-x)/1000) if x else "missing" for x in (v,f,t)),file=sys.stderr)
if now-v>90000 or now-f>90000 or now-t>180000:
    sys.exit("Stale telemetry")
if len(sys.argv)>1:
    old=int(sys.argv[1])
    if old:
        if not db.execute("SELECT 1 FROM samples WHERE serial=? AND ts_ms=? AND voltage IS NOT NULL",(row[0],old)).fetchone():
            sys.exit("Pre-test voltage sample missing")
        if min(v,f,t)<=old:
            sys.exit("Waiting for all streams to advance")
        print("Previous voltage sample retained and all three streams advanced",file=sys.stderr)
    print(v)
PY
)
health="python -c '$probe'"
state(){
    docker inspect -f '{{.State.Status}} {{.HostConfig.RestartPolicy.Name}} {{if .State.Health}}{{.State.Health.Status}}{{else}}unchecked{{end}}' "$1"
}
sample(){
    docker exec "$rec" python -c "$probe" "$1"
}
dashboard(){
    docker exec -i ting-dashboard python - "$1" <<'PY'
import json, sqlite3, sys, time, urllib.request
with urllib.request.urlopen("http://127.0.0.1:8097/healthz",timeout=4) as r:
    if json.load(r).get("auth")!="signed_in": sys.exit("Dashboard signed out")
db=sqlite3.connect("file:/data/ting.db?mode=ro",uri=True)
last=db.execute("SELECT max(ts) FROM voltage").fetchone()[0]
old=int(sys.argv[1])
if not last or not -5<=time.time()-last<=90: sys.exit("Dashboard voltage stale")
if old and (last<=old or not db.execute("SELECT 1 FROM voltage WHERE ts=?",(old,)).fetchone()):
    sys.exit("Dashboard prior bucket missing or no new data")
print(last)
PY
}
# Single-sensor raw voltage only. Completed intervals, not estimated lost samples.
gaps(){
    docker exec -i "$rec" python - "$1" "$2" <<'PY'
from datetime import datetime
from zoneinfo import ZoneInfo
import heapq, sqlite3, sys, time

mode, value = sys.argv[1:]
zone = ZoneInfo("America/New_York")
def fmt(ms):
    return datetime.fromtimestamp(ms / 1000, zone).isoformat(sep=" ", timespec="milliseconds")

end = int(time.time()*1000)
if mode == "after":
    start = int(value)
    label = "since saved baseline"
else:
    if not value.isdecimal() or not 1 <= int(value) <= 168:
        sys.exit("Specify 1 to 168 whole hours")
    start = end - int(value)*3600000
    label = f"last {value} h"

db = sqlite3.connect("file:/data/ting.db?mode=ro", uri=True, timeout=5)
db.execute("BEGIN")
sensor = db.execute("SELECT serial FROM samples ORDER BY serial LIMIT 1").fetchone()
if not sensor:
    sys.exit("No raw samples available")
# The primary key is (serial, ts_ms). Scan only the requested time range.
previous = db.execute(
    "SELECT ts_ms FROM samples WHERE serial=? AND ts_ms<=? AND voltage IS NOT NULL "
    "ORDER BY ts_ms DESC LIMIT 1", (sensor[0],start)).fetchone()
last = previous[0] if previous else None
first = last if last == start else None
count = total = 0
largest = []
for (ts,) in db.execute(
    "SELECT ts_ms FROM samples WHERE serial=? AND ts_ms>? AND ts_ms<=? "
    "AND voltage IS NOT NULL ORDER BY ts_ms", (sensor[0],start,end)):
    if first is None:
        first = ts
    if last is not None and ts-last > 2000:
        count += 1
        total += ts-max(last,start)
        heapq.heappush(largest,(ts-last,last,ts))
        if len(largest)>20:
            heapq.heappop(largest)
    last = ts
db.close()
print(f"Voltage intervals >2 s ending in window ({label}, Eastern time)")
print("Window:",fmt(start),"to",fmt(end))
if first is None:
    sys.exit("No raw voltage in window. Coverage unknown.")
if previous is None:
    print("Partial coverage. First available raw reading:",fmt(first))
for delta,a,b in sorted(largest,reverse=True):
    print(fmt(a),"->",fmt(b),f"{delta/1000:.3f} s", "(crosses window start)" if a<start else "")
if count>20:
    print("Showing 20 longest intervals")
print(f"Completed gaps: {count} | combined time within window: {total/1000:.3f} s ({total/60000:.2f} min)")
print(f"Last voltage age: {(end-last)/1000:.1f} s (excluded from total)")
if end-last>2000:
    print("No newer sample yet. Stream delivery may lag.")
PY
}
baseline=.reboot-baseline
case "${1:-status}" in
  gaps) gaps hours "${2-24}" ;;
  status|before|after)
    mode=${1:-status}
    docker ps -a --format '{{.Names}}' | while read -r n; do
      printf '%s  %s\n' "$n" "$(state "$n")"
    done
    boot=$(cat /proc/sys/kernel/random/boot_id)
    prev=0
    old=0
    if [ "$mode" = after ]; then
      [ -s "$baseline" ] || fail "Run before prior to reboot"
      read -r prior prev old < "$baseline"
      [ "$boot" != "$prior" ] || fail "Same NAS boot. No reboot verified."
    fi
    for n in "$rec" ting-dashboard pihole-health; do
      case "$(state "$n")" in
        'running unless-stopped healthy'|'running always healthy') ;;
        'running unless-stopped unchecked'|'running always unchecked') [ "$n" = "$rec" ] || fail "Check $n" ;;
        *) fail "Check $n state and restart policy. If starting, wait and retry." ;;
      esac
    done
    docker exec pihole-health node -e '
      const rows=JSON.parse(require("node:fs").readFileSync("/tmp/dns.json","utf8"));
      for (const r of rows) console.log(r.role,r.status,r.ms,"ms");
      if(rows.length!==2||!rows.every(r=>r.status==="Resolving" && Date.now()-r.checked>=-5000 && Date.now()-r.checked<45000)) process.exit(1)
    ' || fail "One or more DNS checks failed"
    stamp=$(sample "$prev") || fail "Recorder check failed"
    bucket=$(dashboard "$old") || fail "Dashboard check failed"
    if [ "$mode" = before ]; then
      printf '%s %s %s\n' "$boot" "$stamp" "$bucket" > "$baseline.new"
      mv "$baseline.new" "$baseline"
      echo "Baseline saved. Run after when the NAS has rebooted."
    fi
    if [ "$mode" = after ]; then echo "PASS: different boot, prior data retained and new data received"; fi
    echo "PASS: production checks. Demo and other containers are informational only."
    if [ "$mode" = after ]; then
      gaps after "$prev" || echo "WARNING: gap report unavailable, retry with gaps" >&2
    fi
    ;;
  enable)
    backup=ting-recorder-prehealth
    candidate=ting-recorder-health-candidate
    case "$(state "$rec")" in
      'running unless-stopped unchecked') ;;
      *) fail "Expected an active original Recorder without a Docker health check. Use status." ;;
    esac
    for n in "$backup" "$candidate"; do
      if docker inspect --type container "$n" >/dev/null 2>&1; then fail "Review existing $n first"; fi
    done
    read -r nas client < .endpoint
    cfg=$(docker inspect -f '{{.Config.Image}} {{(index (index .HostConfig.PortBindings "3004/tcp") 0).HostIp}} {{(index (index .HostConfig.PortBindings "3004/tcp") 0).HostPort}}' "$rec")
    [ "$cfg" = "ting-recorder:6e9a7e966b40456307704947fb2a03cdbdde1d8d $nas 3005" ] || fail "Unexpected image or binding"
    for d in data secrets; do
      docker inspect -f '{{range .Mounts}}{{println .Source .Destination}}{{end}}' "$rec" | grep -Fx "$root/$d /$( [ "$d" = data ] && echo data || echo run/secrets/ting )" >/dev/null || fail "Unexpected mount"
    done
    docker exec "$rec" python -c 'import os,sys;sys.exit(os.environ.get("RECORDER_CLIENT")!=sys.argv[1])' "$client"
    image=$(docker inspect -f '{{.Image}}' "$rec")
    stamp=$(sample 0)
    dashboard 0 >/dev/null
    docker exec "$rec" sh -c "$health"
    docker create --name "$candidate" --init --restart=no --read-only \
      --tmpfs /tmp:rw,nosuid,nodev,size=64m --cap-drop ALL --security-opt no-new-privileges:true \
      --cpus=1 --memory=1g --log-opt max-size=5m --log-opt max-file=2 \
      --mount "type=bind,source=$root/data,target=/data" \
      --mount "type=bind,source=$root/secrets,target=/run/secrets/ting,readonly" \
      -p "$nas:3005:3004" -e RECORDER_CLIENT="$client" -e TOKEN_FILE=/run/secrets/ting/token \
      -e RAW_RETENTION_DAYS=365 -e TZ=America/New_York \
      --health-cmd "$health" --health-interval 30s --health-start-period 180s \
      --health-timeout 12s --health-retries 3 "$image" >/dev/null
    original=$(docker inspect -f '{{.Id}}' "$rec")
    replacement=$(docker inspect -f '{{.Id}}' "$candidate")
    restore(){
      set +e
      echo "Restoring original container"
      docker update --restart=no "$replacement" >/dev/null
      docker stop -t 30 "$replacement" >/dev/null
      [ "$(docker inspect -f '{{.State.Running}}' "$replacement")" = false ] || { echo "Cannot verify replacement stopped. Do not start a second writer."; return 1; }
      docker rename "$replacement" "$candidate" 2>/dev/null
      docker rename "$original" "$rec" 2>/dev/null
      docker update --restart=unless-stopped "$original" >/dev/null
      docker start "$original"
      rm -rf "$tmp"
    }
    trap restore EXIT
    trap 'exit 1' INT HUP TERM
    docker stop -t 30 "$original" >/dev/null
    docker update --restart=no "$original" >/dev/null
    docker rename "$original" "$backup"
    docker rename "$replacement" "$rec"
    docker start "$rec" >/dev/null
    echo "Checking health and waiting for new readings..."
    count=0
    while [ "$count" -lt 36 ]; do
      sleep 5
      if [ "$(state "$rec")" = 'running no healthy' ] && sample "$stamp" >/dev/null; then
        docker update --restart=unless-stopped "$rec" >/dev/null
        trap 'rm -rf "$tmp"' EXIT
        echo "PASS: Recorder health enabled. Original retained stopped as $backup."
        exit 0
      fi
      count=$((count+1))
    done
    fail "Could not verify new readings"
    ;;
  *) fail "Usage: sh monitor-check.sh status|before|after|enable|gaps [hours]" ;;
esac
