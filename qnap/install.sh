#!/bin/sh
# Install the live QNAP fork of sstangle73/ting-recorder (MIT).
# Run over a direct LAN SSH session as the non-root NAS user with Docker access.
set -eu
umask 077
fail() { echo "$*" >&2; exit 1; }
private_ip() {
    echo "$1" | awk -F. 'NF != 4 {exit 1}
    {for(i=1;i<=4;i++) if ($i !~ /^[0-9]+$/ || $i>255) exit 1
     if (!($1==10 || ($1==172 && $2>=16 && $2<=31) || ($1==192 && $2==168))) exit 1}'
}
[ "$(id -u)" != 0 ] || fail "Run as your regular Docker user without sudo."
read -r client clientport nas sshport <<EOF
${SSH_CONNECTION:-}
EOF
private_ip "$client" && private_ip "$nas" || fail "Use direct SSH over the private IPv4 LAN."
[ "$client" != "$nas" ] || fail "SSH directly from the computer that will open the recorder."
name=ting-recorder
rev=6e9a7e966b40456307704947fb2a03cdbdde1d8d
cd /share/Container
tmp=$(mktemp -d /tmp/ting-live.XXXXXX)
trap 'rm -rf "$tmp"' EXIT
export DOCKER_CONFIG="$tmp/docker"
export BUILDX_CONFIG="$tmp/docker/buildx"
mkdir -p "$BUILDX_CONFIG"
docker info >/dev/null

old=$(cd ting-dashboard/data && pwd -P)
[ -s "$old/ting.db" ] || fail "Dashboard database missing"
[ -t 0 ] || fail "Run the saved script in an interactive SSH session."
if [ ! -e "$name" ]; then mkdir "$name"; fi
[ -d "$name" ] && [ ! -L "$name" ] || fail "Unsafe directory"
cd "$name"
if [ ! -f .revision ]; then
    [ -z "$(ls -A)" ] || fail "Existing directory is not this installation."
    printf '%s\n' "$rev" > .revision
fi
[ "$(cat .revision)" = "$rev" ] || fail "Different revision installed."
root=$(pwd -P)
for dir in archive data secrets; do
    [ ! -L "$dir" ] || fail "Linked directory"
    mkdir -p "$dir"
done
image=$name:$rev
if docker inspect --type container "$name" >/dev/null 2>&1; then
    [ "$(docker inspect -f '{{.Config.Image}}' "$name")" = "$image" ] || fail "Unexpected container"
    [ "$(cat .endpoint)" = "$nas $client" ] || fail "Use original SSH client address"
    docker start "$name" >/dev/null
else
    if netstat -tln | grep -q ':3005[[:space:]]'; then fail "Port 3005 busy"; fi
    echo "$nas $client" > .endpoint
mkdir "$tmp/src"
echo "Downloading pinned Ting Recorder source..."
curl -fsSL "https://github.com/carslanyan/ting-recorder/archive/$rev.tar.gz" -o "$tmp/source.tar.gz"
tar -xzf "$tmp/source.tar.gz" --strip-components=1 -C "$tmp/src"
cat > "$tmp/src/patch.py" <<'PY'
"""Build-time changes scoped to this pinned QNAP image."""
from pathlib import Path

def change(name, before, after):
    p = Path("ting_recorder") / (name+".py")
    s = p.read_text()
    if s.count(before) != 1:
        raise ValueError(f"Review upstream change in {name} before building")
    p.write_text(s.replace(before, after))

change("main", 'proxy_headers=True, forwarded_allow_ips="*"',
       'proxy_headers=False, ssl_certfile="/run/secrets/ting/server.crt", ssl_keyfile="/run/secrets/ting/server.key"')
change("web", "        if not auth.allowed(", '''        import os
        peer = request.client.host if request.client else None
        if peer not in (os.environ["RECORDER_CLIENT"], "127.0.0.1") or not token():
            return PlainTextResponse("Access restricted", status_code=403)
        if not auth.allowed(''')
# The old five-second buckets don't reveal exact in-range counts across a threshold.
change("store", "in_range INTEGER NOT NULL", "in_range INTEGER")
change("queries", "count(hifi_avg) FROM minutes", "count(hifi_avg), count(*)-count(in_range) FROM minutes")
change("queries", "hifi_sum, hifi_n) = days", "hifi_sum, hifi_n, unknown) = days")
change("queries", "in_range / n if n else None", "in_range / n if n and not unknown else None")
change("queries", "sum(in_range), min(v_min)", "CASE WHEN count(in_range)=count(*) THEN sum(in_range) END, min(v_min)")
change("queries", "(tot[1] or 0) / n if n else None", "tot[1] / n if n and tot[1] is not None else None")
change("metrics", 'if minute["n"] else None', 'if minute["n"] and minute["in_range"] is not None else None')
change("queries", "if span <= RAW_MAX_MS:", """if span <= RAW_MAX_MS and not conn.execute(
        'SELECT 1 FROM minutes WHERE serial=? AND minute_ms>=? AND minute_ms<? AND hifi_min IS NULL LIMIT 1',
        (serial, start, end)).fetchone():""")
