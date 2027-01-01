#!/bin/bash
# verify-containment.sh - proves the books containment on the Oracle VM, test by test, each with
# its negative control (books fortress A1 section 2 table, A3-03, A3-06, contract C3).
# Exit 0 only if every counted test passes. INFO lines are other lanes' items (not counted).
#
# Runs on quantumpc (it holds the CA and the gate certificate) and reaches the VM over SSH:
#   ./verify-containment.sh                 everything
#   ./verify-containment.sh --outside-only  only the tests from the internet side
# Env: BOOKS_VM_SSH (default ~/.local/state/qpc-books-move/ossh), BOOKS_PKI (~/.config/qpc-books-origin),
#      BOOKS_EDGE_IP (130.110.233.34), BOOKS_PUBLIC_HOST (books.multitecua.com)
#
# Leaves nothing behind: throwaway containers/networks are named l3v-* and removed on exit, the
# throwaway client certificate lives in a temp dir (its key is copied to the VM's temp dir only
# for the header test and deleted with it). No key is ever printed.
set -uo pipefail
SSH=${BOOKS_VM_SSH:-$HOME/.local/state/qpc-books-move/ossh}
PKI=${BOOKS_PKI:-$HOME/.config/qpc-books-origin}
IP=${BOOKS_EDGE_IP:-130.110.233.34}
PUB=${BOOKS_PUBLIC_HOST:-books.multitecua.com}
SNI=books-origin.multitec.internal
HERE=$(cd "$(dirname "$0")" && pwd)
PKI_TOOL=${BOOKS_PKI_TOOL:-$HOME/code/quantumpc-management-agent/bin/qpc-books-origin-pki}
OUTSIDE_ONLY=0; [ "${1:-}" = --outside-only ] && OUTSIDE_ONLY=1

FAILS=0 PASSES=0
pass() { PASSES=$((PASSES + 1)); printf 'PASS  %-7s %s\n' "$1" "$2"; }
fail() { FAILS=$((FAILS + 1)); printf 'FAIL  %-7s %s\n' "$1" "$2"; }
info() { printf 'INFO  %-7s %s\n' "$1" "$2"; }
check() { local id=$1 msg=$2; shift 2; if "$@"; then pass "$id" "$msg"; else fail "$id" "$msg"; fi; }

T=$(mktemp -d); chmod 700 "$T"
cleanup() { rm -rf "$T"; }
trap cleanup EXIT

# ---------------------------------------------------------------------------------------------
# A throwaway client certificate signed by the SAME CA, pinned nowhere (A3-03 negative control).
ln -s "$PKI/ca.crt" "$T/ca.crt"; ln -s "$PKI/ca.key" "$T/ca.key"
( set -e; source <(sed '/^case "${1:-status}"/,$d' "$PKI_TOOL"); umask 077
  leaf "$T" neg l3-unpinned-negative-control clientAuth "" >/dev/null ) || { echo "cannot issue throwaway cert"; exit 2; }
rm -f "$T/ca.key" "$T/ca.srl"

req() {  # req <cert-name|none> [curl args...] -> "<code> <http_version>"
  local who=$1; shift; local auth=()
  [ "$who" = none ] || auth=(--cert "$PKI/$who.crt" --key "$PKI/$who.key")
  [ "$who" = neg ] && auth=(--cert "$T/neg.crt" --key "$T/neg.key")
  curl -s -o /dev/null -w '%{http_code} %{http_version}' --max-time 20 --cacert "$PKI/ca.crt" \
    --resolve "$SNI:9444:$IP" "${auth[@]}" "$@" "https://$SNI:9444${P:-/login}" 2>/dev/null
}
fp() { openssl x509 -in "$1" -noout -fingerprint -sha1 | cut -d= -f2 | tr -d : | tr A-F a-f; }

echo "== outside: the edge as the internet and the gate see it ($IP:9444)"
r=$(P=/health req gate -H "Host: $PUB"); check C3-1 "pinned gate certificate, Host $PUB, /health -> 200 over HTTP/2 (positive control) [$r]" [ "$r" = "200 2" ]
r=$(req gate -H "Host: $PUB"); check C1-0 "pinned gate certificate, /login with no IAP token -> 401 from the app [$r]" [ "$r" = "401 2" ]
r=$(req none -H "Host: $PUB"); check A3-03a "no client certificate -> refused, not 200 [$r]" [ "${r%% *}" != 200 ]
openssl verify -CAfile "$PKI/ca.crt" "$T/neg.crt" >/dev/null 2>&1; nv=$?
r=$(P=/health req neg -H "Host: $PUB")
check A3-03b "certificate signed by the same CA but not pinned -> 403 [$r] (negative control: it verifies against the CA: rc=$nv)" \
  [ "${r%% *}" = 403 -a "$nv" = 0 ]
r=$(P=/health req client -H "Host: $PUB"); openssl verify -CAfile "$PKI/ca.crt" "$PKI/client.crt" >/dev/null 2>&1; ov=$?
check A3-03c "old test client run-ingress-books-oracle (removed F2) -> 403 [$r] (negative control: it still verifies against the CA: rc=$ov)" [ "${r%% *}" = 403 -a "$ov" = 0 ]
r=$(P=/health req gate -H 'Host: evil.example'); check A3-06a "pinned certificate with Host evil.example -> 421 [$r]" [ "${r%% *}" = 421 ]
r=$(P=/health req gate); check A3-06b "pinned certificate with Host = SNI name (not a public name) -> 421 [$r]" [ "${r%% *}" = 421 ]
r=$(P=/health req gate --tls-max 1.2 -H "Host: $PUB"); r3=$(P=/health req gate --tlsv1.3 -H "Host: $PUB")
check A1-07a "TLS 1.2 refused [$r], TLS 1.3 accepted [$r3] (negative control)" [ "${r%% *}" = 000 -a "${r3%% *}" = 200 ]
fpg=$(fp "$PKI/gate.crt"); grep -q "^$fpg 1;" "$HERE/nginx/client-pins.map"
check A3-03d "gate fingerprint $fpg is pinned in nginx/client-pins.map" [ $? = 0 ]
grep -q "^$(fp "$T/neg.crt") 1;" "$HERE/nginx/client-pins.map"
check A3-03e "throwaway fingerprint is NOT in the pin map (control for A3-03b)" [ $? != 0 ]
if timeout 4 bash -c "</dev/tcp/$IP/9444" 2>/dev/null; then
  info A1-07b "9444 reachable from quantumpc: the NSG /32 for the gate's NAT IP is L5's item (A1-07, A3-11)"
