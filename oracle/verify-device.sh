#!/bin/bash
# verify-device.sh - proves the e-reader door (device-edge.conf, books-device) is shut off from everything else: issue 1 of
# mt-books, S2, S6, S10; contracts KC1, KC6-KC8. Every check has its negative control beside it.
#
#   verify-device.sh outside   from where the certificates are: BOOKS_PKI with ca.crt, gate.{crt,key} (the website's) and
#                              device.{crt,key} (the e-readers'); BOOKS_EDGE_IP, BOOKS_EDGE_PORT (9444)
#   verify-device.sh inside    on the Docker host. DEVICE_RUNTIME (runsc), PYIMG (python:3.12-slim),
#                              QUICK=1 = only what can be read without starting a container
#
# verify-containment.sh runs both against the VM. test-device-edge.sh runs both on a throwaway copy of the stack, and
# then again with each defence removed, when they must fail. Exit 0 = every check passed. Changes nothing.
set -uo pipefail
FAILS=0 PASSES=0
check() { local id=$1 msg=$2; shift 2; if "$@"; then PASSES=$((PASSES + 1)); printf 'PASS  %-7s %s\n' "$id" "$msg"
          else FAILS=$((FAILS + 1)); printf 'FAIL  %-7s %s\n' "$id" "$msg"; fi; }
finish() { echo "DEVICE ($1): $PASSES passed, $FAILS failed"; [ "$FAILS" = 0 ]; exit; }
BOOKS=${BOOKS_PUBLIC_HOST:-books.multitecua.com} READER=koreader.multitecua.com

