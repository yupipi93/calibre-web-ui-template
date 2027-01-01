#!/bin/bash
# health-check.sh - the books stack's standing health on the Oracle VM, read by quantumpc's health.sh
# over SSH (books fortress F2). Run ON THE VM. Exit 0 = all PASS, 1 = a WARN, 2 = a FAIL.
#
#   ./health-check.sh              the checks
#   ./health-check.sh --self-test  proves each WARN fires: reruns with every threshold forced to trip
#
# Thresholds (env): BOOKS_HC_WARN_GB (default WARN_DATA_GB of /etc/books-disk-guard.conf, 24), BOOKS_HC_ROOT_GB=20 (free on /),
#                   BOOKS_HC_KEYS_DAYS=3 (age of Google's IAP keys file)
set -uo pipefail
WARN_GB_ENV=${BOOKS_HC_WARN_GB:-}; ROOT_GB=${BOOKS_HC_ROOT_GB:-20}; KEYS_DAYS=${BOOKS_HC_KEYS_DAYS:-3}
DATA=/srv/books KEYS=/srv/books-iap-keys/public_key.json
rc=0
pass() { echo "PASS  books: $*"; }
warn() { echo "WARN  books: $*"; [ $rc -lt 1 ] && rc=1; }
fail() { echo "FAIL  books: $*"; rc=2; }

if [ "${1:-}" = --self-test ]; then
  out=$(BOOKS_HC_WARN_GB=0 BOOKS_HC_ROOT_GB=100000 BOOKS_HC_KEYS_DAYS=0 "$0" 2>&1); r=$?
  ok=1
  for want in "books data at" "free on /" "IAP keys are"; do
    printf '%s\n' "$out" | grep -q "^WARN .*$want" || { echo "FAIL self-test: no WARN for '$want' with the threshold forced"; ok=0; }
  done
  [ "$r" -ge 1 ] || { echo "FAIL self-test: exit $r with thresholds forced"; ok=0; }
  [ $ok = 1 ] && echo "PASS self-test: each threshold, forced, gives its WARN (exit $r)"
  [ $ok = 1 ]; exit
fi

# 1. the books data: the quota (first line, F7) and books-disk-guard (second line, F6). WARN above
#    WARN_DATA_GB, so the app cannot sit quietly on the quota's headroom (W2-01).
GUARD=/usr/local/sbin/books-disk-guard GCONF=/etc/books-disk-guard.conf QUOTA=/usr/local/sbin/books-quota
if [ -x "$GUARD" ] && [ -r "$GCONF" ]; then
  # shellcheck disable=SC1090
  warn_gb=${WARN_GB_ENV:-$(. "$GCONF"; echo "${WARN_DATA_GB:-24}")}
  # shellcheck disable=SC1090
  marker=$(. "$GCONF"; echo "$STATE_DIR/STOPPED")
  data_b=$(du -sx --block-size=1 "$DATA" 2>/dev/null | cut -f1)
  data_gb=$(awk -v d="${data_b:-0}" 'BEGIN{printf "%.1f", d/1e9}')
  if awk -v d="${data_b:-0}" -v w="$warn_gb" 'BEGIN{exit !(d > w*1e9)}'; then warn "books data at ${data_gb} GB, over the warning line of ${warn_gb} GB: find what grew"
  else pass "books data at ${data_gb} GB (warning line ${warn_gb} GB)"; fi
  if [ -e "$marker" ]; then
    fail "the app is STOPPED by the disk guard: $(sed -n 's/^reason=//p' "$marker"). Start again: sudo books-disk-guard clear && docker compose up -d"
  fi
  if systemctl is-active -q books-disk-guard.timer; then
    last=$(systemctl show -p ExecMainExitTimestampMonotonic --value books-disk-guard.service)
    now=$(awk '{printf "%d", $1*1e6}' /proc/uptime)
    if [ "${last:-0}" -gt 0 ] && [ $(( (now - last) / 1000000 )) -lt 300 ]; then pass "disk guard ran $(( (now - last) / 1000000 )) s ago"
    else warn "disk guard timer active but no run in the last 5 min"; fi
  else fail "books-disk-guard.timer is not active: nothing stops the app from filling the disk"; fi
  if [ -x "$QUOTA" ] && qs=$("$QUOTA" status 2>&1); then pass "$qs"
  else warn "quota for the books account NOT enforced (${qs:-books-quota missing}): fallocate can fill / (W2-01); sudo systemctl restart books-quota, journalctl -u books-quota"; fi
  if bg=$(sudo -n "$GUARD" budget 2>&1); then pass "worst case: $bg"
  else warn "worst case leaves under 10 GB free on /: $bg"; fi
else
  fail "books-disk-guard is not installed (install.sh)"
fi

# 2. free space on / (Minecraft, Docker and the edge live there)
free_gb=$(( $(df --output=avail -B1 / | tail -1) / 1073741824 ))
if [ "$free_gb" -lt "$ROOT_GB" ]; then warn "only ${free_gb} GB free on / (< ${ROOT_GB} GB)"
else pass "${free_gb} GB free on /"; fi

# 3. Google's IAP keys (C4): the timer refreshes them hourly; old keys mean it stopped
if [ -s "$KEYS" ]; then
  age_h=$(( ( $(date +%s) - $(stat -c %Y "$KEYS") ) / 3600 ))
  if [ "$age_h" -ge $(( KEYS_DAYS * 24 )) ]; then
    warn "IAP keys are ${age_h} h old (>= ${KEYS_DAYS} days): books-iap-keys.timer is not refreshing them; when Google rotates, every login fails"
  else pass "IAP keys refreshed ${age_h} h ago"; fi
else
  fail "IAP keys file missing ($KEYS): the app cannot verify anyone and refuses to start"
fi
systemctl is-active -q books-iap-keys.timer || warn "books-iap-keys.timer is not active"

# 4. the guard table and the two containers in their boxes
if systemctl is-active -q books-guard.service && sudo -n nft list table inet books_guard >/dev/null 2>&1; then
  pass "books_guard table loaded"
else fail "books_guard table or unit missing"; fi
for c in books-calibre-web books-edge; do
  s=$(docker inspect -f '{{.State.Health.Status}} {{.HostConfig.Runtime}}' "$c" 2>/dev/null)
  case "$s" in
    "healthy runsc") pass "$c healthy in gVisor" ;;
    healthy*)        warn "$c healthy but on runtime ${s#* } (not gVisor)" ;;
    "")              fail "$c does not exist" ;;
    *)               fail "$c is ${s%% *}" ;;
  esac
done

# 5. e-readers: optional. Unhealthy = it answers nobody (usually a snapshot older than 30 minutes: look at the app)
if grep -qs '^BOOKS_DEVICE_IMAGE=.' "$(dirname "$0")/.env"; then
  s=$(docker container inspect -f '{{.State.Health.Status}} {{.HostConfig.Runtime}}' books-device 2>/dev/null)
  case "$s" in
    "healthy runsc") pass "books-device healthy in gVisor" ;;
    healthy*)        warn "books-device healthy but on runtime ${s#* } (not gVisor)" ;;
    "")              warn "books-device is configured but does not exist: docker compose up -d" ;;
    *)               warn "books-device is ${s%% *}: e-readers cannot sync; docker logs --tail 20 books-device, and the app's snapshot in /srv/books/outbox" ;;
  esac
else pass "no device service configured (e-readers off)"; fi
exit $rc