else info A1-07b "9444 filtered from quantumpc"; fi

# --- the e-reader door: the website's certificate must be 403 there, always; the rest once the device certificate exists
r=$(P=/opds req gate -H 'Host: koreader.multitecua.com')
check DEV-0 "website certificate, Host koreader.multitecua.com -> 403 [$r] (negative control: C3-1, the same certificate on its own host)" [ "${r%% *}" = 403 ]
DEVICE_ON=0; [ -s "$PKI/device.crt" ] && grep -q "^$(fp "$PKI/device.crt") 1;" "$HERE/nginx/device-pins.map" && DEVICE_ON=1
device_part() { # device_part <outside|inside> <command...>: adds its PASS and FAIL lines to ours
  local p=$1 rc; shift; "$@" >"$T/device.$p" 2>&1; rc=$?; cat "$T/device.$p"
  PASSES=$((PASSES + $(grep -c '^PASS' "$T/device.$p"))); FAILS=$((FAILS + $(grep -c '^FAIL' "$T/device.$p")))
  tail -1 "$T/device.$p" | grep -q "^DEVICE ($p):" || fail DEV "verify-device.sh $p did not run to the end (rc $rc)"; }
if [ "$DEVICE_ON" = 1 ]; then device_part outside env BOOKS_PKI="$PKI" BOOKS_EDGE_IP="$IP" BOOKS_PUBLIC_HOST="$PUB" "$HERE/verify-device.sh" outside
else info DEV "no device certificate in nginx/device-pins.map: nobody gets in on koreader.multitecua.com, its other tests are skipped"; fi

if [ "$OUTSIDE_ONLY" = 1 ]; then
  echo; echo "RESULT: $PASSES passed, $FAILS failed (outside only)"; [ "$FAILS" = 0 ]; exit; fi

# ---------------------------------------------------------------------------------------------
# The header test needs the throwaway cert on the VM (pinned only in a throwaway edge's map).
"$SSH" 'mkdir -p /tmp/l3v && chmod 700 /tmp/l3v'
"$SSH" 'cat > /tmp/l3v/neg.crt' < "$T/neg.crt"
"$SSH" 'umask 077; cat > /tmp/l3v/neg.key' < "$T/neg.key"
"$SSH" 'cat > /tmp/l3v/ca.crt' < "$PKI/ca.crt"

echo "== inside: the VM"
"$SSH" "NEGFP=$(fp "$T/neg.crt") PUB=$PUB bash -s" > "$T/remote.out" 2>&1 <<'REMOTE'
set -uo pipefail
pass() { printf 'PASS  %-7s %s\n' "$1" "$2"; }
fail() { printf 'FAIL  %-7s %s\n' "$1" "$2"; }
info() { printf 'INFO  %-7s %s\n' "$1" "$2"; }
check() { local id=$1 msg=$2; shift 2; if "$@"; then pass "$id" "$msg"; else fail "$id" "$msg"; fi; }
APP=books-calibre-web EDGE=books-edge
PYIMG=python:3.12-slim
ORACLE=$HOME/code/calibre-web-ui-template/oracle
cleanup() {
  docker rm -f bdg-test-writer bdg-test-bystander bdg-test-control l3v-neg l3v-negbooks l3v-negplain l3v-echo l3v-edge l3v-edge-plain l3v-client >/dev/null 2>&1
  docker network rm l3v-books l3v-plain l3v-edgetest l3v-v6plain l3v-v6books >/dev/null 2>&1
  sudo -u books-keys rm -f /srv/books-iap-keys/.l3v-visibility 2>/dev/null
  sudo rm -rf /tmp/l3v /var/tmp/l3v-w2
  sudo setquota -u 2909 0 0 0 0 / 2>/dev/null
}
trap cleanup EXIT
docker image inspect $PYIMG >/dev/null 2>&1 || docker pull -q $PYIMG >/dev/null

# --- state of the two containers
for c in $APP $EDGE; do
  h=$(docker inspect -f '{{.State.Health.Status}}' $c 2>/dev/null)
  check HEALTH "$c is healthy [$h]" [ "$h" = healthy ]
done
mh=$(docker inspect -f '{{.State.Health.Status}} {{.RestartCount}}' mt-minecraft 2>/dev/null)
info MC "mt-minecraft: $mh, started $(docker inspect -f '{{.State.StartedAt}}' mt-minecraft)"

# --- A1-01 dedicated account
u=$(docker exec $APP sh -c 'grep ^Uid /proc/1/status' | awk '{print $2}')
nu=$(docker run --rm --runtime runc --entrypoint sh alpine:3.25 -c 'grep ^Uid /proc/1/status' | awk '{print $2}')
check A1-01a "app PID 1 runs as uid 2001 [$u] (negative control: a default container shows $nu)" [ "$u" = 2001 -a "$nu" = 0 ]
check A1-01b "uid 2001 is the account books [$(getent passwd 2001 | cut -d: -f1,7)]" [ "$(getent passwd 2001 | cut -d: -f1)" = books ]
sl=$(sudo -l -U books 2>&1); su=$(sudo -l -U ubuntu 2>&1)
check A1-01c "books may not sudo (negative control: ubuntu may)" sh -c "echo '$sl' | grep -q 'not allowed' && echo '$su' | grep -q '(ALL'"
g=$(id -nG books); check A1-01d "books is in no privileged group [$g]" sh -c "! echo '$g' | grep -qwE 'sudo|docker|adm|lxd'"
env=$(docker inspect -f '{{join .Config.Env " "}}' $APP)
check A1-01e "no PUID/PGID in the app's environment" sh -c "! echo '$env' | grep -qE 'PUID|PGID'"