outside() {
  local pki=${BOOKS_PKI:?} ip=${BOOKS_EDGE_IP:?} port=${BOOKS_EDGE_PORT:-9444} sni=books-origin.multitec.internal
  local base=https://$sni:$port T; T=$(mktemp -d); trap 'rm -rf "'"$T"'"' EXIT
  req() { # req <gate|device|none> <host> <path> [curl args] -> status
    local who=$1 host=$2 path=$3; shift 3; local auth=()
    [ "$who" = none ] || auth=(--cert "$pki/$who.crt" --key "$pki/$who.key")
    curl -s --path-as-is -o "$T/body" -w '%{http_code}' --max-time 20 --cacert "$pki/ca.crt" --resolve "$sni:$port:$ip" \
      "${auth[@]}" -H "Host: $host" "$@" "$base$path" 2>/dev/null; }
  local r c
  # the four combinations
  r=$(req gate "$BOOKS" /health);   check DEV-1 "website certificate, website host -> 200 [$r]" [ "$r" = 200 ]
  r=$(req device "$READER" /opds);  check DEV-2 "device certificate, device host, no pass -> 401 from books-device [$r]" [ "$r" = 401 ]
  r=$(req device "$BOOKS" /health); check DEV-3 "device certificate, website host -> 403 [$r] (controls: DEV-1, DEV-2)" [ "$r" = 403 ]
  r=$(req gate "$READER" /opds);    check DEV-4 "website certificate, device host -> 403 [$r] (controls: DEV-1, DEV-2)" [ "$r" = 403 ]
  r=$(req device evil.example /opds); check DEV-5 "device certificate, unknown host -> 403 [$r]" [ "$r" = 403 ]
  r=$(req none "$READER" /opds);    check DEV-6 "no certificate, device host -> refused [$r]" [ "$r" != 401 -a "$r" != 200 ]
  r=$(req device "$READER" /opds --tls-max 1.2); check DEV-7 "TLS 1.2 on the device host -> refused [$r] (control: DEV-2)" [ "$r" = 000 ]
  # one connection, two hosts: what the first host allowed must not carry over to the second
  c() { curl -s -v --max-time 20 --cacert "$pki/ca.crt" --resolve "$sni:$port:$ip" --cert "$pki/$1.crt" --key "$pki/$1.key" \
        -o /dev/null -w '%{http_code} ' -H "Host: $2" "$base$3" --next -s -v --max-time 20 --cacert "$pki/ca.crt" --resolve "$sni:$port:$ip" \
        --cert "$pki/$1.crt" --key "$pki/$1.key" -o /dev/null -w '%{http_code}' -H "Host: $4" "$base$5" 2>"$T/v"; }
  r=$(c gate "$BOOKS" /health "$READER" /opds); n=$(grep -ci 're-using existing' "$T/v")
  check DEV-8 "same connection [reused: $n], website certificate: website then device host [$r]" [ "$r" = "200 403" -a "$n" -ge 1 ]
  r=$(c device "$READER" /opds "$BOOKS" /health); n=$(grep -ci 're-using existing' "$T/v")
  check DEV-9 "same connection [reused: $n], device certificate: device then website host [$r]" [ "$r" = "401 403" -a "$n" -ge 1 ]
  # a resumed TLS session still belongs to the certificate that opened it
  tls() { # tls <cert> <host> <path> <in|out>
    local s=(-sess_out "$T/sess"); [ "$4" = in ] && s=(-sess_in "$T/sess")
    { printf 'GET %s HTTP/1.1\r\nHost: %s\r\nConnection: close\r\n\r\n' "$3" "$2"; } | timeout 15 openssl s_client -connect "$ip:$port" \
      -servername $sni -CAfile "$pki/ca.crt" -cert "$pki/$1.crt" -key "$pki/$1.key" "${s[@]}" -ign_eof 2>/dev/null >"$T/tls"
    printf '%s %s' "$(grep -q '^Reused, TLSv1.3' "$T/tls" && echo resumed || echo new)" "$(grep -ao 'HTTP/1.1 [0-9]*' "$T/tls" | head -1 | cut -d' ' -f2)"; }
  r="$(tls gate "$BOOKS" /health out), $(tls gate "$READER" /opds in)"
  check DEV-10 "TLS session opened with the website certificate, resumed on the device host [$r]" [ "$r" = "new 200, resumed 403" ]
  r="$(tls device "$READER" /opds out), $(tls device "$BOOKS" /health in)"
  check DEV-11 "TLS session opened with the device certificate, resumed on the website host [$r]" [ "$r" = "new 401, resumed 403" ]
  # nothing of the website exists on the device host
  c=""; for p in / /login /health /admin/view /opds/ /opds/search /download/1/epub/1 /f/ /f/../opds /f/x.epub /static/css/style.css /%6fpds /opds?x=1 //opds; do
    r=$(req device "$READER" "$p"); [ "$r" = 404 ] && [ "$(cat "$T/body")" = "Not found." ] || c="$c $p=$r"; done
  check DEV-12 "fifteen other paths on the device host -> the same 404 (control: DEV-2) [other answers:${c:- none}]" [ -z "$c" ]
  c=""; for m in POST PUT DELETE PATCH OPTIONS PROPFIND; do r=$(req device "$READER" /opds -X $m); [ "$r" = 404 ] || c="$c $m=$r"; done
  check DEV-13 "six other methods -> 404 [other answers:${c:- none}]" [ -z "$c" ]
  r=$(req device "$READER" /opds -H 'X-Goog-IAP-JWT-Assertion: a.b.c' -H 'X-Goog-Authenticated-User-Email: accounts.google.com:a@multitecua.com' -H 'Cookie: session=x')
  check DEV-14 "Google headers and a cookie open nothing on the device host -> 401 [$r]" [ "$r" = 401 ]
  finish outside
}

