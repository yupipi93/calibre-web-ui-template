#!/bin/bash
# test-device-edge.sh - the e-reader door (T4 of issue 1 of mt-books) proved on any Docker host, never on the VM: this folder's
# own compose file, edge configuration and verify-device.sh, with throwaway certificates, a stand-in for the app and the real
# device service. Then the same verifier with each defence removed: it must FAIL every time. About two minutes.
#
#   test-device-edge.sh <books-device image>      (mt-books: docker build -t books-device:dev device/)
# Env: RIG_RUNTIME (runc; runsc where there is gVisor), PYIMG (python:3.13-slim), RIG_PORT (29444)
# Uses the real names and subnets of the stack, so it refuses to start where a books stack, or another run, exists.
set -uo pipefail
cd "$(dirname "$0")"
IMG=${1:?books-device image}; RT=${RIG_RUNTIME:-runc}; PY=${PYIMG:-python:3.13-slim}; PORT=${RIG_PORT:-29444}
SNI=books-origin.multitec.internal
IMG=$(docker image inspect "$IMG" -f '{{.Id}}') || exit 2
if docker ps -a --format '{{.Names}}' | grep -qxE 'books-(edge|calibre-web|device)' || docker network ls --format '{{.Name}}' | grep -qxE 'books-(app|edge|device)'; then
  echo "a books stack is already here (docker ps -a; docker network ls): not touching it"; exit 2; fi
W=$(mktemp -d /tmp/device-edge-XXXXXX); chmod 755 "$W"
dc() { docker compose --project-directory "$W/oracle" -p books-rig -f "$W/oracle/docker-compose.yml" -f "$W/rig.yml" "$@" >>"$W/compose.log" 2>&1; }
root() { docker run --rm --network none -v "$W:/w" "$PY" "$@"; }
cleanup() { docker rm -f books-rig-echo >/dev/null 2>&1; dc down -t 1; docker rm -f books-device books-edge books-calibre-web >/dev/null 2>&1
            root sh -c 'rm -rf /w/*' >/dev/null 2>&1; rm -rf "$W"; }
trap cleanup EXIT
FAILS=0 PASSES=0
check() { local m=$1; shift; if "$@"; then PASSES=$((PASSES + 1)); echo "PASS  rig     $m"; else FAILS=$((FAILS + 1)); echo "FAIL  rig     $m"; fi; }
die() { echo "RIG BROKEN: $*"; tail -20 "$W/compose.log"; exit 3; }

# --- throwaway CA, server, the two gates' certificates
mkdir -p "$W/pki" "$W/certs" "$W/keys" "$W/secrets" "$W/data/config" "$W/data/library" "$W/data/outbox/files"
( cd "$W/pki"
  openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 2 -subj "/CN=rig CA" -keyout ca.key -out ca.crt
  for n in server gate device; do
    openssl req -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -subj "/CN=rig $n" -keyout $n.key -out $n.csr
    if [ $n = server ]; then e="subjectAltName=DNS:$SNI\nextendedKeyUsage=serverAuth"; else e="extendedKeyUsage=clientAuth"; fi
    printf "$e" >$n.ext; openssl x509 -req -in $n.csr -CA ca.crt -CAkey ca.key -CAcreateserial -days 2 -extfile $n.ext -out $n.crt
  done ) >/dev/null 2>&1
cp "$W/pki/server.crt" "$W/pki/server.key" "$W/pki/ca.crt" "$W/certs/"; chmod 644 "$W/certs/"*
fp() { openssl x509 -in "$W/pki/$1.crt" -noout -fingerprint -sha1 | cut -d= -f2 | tr -d : | tr A-F a-f; }

# --- a copy of this folder; the only thing changed in it is which certificates are pinned
mkdir "$W/oracle"; cp -r docker-compose.yml edge nginx "$W/oracle/"; rm -f "$W/oracle/.env"
N=$W/oracle/nginx; echo "$(fp gate) 1;" >"$N/client-pins.map"
envfile() { printf '%s\n' BOOKS_APP_IMAGE="$PY" MT_IAP_AUDIENCE=rig BOOKS_DATA="$W/data" BOOKS_IAP_KEYS="$W/keys" BOOKS_SECRETS="$W/secrets" \
  BOOKS_EDGE_CERTS="$W/certs" BOOKS_APP_RUNTIME="$RT" BOOKS_EDGE_RUNTIME="$RT" BOOKS_DEVICE_RUNTIME="$RT" "$@" >"$W/oracle/.env"; }