# --- A1-02 capabilities, NNP, read-only root (both containers) and no setuid in the image
neg=$(docker run --rm --runtime runc --entrypoint sh alpine:3.25 -c 'grep -E "^(CapEff|NoNewPrivs)" /proc/1/status | tr -s "\t" " " | tr "\n" " "; touch /etc/x && echo etc-writable')
negro=$(docker run --rm --runtime runc --entrypoint sh alpine:3.25 -c "awk '\$2==\"/\" {split(\$4,o,\",\"); print o[1]}' /proc/mounts")
for c in $APP $EDGE; do
  s=$(docker exec $c sh -c 'grep -E "^(Uid|CapEff|NoNewPrivs)" /proc/1/status' | tr -s '\t' ' ' | tr '\n' ' ')
  check A1-02a "$c: CapEff 0 and NoNewPrivs 1 [$s] (negative control: default container [$neg])" \
    sh -c "echo '$s' | grep -q 'CapEff: 0000000000000000' && echo '$s' | grep -q 'NoNewPrivs: 1' && echo '$neg' | grep -q 'NoNewPrivs: 0' && echo '$neg' | grep -q etc-writable"
  # the mount flag, not a touch: under gVisor uid 2001 hits EACCES before EROFS could show
  w=$(docker exec $c sh -c "awk '\$2==\"/\" {split(\$4,o,\",\"); print o[1]}' /proc/mounts")
  check A1-02b "$c: root filesystem mounted read-only [$w] (negative control: default container root is [$negro])" [ "$w" = ro -a "$negro" = rw ]
  ro=$(docker inspect -f '{{.HostConfig.ReadonlyRootfs}} {{.HostConfig.CapDrop}} {{.HostConfig.SecurityOpt}}' $c)
  check A1-02c "$c: compose flags [$ro]" sh -c "echo '$ro' | grep -q '^true \[ALL\] \[no-new-privileges:true\]'"