PY
cat > "$tmp/src/migrate.py" <<'PY'
"""Take an online snapshot and backfill only minutes preceding native Recorder samples."""
import os
import sqlite3
import time
from pathlib import Path
from contextlib import closing

SQL = """
SELECT station, (ts/60)*60000 AS minute_ms,
 min(v_min),max(v_max),sum(v_avg*n)*1.0/sum(n),sum(n),
 CASE WHEN max(CASE WHEN (v_min<114 AND v_max>=114) OR
                          (v_min<=126 AND v_max>126) THEN 1 ELSE 0 END)=0
 THEN sum(CASE WHEN v_min>=114 AND v_max<=126 THEN n ELSE 0 END) END,
 NULL,max(peak_max),sum(peak_avg*n)*1.0/sum(n),
 min(CASE WHEN frequency_n>0 THEN frequency_min END),
 max(CASE WHEN frequency_n>0 THEN frequency_max END),
 sum(frequency_total)*1.0/nullif(sum(frequency_n),0),
 sum(thd_total)*0.01/nullif(sum(thd_n),0)
FROM voltage WHERE station=? AND ts<? AND n>0 GROUP BY station,minute_ms
"""

def snapshot(source, dest):
    with dest.open("xb"):
        pass
    with closing(sqlite3.connect(source.as_uri()+"?mode=ro", uri=True)) as old, closing(sqlite3.connect(dest)) as snap:
        old.backup(snap, pages=512)
        if snap.execute("PRAGMA quick_check").fetchone()[0] != "ok":
            raise ValueError("Dashboard snapshot integrity check failed")
        snap.execute("PRAGMA journal_mode=DELETE")

def migrate(archive, target):
    with closing(sqlite3.connect(archive.as_uri()+"?mode=ro", uri=True)) as src, closing(
        sqlite3.connect(target.as_uri()+"?mode=rw", uri=True, timeout=30)
    ) as db:
        stations = src.execute("SELECT DISTINCT station FROM voltage").fetchall()
        if len(stations) != 1:
            raise ValueError("Expected one dashboard sensor. No records imported.")
        serial = stations[0][0]
        first = db.execute("SELECT min(ts_ms) FROM samples WHERE serial=? AND voltage IS NOT NULL", (serial,)).fetchone()[0]
        if not first:
            raise ValueError("No matching live sensor yet. No records imported.")
        cutoff = first//60000*60
        rows = src.execute(SQL, (serial, cutoff)).fetchall()
        if not rows:
            raise ValueError("No earlier minutes found")
        with db:
            db.execute("BEGIN IMMEDIATE")
            db.executemany("""INSERT INTO minutes
              (serial,minute_ms,v_min,v_max,v_avg,n,in_range,hifi_min,hifi_max,hifi_avg,f_min,f_max,f_avg,thd)
              VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?) ON CONFLICT(serial,minute_ms) DO NOTHING""", rows)
            return db.total_changes, len(rows)

if __name__ == "__main__":
    os.umask(0o077)
    archive = Path("/archive/dashboard-%d.db" % time.time_ns())
    snapshot(Path("/old/ting.db"), archive)
    print("Verified snapshot", archive.name)
    added, eligible = migrate(archive, Path("/data/ting.db"))
    print(f"Imported {added} of {eligible} eligible minutes. Existing minutes kept.")