# the stand-in says what it received, so a header that leaks is seen
cat >"$W/data/config/echo.py" <<'P'
import http.server, json, sys, time
class H(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def do_GET(self):
        if self.headers.get("Range") == "bytes=7777-": time.sleep(4)   # holds a place at the edge
        b = b"ok" if self.path == "/health" else json.dumps({"path": self.path, "h": {k.lower(): v for k, v in self.headers.items()}}).encode()
        self.send_response(200); self.send_header("Content-Length", str(len(b))); self.end_headers(); self.wfile.write(b)
    def log_message(self, *a): pass
http.server.ThreadingHTTPServer(("", int(sys.argv[1])), H).serve_forever()
P
cat >"$W/rig.yml" <<Y
services:
  calibre-web: {entrypoint: [python3, /config/echo.py, "8083"], blkio_config: !reset null, mem_limit: 128m, memswap_limit: 128m, healthcheck: !reset null}
  books-edge: {ports: !override ["127.0.0.1:$PORT:9444"], healthcheck: {start_interval: 1s, start_period: 30s}}
  books-device: {healthcheck: {start_interval: 1s, start_period: 30s}}
Y
BOOK=$(printf 'a%.0s' $(seq 32)); PASS=00000000000000a1:abcdefghijklmnopqrstuvwxyz
snapshot() { # written as the app writes it: uid 2001, temporary name, rename
  docker run --rm --network none --user 2001:2001 -v "$W/data/outbox:/outbox" "$PY" python3 -c '
import hashlib, json, os, sys, time
b, p = sys.argv[1], sys.argv[2].split(":"); data = b"x" * 300000
os.makedirs("/outbox/files", exist_ok=True); open(f"/outbox/files/{b}.epub", "wb").write(data)
s = {"version": 1, "generated_at": int(time.time()), "passes": [{"id": p[0], "sha256": hashlib.sha256(p[1].encode()).hexdigest(),
     "expires_at": int(time.time()) + 3600, "books": [b]}], "files": {b: {"ext": "epub", "size": len(data), "title": "Secret title",
     "authors": ["Ana"], "added_at": 1}}}
json.dump(s, open("/outbox/.tmp", "w")); os.rename("/outbox/.tmp", "/outbox/snapshot.json")' "$BOOK" "$PASS"; }
root chown -R 2001:2001 /w/data; root chmod 750 /w/data/outbox

logs() { docker logs books-edge >>"$W/logs" 2>&1; docker logs books-device >>"$W/logs" 2>&1; }   # before a container is replaced
healthy() { local i; for i in $(seq 60); do [ "$(docker container inspect -f '{{.State.Health.Status}}' "$1" 2>/dev/null)" = healthy ] && return 0; sleep 0.5; done; return 1; }
get() { # get <cert> <host> <path> [curl args] -> status; body in $W/body
  local who=$1 host=$2 path=$3; shift 3
  curl -s -o "$W/body" -w '%{http_code}' --max-time 15 --cacert "$W/pki/ca.crt" --resolve "$SNI:$PORT:127.0.0.1" --cert "$W/pki/$who.crt" \
    --key "$W/pki/$who.key" -H "Host: $host" "$@" "https://$SNI:$PORT$path"; }
pin() { # pin <map> <certificates...>, then load or edge
  local map=$1 c; shift; : >"$N/$map"; for c in "$@"; do echo "$(fp "$c") 1;" >>"$N/$map"; done; }
load() { # nginx reads the folder again (lists, headers); new connections only, and every curl here is one
  docker exec books-edge nginx -t >/dev/null 2>&1 && docker exec books-edge nginx -s reload >/dev/null 2>&1 && sleep 1 || die "reload"; }
edge() { # a restart: needed when device-edge.conf itself, a single mounted file, is replaced
  docker restart -t 1 books-edge >/dev/null && healthy books-edge || { docker logs --tail 5 books-edge; die "the edge does not come up"; }; }
verify() { # verify <outside|inside>
  BOOKS_PKI=$W/pki BOOKS_EDGE_IP=127.0.0.1 BOOKS_EDGE_PORT=$PORT DEVICE_RUNTIME=$RT PYIMG=$PY ./verify-device.sh "$1"; }
K=koreader.multitecua.com B=books.multitecua.com

echo "== 1. as committed: no device image, empty list"
uids=$(sed -n 's/^APP_UID=//p' install.sh | sed 's/[A-Z]*_UID=//g')
uid=$(env -u BOOKS_DEVICE_UID BOOKS_APP_IMAGE=x MT_IAP_AUDIENCE=x BOOKS_DEVICE_IMAGE=x docker compose --env-file /dev/null config 2>/dev/null | sed -n '/^  books-device:/,/^  [a-z]/s/^    user: "\{0,1\}\([0-9]*\):.*/\1/p')
check "the device service's own uid ($uid) is none of the stack's accounts ($uids)" sh -c "[ -n '$uid' ] && ! echo ' $uids ' | grep -q ' $uid '"
check "  and install.sh gives the account the same number" grep -q "DEVICE_UID:-$uid}" install.sh
check "device-pins.map is committed empty" sh -c '! grep -v "^#" nginx/device-pins.map | grep -q .'
envfile; dc up -d --no-build || die "compose up without the device service"
healthy books-edge || { docker logs --tail 5 books-edge; die "edge"; }
check "no device container, and the website answers [$(get gate $B /health)]" sh -c "! docker container inspect books-device >/dev/null 2>&1 && [ '$(get gate $B /health)' = 200 ]"
r="$(get device $K /opds) $(get gate $K /opds) $(get device $B /health)"; check "nobody gets in on the device host, the device certificate nowhere [$r]" [ "$r" = "403 403 403" ]

echo "== 2. switched on: the verifier must pass"
snapshot || die snapshot
pin device-pins.map device; envfile BOOKS_DEVICE_IMAGE="$IMG"; dc up -d --no-build || die "compose up with the device service"
edge; healthy books-device || { docker logs --tail 5 books-device; die "books-device"; }
verify outside >"$W/o" & verify inside >"$W/i" & wait
cat "$W/o" "$W/i"; for p in o i; do check "verify-device.sh, part $p" sh -c "tail -1 '$W/$p' | grep -q ' 0 failed'"; done
r=$(get device $K /opds -u "$PASS"); check "a pass reads its feed through the edge [$r]" sh -c "[ $r = 200 ] && grep -q '/f/$BOOK.epub' '$W/body'"
r=$(get device $K "/f/$BOOK.epub" -u "$PASS"); check "and downloads the whole book [$r, $(stat -c %s "$W/body") bytes]" [ "$r $(stat -c %s "$W/body")" = "200 300000" ]
r=$(get device $K "/f/$BOOK.epub" -u "$PASS" -H 'Range: bytes=299990-'); check "a range reaches the service [$r]" [ "$r $(stat -c %s "$W/body")" = "206 10" ]
r=$(get gate $B /opds -u "$PASS"); check "on the website's host the pass does not even arrive [$r]" sh -c "! grep -qi authorization '$W/body' && grep -q '\"path\": \"/opds\"' '$W/body'"

echo "== 3. headers: the device host's upstream replaced by the one that repeats what it gets"
docker stop -t 1 books-device >/dev/null
docker run -d --name books-rig-echo --network books-device --ip 10.89.45.10 -v "$W/data/config/echo.py:/echo.py:ro" "$PY" python3 /echo.py 8084 >/dev/null || die echo
H=(-u "$PASS" -H 'X-Device-Client-Ip: 203.0.113.7' -H 'Range: bytes=0-' -H 'If-Range: x' -H 'Cookie: session=1' -H 'X-Goog-IAP-JWT-Assertion: jwt' -H 'X-Forwarded-For: 1.2.3.4'
   -H 'X-Goog-Authenticated-User-Email: e' -H 'X-Remote-User: admin' -H 'X-Made-Up-Tomorrow: 1' -H 'X-Books-Client-Ip: 1.2.3.4' -H 'Proxy-Authorization: z')
names() { python3 -c 'import json,sys; d=json.load(open(sys.argv[1]))["h"]; print(d.get("host"), *sorted(k for k in d if k != "host"))' "$W/body"; }
for _ in $(seq 20); do [ "$(get device $K /opds "${H[@]}")" = 200 ] && break; sleep 0.5; done
r=$(names); check "the service gets these headers and no other [$r]" [ "$r" = "$K authorization if-range range x-device-client-ip" ]
mv "$N/device-headers.inc" "$W/h"; echo 'proxy_http_version 1.1;' >"$N/device-headers.inc"; load
get device $K /opds "${H[@]}" >/dev/null; r=$(names); check "control: without device-headers.inc they leak [$r]" sh -c "echo '$r' | grep -q 'cookie' && echo '$r' | grep -q jwt"
cp "$W/h" "$N/device-headers.inc"
# out of places is 429, "come back", which the gate passes on; 503 would read as "the snapshot is stale" (attacker E2, F10)
sed -i 's/limit_conn device_conn 64;/limit_conn device_conn 1;/' "$N/device-edge.conf"; edge
a=$(get device $K /opds "${H[@]}"); (W2=$W/held; curl -s -o "$W2" --max-time 15 --cacert "$W/pki/ca.crt" --resolve "$SNI:$PORT:127.0.0.1" --cert "$W/pki/device.crt" \
  --key "$W/pki/device.key" -H "Host: $K" -H 'Range: bytes=7777-' "https://$SNI:$PORT/opds") & sleep 1.5; r="$a $(get device $K /opds "${H[@]}")"; wait $!
check "the edge out of places answers 429 (control: with a place free, 200) [$r]" [ "$r" = "200 429" ]
cp nginx/device-edge.conf "$N/"; edge
docker rm -f books-rig-echo >/dev/null; docker start books-device >/dev/null; load; healthy books-device

echo "== 4. each defence removed: the verifier must fail, on the check that guards it"
broken() { # broken <name> <part> <check that must fail>
  QUICK=${4:-1} verify "$2" >"$W/n"; check "$1 -> $(grep -c ^FAIL "$W/n") failed, $3 among them" grep -q "^FAIL  $3 " "$W/n"; }
pin client-pins.map gate device; load; broken "device certificate added to the website's list" outside DEV-3; broken "  the same, from inside" inside DEV-35
pin client-pins.map gate; sed -i 's/device-pins.map;/client-pins.map;/' "$N/device-edge.conf"; edge; broken "one list for both hosts" outside DEV-4
cp nginx/device-edge.conf "$N/"; edge
docker network connect books-app books-device; broken "the service also on the app's network" inside DEV-28; docker network disconnect books-app books-device
logs; sed -i '/target: \/outbox, read_only: true/s/read_only: true, //' "$W/oracle/docker-compose.yml"; dc up -d --no-build; healthy books-device; broken "outbox mounted read-write" inside DEV-25 0
check "  and even so the folder's mode (0750, owner 2001) keeps it from writing" grep -q '^PASS  DEV-32' "$W/n"
cp docker-compose.yml "$W/oracle/"; envfile BOOKS_DEVICE_IMAGE="$IMG"; dc up -d --no-build; healthy books-device

echo "== 5. logs, and switching off"
logs; L=$(cat "$W/logs"); b64=$(printf %s "$PASS" | base64)
check "no password, no Authorization, no title in the logs of the edge and the service ($(echo "$L" | wc -l) lines; control: the pass id is there)" \
  sh -c "! echo \"\$0\" | grep -qE 'abcdefghijklmnop|$b64|[Aa]uthorization|Secret title' && echo \"\$0\" | grep -q '\"pass\":\"${PASS%%:*}\"'" "$L"
pin device-pins.map; load; r="$(get device $K /opds -u "$PASS") $(get gate $B /health)"
check "list emptied: a good pass gets nothing, the website answers [$r]" [ "$r" = "403 200" ]
envfile; dc up -d --no-build; r=$(get gate $B /health)
check "image removed from .env: the service goes, the website answers [$r]" sh -c "[ $r = 200 ] && ! docker ps --format '{{.Names}}' | grep -qx books-device"
echo; echo "RESULT: $PASSES passed, $FAILS failed"; [ "$FAILS" = 0 ]