done
eu=$(docker exec $EDGE sh -c 'grep ^Uid /proc/1/status' | awk '{print $2}')
check A1-02d "edge runs as uid 2002 [$eu]" [ "$eu" = 2002 ]
n=$(docker run --rm --runtime runc --network none --entrypoint sh "$(docker inspect -f '{{.Config.Image}}' $APP)" -c 'find / -xdev -type f -perm /6000 2>/dev/null | wc -l')
nb=$(docker run --rm --runtime runc --network none --entrypoint sh $PYIMG -c 'find / -xdev -type f -perm /6000 2>/dev/null | wc -l')
check A1-02e "no setuid/setgid file in the app image [$n] (negative control: $PYIMG has $nb)" [ "$n" = 0 -a "$nb" -gt 0 ]
sr=$(docker exec $APP python3 -c 'import os
try: os.setuid(0); print("setuid-ok")
except Exception as e: print(type(e).__name__)')
check A1-02f "setuid(0) inside the app fails [$sr]" [ "$sr" = PermissionError ]

# --- A1-03 / A1-04 / A1-14 network: probe every target from the app, the edge and controls
HOSTIPS=$(ip -4 -o addr show enp0s6 | awk '{print $4}' | cut -d/ -f1 | tr '\n' ' ')
D0=$(ip -4 -o addr show docker0 | awk '{print $4}' | cut -d/ -f1)
EGW=$(docker network inspect books-edge -f '{{(index .IPAM.Config 0).Gateway}}')
TARGETS="$(for h in $HOSTIPS; do printf '%s:22 %s:443 %s:8443 %s:25565 %s:53 %s:631 ' $h $h $h $h $h $h; done) $D0:22 $EGW:22 169.254.169.254:80 169.254.0.2:80 169.254.0.3:80 169.254.0.4:80 1.1.1.1:443 140.82.121.4:443 8.8.8.8:53 130.110.233.34:9444 79.72.55.195:443"
PROBE='import socket,sys
op=[]
for t in sys.argv[1:]:
    h,p=t.rsplit(":",1)
    try:
        s=socket.create_connection((h,int(p)),3); s.close(); op.append(t)
    except Exception: pass
try:
    socket.getaddrinfo("example.com",443); op.append("DNS:example.com")
except Exception: pass
print(" ".join(op) if op else "NONE")'
a=$(docker exec $APP python3 -c "$PROBE" $TARGETS)
check A1-03a "app reaches NOTHING: host, docker0, edge gateway, IMDS, 169.254.0.x, internet, DNS [open: $a]" [ "$a" = NONE ]
neg=$(docker run --rm --name l3v-neg --runtime runc $PYIMG python3 -c "$PROBE" $TARGETS)
check A1-03b "negative control: a throwaway on the default bridge reaches host:22, IMDS, the internet and DNS [open: $neg]" \
  sh -c "echo '$neg' | grep -q ':22' && echo '$neg' | grep -q '169.254.169.254:80' && echo '$neg' | grep -q '1.1.1.1:443' && echo '$neg' | grep -q DNS:"
imds=$(docker exec $APP python3 -c 'import socket
try: socket.create_connection(("169.254.169.254",80),3); print("CONNECTED")
except Exception as e: print(type(e).__name__)')
check A1-04 "IMDS from the app is a connection error, not a 404 [$imds]" [ "$imds" != CONNECTED ]
check A1-14 "external DNS does not resolve in the app" sh -c "! echo '$a' | grep -q DNS:"
e=$(docker exec $EDGE sh -c "for t in $D0:22 $EGW:22 1.1.1.1:443 169.254.169.254:80 140.82.121.4:443; do nc -z -w 3 \${t%:*} \${t#*:} 2>/dev/null && printf '%s ' \$t; done; echo")
check A1-03c "edge reaches nothing but the app (host, IMDS, internet blocked) [open: ${e:-none}]" [ -z "${e// /}" ]
ea=$(docker exec $EDGE sh -c 'nc -z -w 3 calibre-web 8083 && echo ok')
check A1-03d "edge still reaches calibre-web:8083 (positive control) [$ea]" [ "$ea" = ok ]
ad=$(ip -4 -o addr show br-books-app 2>/dev/null | wc -l); im=$(docker network inspect books-app -f '{{.Internal}} {{index .Options "com.docker.network.bridge.gateway_mode_ipv4"}}')
check A1-03e "books-app is internal+isolated [$im] and br-books-app has no host IPv4 address [$ad]" [ "$im" = "true isolated" -a "$ad" = 0 ]
# books_guard alone (independent of internal): a NORMAL network whose bridge is named br-books-*
docker network create -o com.docker.network.bridge.name=br-books-l3v l3v-books >/dev/null
docker network create -o com.docker.network.bridge.name=br-l3vplain l3v-plain >/dev/null
nb=$(docker run --rm --name l3v-negbooks --runtime runc --network l3v-books $PYIMG python3 -c "$PROBE" $D0:22 1.1.1.1:443 169.254.169.254:80 ${HOSTIPS%% *}:443)
np=$(docker run --rm --name l3v-negplain --runtime runc --network l3v-plain $PYIMG python3 -c "$PROBE" $D0:22 1.1.1.1:443 169.254.169.254:80 ${HOSTIPS%% *}:443)
# DNS still answers on a NORMAL bridge through Docker's embedded resolver (A1-14, accepted residual
# for the edge); that is why the app sits on the internal network, where it does not (A1-14 above).
nbt=$(echo "$nb" | sed 's/ *DNS:example.com//; s/^$/NONE/')
check A1-03f "books_guard by itself: normal net on br-books-l3v reaches no TCP target [$nbt]; same net on br-l3vplain reaches [$np] (negative control)" \
  sh -c "[ '$nbt' = NONE ] && echo '$np' | grep -q '1.1.1.1:443' && echo '$np' | grep -q '169.254.169.254:80'"
docker network rm l3v-books l3v-plain >/dev/null

# --- books-guard table and unit
t=$(sudo nft list tables | grep -c 'inet books_guard')
check GUARD-1 "exactly one table inet books_guard [$t]" [ "$t" = 1 ]
check GUARD-2 "books-guard.service enabled and active" sh -c 'systemctl is-enabled -q books-guard && systemctl is-active -q books-guard'
check GUARD-3 "the unit has no Requires= on Docker" sh -c '! systemctl cat books-guard | grep -q "^Requires="'
d=$(sudo nft list table inet books_guard | grep -o 'counter packets [0-9]*' | awk '{s+=$3} END {print s+0}')
info GUARD-4 "books_guard drop counters since load: $d packets"
check GUARD-5 "inet mcwall is present (untouched, other table)" sh -c 'sudo nft list table inet mcwall >/dev/null'
sudo nft -c -f /etc/books-guard/books-guard.nft && check GUARD-6 "reload is valid and idempotent (nft -c)" true

# --- A1-05 no runtime supply chain
ep=$(docker inspect -f '{{json .Config.Entrypoint}} {{json .Config.Cmd}}' $APP)
check A1-05a "DOCKER_MODS / S6_STAGE2_HOOK empty or absent, no s6 entrypoint [$ep]" \
  sh -c "! echo '$env' | grep -qE '(DOCKER_MODS|S6_STAGE2_HOOK)=[^ ]' && echo '$ep' | grep -q 'cps.py' && ! echo '$ep' | grep -qE '/init|s6'"
ml=$(docker logs $APP 2>&1 | grep -c 'mod-init'); ctl=$(printf '[mod-init] Downloading linuxserver/mods\n' | grep -c 'mod-init')
check A1-05b "app logs show no mod-init [$ml] (pattern control on a sample line: $ctl)" [ "$ml" = 0 -a "$ctl" = 1 ]
v=$(docker exec $APP sh -c 'ebook-convert --version 2>/dev/null || /opt/calibre/ebook-convert --version' 2>/dev/null | head -1)
check A1-05c "calibre baked into the image [$v]" sh -c "echo '$v' | grep -qE 'calibre [0-9]+\.[0-9]+'"

# --- A1-08 blast radius
check A1-08 "books cannot read ubuntu's OCI config (negative control: ubuntu can)" \
  sh -c 'sudo -u books test -r /home/ubuntu/.oci/config 2>/dev/null; a=$?; sudo -u ubuntu test -r /home/ubuntu/.oci/config; b=$?; [ $a != 0 ] && [ $b = 0 ]'

# --- A1-09 ImageMagick allow-list
mi=$(docker exec $APP sh -c 'cd /tmp && printf "<?xml version=\"1.0\"?><image><read filename=\"/etc/passwd\"/></image>" > l3v.msl && python3 -c "
from wand.image import Image
try:
    Image(filename=\"msl:/tmp/l3v.msl\"); print(\"msl-allowed\")
except Exception as e: print(type(e).__name__)
for f in (\"svg\",\"pdf\",\"text\",\"ephemeral\"):
    try: Image(filename=f+\":/tmp/l3v.msl\"); print(f+\"-allowed\")
    except Exception as e: print(f+\"-\"+type(e).__name__)
with Image(width=8, height=8) as i:
    i.format=\"png\"; b=i.make_blob()
with Image(blob=b, format=\"png\") as j:
    j.format=\"jpeg\"; print(\"png-jpeg-ok\", len(j.make_blob()) > 0)
"; rm -f l3v.msl' 2>&1 | tr '\n' ' ')
check A1-09a "wand refuses MSL, SVG, PDF, TEXT, EPHEMERAL [$mi]" sh -c "! echo '$mi' | grep -q allowed && echo '$mi' | grep -q PolicyError"
check A1-09b "wand still reads PNG and writes JPEG (positive control)" sh -c "echo '$mi' | grep -q 'png-jpeg-ok True'"
pol=$(docker exec $APP sh -c 'cat /etc/ImageMagick-*/policy.xml' | tr -s ' \n' ' ')
check A1-09c "ImageMagick policy file: coder none on * and delegate none on * (allow-list)" \
  sh -c "echo '$pol' | grep -q 'domain=\"coder\" rights=\"none\" pattern=\"\*\"' && echo '$pol' | grep -q 'domain=\"delegate\" rights=\"none\" pattern=\"\*\"'"

# --- A1-10 gVisor
rt=$(docker inspect -f '{{.HostConfig.Runtime}}' $APP); k=$(docker exec $APP uname -r); hk=$(uname -r)
check A1-10 "app runtime runsc [$rt], kernel inside [$k] (negative control: host/runc kernel [$hk])" \
  sh -c "[ '$rt' = runsc ] && echo '$k' | grep -q gvisor && ! echo '$hk' | grep -q gvisor"
check A1-10b "daemon.json holds only the runsc runtime and validates" \
  sh -c 'sudo python3 -c "import json;d=json.load(open(\"/etc/docker/daemon.json\"));assert list(d)==[\"runtimes\"] and list(d[\"runtimes\"])==[\"runsc\"]" && sudo dockerd --validate --config-file /etc/docker/daemon.json >/dev/null 2>&1'

# --- A1-12 data permissions
m=$(sudo stat -c '%a %U:%G' /srv/books/library); mc=$(sudo stat -c '%a %U:%G' /srv/books/config)
ww=$(sudo find /srv/books \( -perm /0002 -o ! -user books \) -print | wc -l)
check A1-12a "library [$m] and config [$mc] are (2)750 books:books; world-writable or foreign-owned paths: $ww" \
  sh -c "[ '${m#2}' = '750 books:books' ] && [ '${mc#2}' = '750 books:books' ] && [ $ww = 0 ]"
nt=$(mktemp -d); chmod 777 "$nt"
sudo -u opc touch /srv/books/library/.l3v 2>/dev/null; a=$?; sudo -u opc touch "$nt/x" 2>/dev/null; b=$?; sudo rm -rf "$nt"
check A1-12b "opc cannot write into the library (negative control: opc writes into a 777 dir: rc=$b)" [ $a != 0 -a $b = 0 ]
sudo test -e /srv/books/library/.l3v && sudo rm -f /srv/books/library/.l3v
check A1-12c "ubuntu reads the data through group books (backup path)" sh -c 'sudo -u ubuntu -g books test -r /srv/books/config/app.db'

# --- C4 IAP keys
kf=/srv/books-iap-keys/public_key.json
ko=$(sudo stat -c '%U %a' $kf 2>/dev/null); age=$(( $(date +%s) - $(stat -c %Y $kf 2>/dev/null || echo 0) ))
kn=$(python3 -c "import json;print(len(json.load(open('$kf'))))" 2>/dev/null)
check C4-1 "key file valid with $kn keys, owner/mode [$ko], age ${age}s < 7200" sh -c "[ '${kn:-0}' -ge 1 ] && [ '$ko' = 'books-keys 644' ] && [ $age -lt 7200 ]"
check C4-2 "key timer enabled and active" sh -c 'systemctl is-enabled -q books-iap-keys.timer && systemctl is-active -q books-iap-keys.timer'
ik=$(docker exec $APP python3 -c "import json;print(len(json.load(open('/run/iap-keys/public_key.json'))))" 2>&1)
iw=$(docker exec $APP sh -c "awk '\$2==\"/run/iap-keys\" {split(\$4,o,\",\"); print o[1]}' /proc/mounts")
check C4-3 "app reads the keys at /run/iap-keys [$ik] through a read-only mount [$iw]" sh -c "[ '$ik' = '$kn' ] && [ '$iw' = ro ]"
sudo -u books-keys sh -c 'echo l3v-$$ > /srv/books-iap-keys/.l3v-visibility'; want=$(sudo cat /srv/books-iap-keys/.l3v-visibility)
sleep 1; got=$(docker exec $APP cat /run/iap-keys/.l3v-visibility 2>&1)
check C4-4 "a file the host timer writes is visible inside gVisor at once [$got]" [ "$got" = "$want" ]
st=$(/usr/local/libexec/books-iap-keys-fetch --self-test 2>&1 | tr '\n' ' ')
check C4-5 "fetcher validator: good accepted, 6 bad inputs refused" sh -c "echo '$st' | grep -q 'PASS good' && [ \$(echo '$st' | grep -o 'PASS' | wc -l) = 7 ] && ! echo '$st' | grep -q FAIL"

# --- A3-06 / C2 headers: the REAL edge config against an echo upstream, with a throwaway pin
mkdir -p /tmp/l3v/nginx /tmp/l3v/certs /tmp/l3v/plain
cp $ORACLE/nginx/* /tmp/l3v/nginx/; printf '%s 1;\n' "$NEGFP" > /tmp/l3v/nginx/client-pins.map
cp -r /tmp/l3v/nginx/. /tmp/l3v/plain/; printf 'proxy_http_version 1.1;\n' > /tmp/l3v/plain/proxy-headers.inc
sudo cp /srv/books-edge/certs/server.crt /srv/books-edge/certs/ca.crt /tmp/l3v/certs/
sudo cp /srv/books-edge/certs/server.key /tmp/l3v/certs/; sudo chown -R 2002:2002 /tmp/l3v/certs; sudo chmod 0400 /tmp/l3v/certs/server.key
chmod 755 /tmp/l3v /tmp/l3v/nginx /tmp/l3v/plain; chmod 644 /tmp/l3v/nginx/* /tmp/l3v/plain/* /tmp/l3v/neg.crt /tmp/l3v/ca.crt; chmod 644 /tmp/l3v/neg.key
docker network create --internal l3v-edgetest >/dev/null
docker run -d --name l3v-echo --runtime runc --network l3v-edgetest --network-alias calibre-web $PYIMG python3 -c '
import http.server, json
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        b=json.dumps({k.lower(): v for k, v in self.headers.items()}).encode()
        self.send_response(200); self.send_header("Content-Length", str(len(b))); self.end_headers(); self.wfile.write(b)
http.server.ThreadingHTTPServer(("", 8083), H).serve_forever()' >/dev/null
EIMG=$(docker inspect -f '{{.Config.Image}}' $EDGE)
for v in edge:nginx edge-plain:plain; do
  docker run -d --name l3v-${v%%:*} --runtime runc --network l3v-edgetest --user 2002:2002 --read-only \
    --tmpfs /var/cache/nginx:uid=2002 --tmpfs /var/run:uid=2002 --tmpfs /tmp:uid=2002 \
    -v /tmp/l3v/${v#*:}/books-edge.conf:/etc/nginx/conf.d/default.conf:ro -v /tmp/l3v/${v#*:}:/etc/nginx/books:ro \
    -v /tmp/l3v/certs:/etc/nginx/books-certs:ro "$EIMG" >/dev/null
done
sleep 3
CLIENT='import json,ssl,sys,http.client
c=ssl.create_default_context(cafile="/c/ca.crt"); c.check_hostname=False; c.load_cert_chain("/c/neg.crt","/c/neg.key")
h=http.client.HTTPSConnection(sys.argv[1],9444,context=c,timeout=10)
h.putrequest("GET","/login",skip_host=True)
for k,v in [("Host",sys.argv[2]),("X-Forwarded-For","1.2.3.4"),("X-Books-Client-Ip","203.0.113.7"),("X-Goog-Authenticated-User-Email","accounts.google.com:evil@multitecua.com"),("Forwarded","for=1.2.3.4"),("X-Script-Name","/evil"),("X-Remote-User","admin"),("Authorization","Basic YWRtaW46YWRtaW4="),("X-Forwarded-Host","evil.example"),("X-Goog-IAP-JWT-Assertion","jwt.passes.through")]:
    h.putheader(k,v)
h.endheaders(); r=h.getresponse(); b=r.read().decode()
print(r.status, b if r.status==200 else "")'
H=$(docker run --rm --name l3v-client --runtime runc --network l3v-edgetest -v /tmp/l3v:/c:ro $PYIMG python3 -c "$CLIENT" l3v-edge "$PUB")
HP=$(docker run --rm --runtime runc --network l3v-edgetest -v /tmp/l3v:/c:ro $PYIMG python3 -c "$CLIENT" l3v-edge-plain "$PUB")
HE=$(docker run --rm --runtime runc --network l3v-edgetest -v /tmp/l3v:/c:ro $PYIMG python3 -c "$CLIENT" l3v-edge evil.example)
hv() { python3 -c "import json,sys; d=json.loads(sys.argv[1].split(' ',1)[1] or '{}'); print(d.get(sys.argv[2],'<absent>'))" "$1" "$2" 2>/dev/null; }
ok=1; for kv in "host=$PUB" "x-forwarded-for=203.0.113.7" "x-forwarded-proto=https" "x-goog-authenticated-user-email=<absent>" \
  "forwarded=<absent>" "x-script-name=<absent>" "x-remote-user=<absent>" "authorization=<absent>" "x-books-client-ip=<absent>" \
  "x-forwarded-host=$PUB" "x-goog-iap-jwt-assertion=jwt.passes.through"; do
  got=$(hv "$H" "${kv%%=*}"); [ "$got" = "${kv#*=}" ] || { ok=0; echo "      header ${kv%%=*}: got '$got' want '${kv#*=}'"; }
done
pl=$(hv "$HP" x-forwarded-for)/$(hv "$HP" host)/$(hv "$HP" x-goog-authenticated-user-email)
check A3-06c "edge sends constant Host, XFF only from X-Books-Client-Ip, identity headers blanked, JWT passed [status ${H%% *}] (negative control without the header rules leaks: $pl)" \
  sh -c "[ $ok = 1 ] && [ '${H%% *}' = 200 ] && echo '$pl' | grep -q 'evil@multitecua.com' && echo '$pl' | grep -q '1.2.3.4'"
check A3-06d "same throwaway pin with Host evil.example -> 421 [${HE%% *}]" [ "${HE%% *}" = 421 ]
cfg=$(docker exec $EDGE nginx -T 2>/dev/null)
check C3-2 "edge config: TLS 1.3 only, 500M, no request buffering, streaming + 3600 s on downloads" \
  sh -c "echo \"\$0\" | grep -q 'ssl_protocols *TLSv1.3;' && echo \"\$0\" | grep -q 'client_max_body_size 500M' && echo \"\$0\" | grep -q 'proxy_request_buffering off' && echo \"\$0\" | grep -q 'proxy_read_timeout 3600s'" "$cfg"

# --- F2: the gaps V2 listed (edge runtime, IPv6, memswap, binds, disk bound, start order after a reboot)
ert=$(docker inspect -f '{{.HostConfig.Runtime}}' $EDGE); ek=$(docker exec $EDGE uname -r)
check V2-03 "edge runtime runsc [$ert], kernel inside [$ek] (negative control: host kernel [$hk])" \
  sh -c "[ '$ert' = runsc ] && echo '$ek' | grep -q gvisor && ! echo '$hk' | grep -q gvisor"

H6=$(ip -6 -o addr show enp0s6 scope global | awk '{print $4}' | cut -d/ -f1 | head -1)
P6='import socket,sys
op=[]
for t in sys.argv[1:]:
    h,p=t.rsplit("/",1)
    try:
        s=socket.create_connection((h,int(p)),3); s.close(); op.append(t)
    except Exception: pass
print(" ".join(op) if op else "NONE")'
T6="$H6/22 2606:4700:4700::1111/443 2001:4860:4860::8888/443 fd4d:6d63:7466::1/22"
a6=$(docker exec $APP python3 -c "$P6" $T6)
e6=$(docker exec $EDGE sh -c "for t in $T6; do nc -z -w 3 \${t%/*} \${t#*/} 2>/dev/null && printf '%s ' \$t; done; echo")
docker network create --ipv6 --subnet fd00:f2f2:1::/64 -o com.docker.network.bridge.name=br-l3v6plain l3v-v6plain >/dev/null
docker network create --ipv6 --subnet fd00:f2f2:2::/64 -o com.docker.network.bridge.name=br-books-l3v6 l3v-v6books >/dev/null
n6=$(docker run --rm --runtime runc --network l3v-v6plain $PYIMG python3 -c "$P6" $T6)
b6=$(docker run --rm --runtime runc --network l3v-v6books $PYIMG python3 -c "$P6" $T6)
docker network rm l3v-v6plain l3v-v6books >/dev/null
check V2-IPv6a "app and edge reach no IPv6 target [app: $a6] [edge: ${e6:-NONE}] (negative control: a throwaway on an IPv6 network reaches [$n6])" \
  sh -c "[ '$a6' = NONE ] && [ -z '${e6// /}' ] && [ '$n6' != NONE ]"
check V2-IPv6b "books_guard drops IPv6 too: the same IPv6 network named br-books-* reaches [$b6]" [ "$b6" = NONE ]

for c in $APP $EDGE; do
  ms=$(docker inspect -f '{{.HostConfig.Memory}} {{.HostConfig.MemorySwap}}' $c)
  check V2-swap "$c: memory limit = memory+swap limit, no swap beyond it [$ms]" sh -c "set -- $ms; [ \$1 -gt 0 ] && [ \$1 = \$2 ]"
done
nid=$(docker create --memory 64m alpine:3.25 true); nms=$(docker inspect -f '{{.HostConfig.Memory}} {{.HostConfig.MemorySwap}}' $nid); docker rm $nid >/dev/null
check V2-swapc "negative control: --memory alone gives memory+swap twice the memory [$nms]" sh -c "set -- $nms; [ \$2 = \$((\$1 * 2)) ]"

mt=$(docker inspect -f '{{range .HostConfig.Mounts}}{{.Source}}={{.Type}} {{end}}|{{json .HostConfig.Binds}}' $APP)
check V2-bind "the app's data binds are --mount style, which Docker never creates on the host [$mt]" \
  sh -c "echo '$mt' | grep -q '/srv/books/config=bind' && echo '$mt' | grep -q '/srv/books/library=bind' && ! echo '$mt' | cut -d'|' -f2 | grep -q /srv/books"
miss=/tmp/l3v-missing-$$
docker run --rm --runtime runc --mount type=bind,source=$miss/a,target=/x alpine:3.25 true >/dev/null 2>&1; ma=$?; ta=$(test -e $miss/a && echo created || echo absent)
docker run --rm --runtime runc -v $miss/b:/x alpine:3.25 true >/dev/null 2>&1; mb=$?; tb=$(test -e $miss/b && echo created || echo absent); sudo rm -rf $miss
check V2-bindc "a --mount bind to a missing folder fails [rc $ma] and creates nothing [$ta] (negative control: -v creates it [rc $mb, $tb])" \
  [ $ma != 0 -a "$ta" = absent -a $mb = 0 -a "$tb" = created ]

# V2-01 (F6, D29): no file system of its own; a write-speed limit plus books-disk-guard bound the disk
cg() { local id; id=$(docker inspect -f '{{.Id}}' "$1"); find /sys/fs/cgroup -maxdepth 3 -type d -name "*$id*" 2>/dev/null | head -1; }
aio=$(cat "$(cg $APP)/io.max" 2>/dev/null | tr '\n' ' '); eio=$(cat "$(cg $EDGE)/io.max" 2>/dev/null | tr '\n' ' ')
check V2-01a "the app's cgroup caps writes to the disk [${aio:-none}] (negative control: the edge has no cap [${eio:-none}])" \
  sh -c "echo '$aio' | grep -q 'wbps=26214400' && ! echo '$eio' | grep -q 'wbps=[0-9]'"
bps=$(docker inspect -f '{{range .HostConfig.BlkioDeviceWriteBps}}{{.Path}}:{{.Rate}}{{end}}' $APP)
# each run writes its OWN file: on cgroup v2 a file's writeback stays charged to the cgroup that first
# dirtied it, so reusing a name would make the control inherit the limited run's cap
wr() { docker run --rm --runtime runsc $2 -v /var/tmp/l3v-wr:/w $PYIMG sh -c "dd if=/dev/zero of=/w/$1 bs=1M count=100 conv=fsync 2>&1 | tail -1" | grep -o '[0-9.]* [MG]B/s'; }
sudo install -d -m 0777 /var/tmp/l3v-wr
wl=$(wr limited "--device-write-bps ${bps%%:*}:${bps##*:}"); wn=$(wr control ""); sudo rm -rf /var/tmp/l3v-wr
check V2-01b "a gVisor container with the app's limit [$bps] writes at [$wl] (negative control: without it [$wn])" \
  sh -c "echo '$wl' | awk '{exit !(\$2==\"MB/s\" && \$1 <= 30)}' && echo '$wn' | awk '{exit !(\$2==\"GB/s\" || \$1 > 60)}'"
gl=$(systemctl show -p ExecMainExitTimestampMonotonic --value books-disk-guard.service); up=$(awk '{printf "%d", $1*1e6}' /proc/uptime)
check V2-01c "books-disk-guard.timer enabled and active, last tick $(( (up - ${gl:-0}) / 1000000 )) s ago, installed config = repo config" \
  sh -c "systemctl is-enabled -q books-disk-guard.timer && systemctl is-active -q books-disk-guard.timer && [ $(( (up - ${gl:-0}) / 1000000 )) -lt 180 ] && cmp -s /etc/books-disk-guard.conf $ORACLE/disk-guard/books-disk-guard.conf && cmp -s /usr/local/sbin/books-disk-guard $ORACLE/disk-guard/books-disk-guard"
gs=$(/usr/local/sbin/books-disk-guard status 2>&1 | tr '\n' ' '); gsr=$(/usr/local/sbin/books-disk-guard status >/dev/null 2>&1; echo $?)
check V2-01d "the guard is not holding the app [$gs]" [ "$gsr" = 0 ]
gb=$(sudo -n /usr/local/sbin/books-disk-guard budget 2>&1 | tr '\n' ' ')
check V2-01e "worst case (an instant fill to the quota) leaves more than 10 GB free on / [$gb]" sudo -n /usr/local/sbin/books-disk-guard budget
st=$(/usr/local/sbin/books-disk-guard --self-test 2>&1); stl=$(echo "$st" | tail -1)
check V2-01f "guard self-test: throwaway writer stopped, bystander left alone, marker holds, Minecraft-like growth ignored, write goes on with no guard [$stl]" \
  sh -c "echo '$stl' | grep -q 'all passed' && echo '$st' | grep -q '^PASS  control'"
sed 's/^  tick) tick ;;/  tick) : ;;/' /usr/local/sbin/books-disk-guard > /tmp/l3v/bdg-broken; chmod +x /tmp/l3v/bdg-broken
sn=$(/tmp/l3v/bdg-broken --self-test 2>&1 | tail -1)
check V2-01g "negative control: the same self-test against a guard that never acts fails [$sn]" sh -c "echo '$sn' | grep -q 'failed' && ! echo '$sn' | grep -q 'all passed'"

# W2-01 (F7): fallocate jumps over the write cap, so the books account has an ext4 user quota on /
qs=$(/usr/local/sbin/books-quota status 2>&1); qr=$?
sed 's/^QUOTA_BLOCK_GB=.*/QUOTA_BLOCK_GB=31/' /etc/books-disk-guard.conf > /tmp/l3v/bq-wrong.conf
/usr/local/sbin/books-quota --config /tmp/l3v/bq-wrong.conf status >/dev/null 2>&1; qn=$?
check W2-01a "quota enforced for uid 2001 on / as configured, unit enabled for boot [$qs] (negative control: status against other numbers fails [rc $qn])" \
  sh -c "[ $qr = 0 ] && [ $qn != 0 ] && systemctl is-enabled -q books-quota.service"
# the attack itself, on the real root: throwaway uid 2909 with a 100 MB / 100-file quota, gVisor, the app's write cap
sudo install -d -m 0777 /var/tmp/l3v-w2
sudo setquota -u 2909 0 102400 0 100 /
fa() { # uid size_mb name
  docker run --rm --runtime runsc --device-write-bps ${bps%%:*}:${bps##*:} --user $1:$1 --cap-drop ALL --security-opt no-new-privileges \
    -v /var/tmp/l3v-w2:/w $PYIMG python3 -c "
import os,errno
f=os.open('/w/$3',os.O_CREAT|os.O_WRONLY,0o640)
try: os.posix_fallocate(f,0,$2*1024*1024); print('ok')
except OSError as e: print(errno.errorcode[e.errno])" 2>&1 | tail -1; }
# the positive control first: a refused fallocate keeps what it got (up to the quota), so every step starts empty
r2=$(fa 2909 10 small-2909); sudo find /var/tmp/l3v-w2 -mindepth 1 -delete
f0=$(df -B1M --output=avail / | tail -1); r1=$(fa 2909 1024 big-2909); fb=$(df -B1M --output=avail / | tail -1)
sudo find /var/tmp/l3v-w2 -mindepth 1 -delete; f1=$(df -B1M --output=avail / | tail -1)
r3=$(fa 2908 1024 big-2908); f3=$(df -B1M --output=avail / | tail -1); sudo find /var/tmp/l3v-w2 -mindepth 1 -delete
sm=$(docker run --rm --runtime runsc --user 2909:2909 -v /var/tmp/l3v-w2:/w $PYIMG python3 -c "
import os,errno
os.makedirs('/w/many',exist_ok=True); n=0
try:
  for i in range(300): open('/w/many/%d'%i,'w').close(); n+=1
  print('ok',n)
except OSError as e: print(errno.errorcode[e.errno],n)" 2>&1 | tail -1)
sudo rm -rf /var/tmp/l3v-w2; sudo setquota -u 2909 0 0 0 0 /
check W2-01b "fallocate 1 GB as a quota-limited uid in gVisor with the app's cap: [$r1], / lost $((f0 - fb)) MB (positive control: 10 MB [$r2]; negative control: an unlimited uid [$r3], / lost $((f1 - f3)) MB)" \
  sh -c "[ '$r1' = EDQUOT ] && [ $((f0 - fb)) -le 150 ] && [ '$r2' = ok ] && [ '$r3' = ok ] && [ $((f1 - f3)) -ge 900 ]"
check W2-01c "many small files stop at the file limit [$sm]" sh -c "echo '$sm' | grep -q '^EDQUOT'"

# start order after a reboot: what must hold, read from systemd and Docker (the reboot itself is the orchestrator's)
da=$(systemctl show docker.service -p After --value)
check BOOT-1 "docker.service starts after books-guard.service [$(echo "$da" | tr ' ' '\n' | grep -c books-guard)] (negative control: not after books-iap-keys.service [$(echo "$da" | tr ' ' '\n' | grep -c books-iap-keys)])" \
  sh -c "echo '$da' | tr ' ' '\n' | grep -qx books-guard.service && ! echo '$da' | tr ' ' '\n' | grep -qx books-iap-keys.service"
check BOOT-2 "books-guard, the key timer and the disk guard are enabled for boot; the keys file lives on disk, not in /run" \
  sh -c 'systemctl is-enabled -q books-guard.service && systemctl is-enabled -q books-iap-keys.timer && systemctl is-enabled -q books-disk-guard.timer && [ "$(df --output=target /srv/books-iap-keys | tail -1)" != /run ]'
rp=$(docker inspect -f '{{.HostConfig.RestartPolicy.Name}}' $APP $EDGE | tr '\n' ' ')
nid=$(docker create alpine:3.25 true); nrp=$(docker inspect -f '{{.HostConfig.RestartPolicy.Name}}' $nid); docker rm $nid >/dev/null
check BOOT-3 "both containers come back by themselves [$rp] (negative control: a plain container would not [$nrp])" \
  sh -c "[ '$rp' = 'unless-stopped unless-stopped ' ] && [ '$nrp' = no ]"
nets=$(for n in books-app books-edge; do docker network inspect -f '{{.Name}}={{index .Options "com.docker.network.bridge.name"}}' $n; done | tr '\n' ' ')
check BOOT-4 "both networks persist with their pinned bridge names, which the guard matches [$nets]" \
  sh -c "echo '$nets' | grep -q 'books-app=br-books-app' && echo '$nets' | grep -q 'books-edge=br-books-edge'"

hc=$(bash $ORACLE/health-check.sh --self-test 2>&1 | tail -1)
check HC-1 "health-check.sh self-test: each threshold, forced, gives its WARN [$hc]" sh -c "echo '$hc' | grep -q '^PASS'"
hr=$(bash $ORACLE/health-check.sh 2>&1 | grep -E '^(WARN|FAIL)' | tr '\n' ' ')
info HC-2 "health-check.sh now: ${hr:-all PASS}"

# --- other lanes / orchestrator (not counted)
info A1-06 "kernel $(uname -r); reboot-required: $(test -e /run/reboot-required && echo yes || echo no) (orchestrator, Minecraft window)"
info A1-11 "backup O_NOFOLLOW is L4's (bin/qpc-books-backup)"
info A1-13 "listeners on :631: $(ss -tln | grep -c ':631 ') (CUPS removal is the orchestrator's call)"
REMOTE
cat "$T/remote.out"
rp=$(grep -c '^PASS' "$T/remote.out"); rf=$(grep -c '^FAIL' "$T/remote.out")
[ "$rp" -gt 20 ] || { echo "FAIL  REMOTE  the VM part did not run to the end ($rp passes)"; rf=$((rf + 1)); }
PASSES=$((PASSES + rp)); FAILS=$((FAILS + rf))
if [ "$DEVICE_ON" = 1 ] || "$SSH" 'docker container inspect books-device >/dev/null 2>&1'; then
  echo "== inside: the device service"; inside_vm() { "$SSH" 'bash -s inside' <"$HERE/verify-device.sh"; }; device_part inside inside_vm
fi
echo
echo "RESULT: $PASSES passed, $FAILS failed"
[ "$FAILS" = 0 ]