PY
cat > "$tmp/src/Dockerfile.preview" <<'DOCKER'
FROM python:3.13-slim
ENV PYTHONDONTWRITEBYTECODE=1 PYTHONUNBUFFERED=1 PIP_NO_CACHE_DIR=1
WORKDIR /srv
COPY requirements.txt .
RUN pip install --disable-pip-version-check -r requirements.txt
ARG APP_UID
ARG APP_GID
RUN --mount=type=bind,target=/src umask 022 && cp -R --no-preserve=mode,ownership,xattr /src/ting_recorder /src/LICENSE . && cp /src/migrate.py . && python /src/patch.py && chown -R "$APP_UID:$APP_GID" /srv
USER ${APP_UID}:${APP_GID}
RUN python -c "import ting_recorder.main, ting_recorder.web; open('ting_recorder/templates/live.html').close()"
ENTRYPOINT ["python","-m","ting_recorder.main"]
DOCKER
cat > "$tmp/src/Dockerfile.preview.dockerignore" <<'IGNORE'
*
!LICENSE
!requirements.txt
!ting_recorder/
!ting_recorder/**
!patch.py
!migrate.py
IGNORE
docker build -f "$tmp/src/Dockerfile.preview" --build-arg APP_UID="$(id -u)" --build-arg APP_GID="$(id -g)" -t "$name:$rev" "$tmp/src"
    if [ ! -s secrets/server.crt ] || [ ! -s secrets/server.key ]; then
        cat > "$tmp/tls.cnf" <<EOF
[req]
distinguished_name=dn
prompt=no
x509_extensions=server
[dn]
CN=$nas
[server]
subjectAltName=IP:$nas,IP:127.0.0.1
extendedKeyUsage=serverAuth
EOF
        openssl req -x509 -newkey rsa:2048 -nodes -sha256 -days 365 -config "$tmp/tls.cnf"            -keyout secrets/server.key -out secrets/server.crt
    fi
    if [ ! -s secrets/token ]; then openssl rand -hex 32 > secrets/token; fi
    if [ ! -s secrets/email ] || [ ! -s secrets/password ]; then
        # QTS may lack stty. Use a disposable offline TTY and refuse echoed fallback.
        docker run --rm -it --network none --read-only --cap-drop ALL \
            --security-opt no-new-privileges:true \
            --mount "type=bind,source=$root/secrets,target=/credentials" \
            --entrypoint python "$image" -c '
import getpass, os, sys, tempfile, warnings
from pathlib import Path
if not sys.stdin.isatty():
    sys.exit("Interactive terminal required")
warnings.simplefilter("error", getpass.GetPassWarning)
email = input("Ting account email: ").strip()
if not email:
    sys.exit("Empty account")
try:
    password = getpass.getpass("Ting password (hidden): ")
except getpass.GetPassWarning:
    sys.exit("Cannot hide password. No credentials saved.")
if not password.strip():
    sys.exit("Empty password")
os.umask(0o077)
directory = Path("/credentials")
for name, value in (("email", email), ("password", password)):
    with tempfile.NamedTemporaryFile(dir=directory, delete=False) as out:
        out.write(value.encode("utf-8"))
    os.replace(out.name, directory / name)
'
    fi
    docker run -d --name "$name" --init --restart=unless-stopped --read-only --tmpfs /tmp:rw,nosuid,nodev,size=64m         --cap-drop ALL --security-opt no-new-privileges:true --cpus=1 --memory=1g         --log-opt max-size=5m --log-opt max-file=2         --mount "type=bind,source=$root/data,target=/data"         --mount "type=bind,source=$root/secrets,target=/run/secrets/ting,readonly"         -p "$nas:3005:3004" -e RECORDER_CLIENT="$client" -e TOKEN_FILE=/run/secrets/ting/token         -e RAW_RETENTION_DAYS=365 -e TZ=America/New_York "$image"
fi
echo "Recorder https://$nas:3005/ restricted to $client. Compare this fingerprint before login."
openssl x509 -in secrets/server.crt -noout -fingerprint -sha256
echo "Checking fresh live data for up to three minutes..."
docker exec -i "$name" python - <<'PY'
import sqlite3,time,sys
from pathlib import Path
for i in range(36):
    time.sleep(5)
    if not Path('/data/ting.db').is_file():
        continue
    with sqlite3.connect('file:/data/ting.db?mode=ro', uri=True) as db:
        if not db.execute("select 1 from sqlite_master where name='samples'").fetchone():
            continue
        now=int(time.time()*1000)
        for serial, in db.execute('select distinct serial from samples'):
            n,f=db.execute("select count(voltage),count(frequency) from samples where serial=? and ts_ms between ? and ?",(serial,now-60000,now+5000)).fetchone()
            thd=db.execute("select count(tavg) from thd where serial=? and ts_ms between ? and ?",(serial,now-120000,now+5000)).fetchone()[0]
            if n and f and thd:
                print("Fresh readings: voltage",n,"frequency",f,"THD",thd)
                sys.exit(0)
sys.exit("Missing fresh data. No import. Check docker logs --tail 20 ting-recorder locally and rerun after resolving.")
PY
docker run --rm --network none --read-only --tmpfs /tmp:rw,nosuid,nodev,noexec,mode=1777,size=128m --cap-drop ALL --security-opt no-new-privileges:true     --mount "type=bind,source=$old,target=/old,readonly"     --mount "type=bind,source=$root/archive,target=/archive"     --mount "type=bind,source=$root/data,target=/data"     --entrypoint python "$image" /srv/migrate.py
docker exec -i "$name" python - <<'PY'
import csv,io,ssl,urllib.request
from pathlib import Path
base=Path('/run/secrets/ting')
ctx=ssl.create_default_context(cafile=str(base/'server.crt'))
req=urllib.request.Request("https://127.0.0.1:3004/export/minutes.csv?range=30d",
    headers={"Authorization":"Bearer "+(base/'token').read_text().strip()})
with urllib.request.urlopen(req,context=ctx,timeout=30) as r:
    rows=csv.DictReader(io.TextIOWrapper(r,encoding='utf8'))
    if not {'voltage_avg','thd_ratio','frequency_avg'} <= set(rows.fieldnames or []):
        raise SystemExit("Unexpected CSV format")
    count=sum(1 for _ in rows)
    if not count:
        raise SystemExit("No minutes in last 30 days")
    print("Verified authenticated CSV export:",count,"minute rows in last 30 days")
PY
echo "Dashboard and demo unchanged. Get the private browser login token locally with:"
echo "cat /share/Container/ting-recorder/secrets/token"