inside() {
  local D=books-device APP=books-calibre-web EDGE=books-edge rt=${DEVICE_RUNTIME:-runsc} py=${PYIMG:-python:3.12-slim}
  docker image inspect "$py" >/dev/null 2>&1 || docker pull -q "$py" >/dev/null
  f() { docker container inspect -f "$2" "$1" 2>/dev/null; }
  local h u o n m ms e id
  h=$(f $D '{{.State.Health.Status}}'); check DEV-20 "books-device is healthy: alive, snapshot fresh [$h]" [ "$h" = healthy ]
  u=$(f $D '{{.Config.User}}'); o=$(getent passwd "${u%%:*}" | cut -d: -f1)
  check DEV-21 "runs as its own uid, group 2001 [$u]; on this host that uid is [${o:-nobody}] (books-keys could rewrite the IAP keys)" \
    [ "${u#*:}" = 2001 -a "${u%%:*}" != 2001 -a "${u%%:*}" != 2002 -a "${u%%:*}" != 0 -a \( -z "$o" -o "$o" = books-device \) ]
  h=$(f $D '{{.HostConfig.ReadonlyRootfs}} {{.HostConfig.CapDrop}} {{.HostConfig.SecurityOpt}} {{.HostConfig.Privileged}}')
  check DEV-22 "read-only root, no capability, no new privileges [$h]" [ "$h" = "true [ALL] [no-new-privileges:true] false" ]
  h=$(f $D '{{.HostConfig.Runtime}}'); check DEV-23 "runtime $rt [$h]" [ "$h" = "$rt" ]
  ms=$(f $D '{{.HostConfig.Memory}} {{.HostConfig.MemorySwap}} {{.HostConfig.PidsLimit}}')
  check DEV-24 "memory, swap and process limits [$ms]" [ "$ms" = "134217728 134217728 128" ]
  m=$(f $D '{{range .Mounts}}{{.Destination}}:{{.RW}} {{end}}'); n=$(f $APP '{{range .Mounts}}{{.Destination}} {{end}}')
  check DEV-25 "its only mount is the outbox, read-only [$m] (control: the app has [$n])" [ "$m" = "/outbox:false " -a "${n#*/config}" != "$n" ]
  e=$(f $D '{{range .Config.Env}}{{.}} {{end}}'); h=$(f $D '{{range $k, $v := .HostConfig.PortBindings}}{{$k}} {{end}}')
  check DEV-26 "no secret in its environment [$e] and no published port [${h:-none}]" sh -c "! echo \"\$0\" | grep -qiE 'secret|key|token|pass|MT_' && [ -z '$h' ]" "$e"
  docker exec $D /bin/sh -c true >/dev/null 2>&1; n=$?; docker exec $EDGE /bin/sh -c true >/dev/null 2>&1; m=$?
  check DEV-27 "there is no shell in it [rc $n] (control: the edge has one [rc $m])" [ $n != 0 -a $m = 0 ]
  n=$(f $D '{{range $k, $v := .NetworkSettings.Networks}}{{$k}} {{end}}'); m=$(f $APP '{{range $k, $v := .NetworkSettings.Networks}}{{$k}} {{end}}')
  check DEV-28 "its only network is books-device [$n], where the app is not [$m]" [ "$n" = "books-device " -a "$m" = "books-app " ]
  n=$(docker network inspect books-device -f '{{.Internal}} {{index .Options "com.docker.network.bridge.gateway_mode_ipv4"}} {{index .Options "com.docker.network.bridge.name"}}')
  m=$(docker network inspect books-device -f '{{range .Containers}}{{.Name}} {{end}}' | tr ' ' '\n' | sort | xargs)
  h=$(ip -4 -o addr show br-books-device 2>/dev/null | wc -l)
  check DEV-29 "the network is internal and isolated, its bridge has no host address [$n, $h], and only the edge and the service are on it [$m]" \
    [ "$n" = "true isolated br-books-device" -a "$h" = 0 -a "$m" = "books-device books-edge" ]

  if [ "${QUICK:-0}" = 0 ]; then
  # what somebody who owns the service could reach: a stand-in with python, same network, runtime, uid, limits and mount
  local probe='import socket, sys
op = []
for t in sys.argv[1:]:
    h, p = t.rsplit(":", 1)
    try: socket.create_connection((h, int(p)), 2).close(); op.append(t)
    except Exception: pass
try: socket.getaddrinfo("example.com", 443); op.append("DNS")
except Exception: pass
print(" ".join(op) or "NONE")'
  local appip hosts t docker0 ports
  appip=$(f $APP '{{(index .NetworkSettings.Networks "books-app").IPAddress}}')
  docker0=$(ip -4 -o addr show docker0 | awk '{print $4}' | cut -d/ -f1)
  hosts=$(ip -4 route get 1.1.1.1 | grep -o 'src [0-9.]*' | cut -d' ' -f2)
  # ports this host really listens on for everybody, so that "out of reach" means something
  ports=$(ss -tlnH | awk '$4 ~ /^(0\.0\.0\.0|\*):/ {sub(/.*:/, "", $4); print $4}' | sort -nu | head -8)
  t="$appip:8083 $(for p in $ports; do printf '%s:%s %s:%s ' "$hosts" "$p" "$docker0" "$p"; done)$hosts:9444 10.89.45.1:22 169.254.169.254:80 1.1.1.1:443 8.8.8.8:53"
  local as=(--rm --read-only --cap-drop ALL --security-opt no-new-privileges --memory 128m --pids-limit 128)
  n=$(docker run "${as[@]}" --runtime "$rt" --user "$u" --network books-device "$py" python3 -c "$probe" $t 10.89.45.10:8084)
  check DEV-30 "from its place: the app, the host, the cloud metadata and the internet are out of reach, and no DNS [open: $n]" [ "$n" = "10.89.45.10:8084" ]
  m=$(docker run "${as[@]}" --network books-app "$py" python3 -c "$probe" "$appip:8083"); n=$(docker run "${as[@]}" "$py" python3 -c "$probe" $t)
  check DEV-31 "controls: from books-app the app answers [$m]; from a plain network the host and the internet do [$n]" \
    sh -c "[ '$m' = '$appip:8083' ] && echo '$n' | grep -q '$hosts:' && echo '$n' | grep -q '1.1.1.1:443'"
  n=$(docker run "${as[@]}" --runtime "$rt" --user "$u" --network none --volumes-from $D "$py" sh -c \
    'test -r /outbox/snapshot.json && echo reads; touch /outbox/.dev32 2>/dev/null && { echo WRITES; rm -f /outbox/.dev32; }; find / -xdev \( -name app.db -o -name metadata.db -o -name "mt-*-key" \) 2>/dev/null' | xargs)
  check DEV-32 "with its mount and uid: reads the snapshot, writes nothing, sees no app.db, library or key [$n]" [ "$n" = reads ]
  n=$(docker run "${as[@]}" --user "${u%%:*}:65533" --network none --volumes-from $D "$py" sh -c 'test -r /outbox/snapshot.json && echo reads || echo refused')
  check DEV-33 "control: without group 2001 the outbox is shut [$n]" [ "$n" = refused ]
  fi
  n=$(docker exec $EDGE sed -e 's/#.*//' /etc/nginx/conf.d/device.conf | grep -oE 'proxy_pass [^;]*|include [^;]*pins.map' | sort -u | xargs)
  check DEV-34 "the device host names one upstream and its own list [$n]" [ "$n" = "include /etc/nginx/books/device-pins.map proxy_pass http://10.89.45.10:8084" ]
  n=$(docker exec $EDGE sh -c 'grep -hoE "^[0-9a-f]{40}" /etc/nginx/books/client-pins.map /etc/nginx/books/device-pins.map | sort | uniq -d | wc -l')
  check DEV-35 "no certificate is on both lists [$n]" [ "$n" = 0 ]
  n=$(docker info -f '{{json .Runtimes}}' | grep -c 'file-access-mounts=exclusive'); m=$(echo '{"runsc":{"runtimeArgs":["--file-access-mounts=exclusive"]}}' | grep -c 'file-access-mounts=exclusive')
  check DEV-36 "gVisor shares mounts with the host [exclusive: $n] (pattern control: $m); exclusive would hide a revocation until the snapshot goes stale" [ "$n" = 0 -a "$m" = 1 ]
  finish inside
}

case "${1:-}" in outside) outside ;; inside) inside ;; *) sed -n '2,15p' "$0"; exit 2 ;; esac
