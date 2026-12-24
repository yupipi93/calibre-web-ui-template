#!/bin/bash
# health-check.sh - the books stack's standing health on the Oracle VM, read by quantumpc's health.sh
# over SSH (books fortress F2). Run ON THE VM. Exit 0 = all PASS, 1 = a WARN, 2 = a FAIL.
#
#   ./health-check.sh              the checks
#   ./health-check.sh --self-test  proves each WARN fires: reruns with every threshold forced to trip
#
# Thresholds (env): BOOKS_HC_DISK_PCT=85 (books disk use), BOOKS_HC_ROOT_GB=20 (free on /),
#                   BOOKS_HC_KEYS_DAYS=3 (age of Google's IAP keys file)
set -uo pipefail
DISK_PCT=${BOOKS_HC_DISK_PCT:-85}; ROOT_GB=${BOOKS_HC_ROOT_GB:-20}; KEYS_DAYS=${BOOKS_HC_KEYS_DAYS:-3}
DATA=/srv/books KEYS=/srv/books-iap-keys/public_key.json
rc=0
pass() { echo "PASS  books: $*"; }
warn() { echo "WARN  books: $*"; [ $rc -lt 1 ] && rc=1; }
fail() { echo "FAIL  books: $*"; rc=2; }

if [ "${1:-}" = --self-test ]; then
  out=$(BOOKS_HC_DISK_PCT=0 BOOKS_HC_ROOT_GB=100000 BOOKS_HC_KEYS_DAYS=0 "$0" 2>&1); r=$?
  ok=1
  for want in "disk at" "free on /" "IAP keys are"; do
    printf '%s\n' "$out" | grep -q "^WARN .*$want" || { echo "FAIL self-test: no WARN for '$want' with the threshold forced"; ok=0; }
  done
  [ "$r" -ge 1 ] || { echo "FAIL self-test: exit $r with thresholds forced"; ok=0; }
  [ $ok = 1 ] && echo "PASS self-test: each threshold, forced, gives its WARN (exit $r)"
  [ $ok = 1 ]; exit
fi

# 1. the books disk (V2-01): its own file system, and its fill level (measured on whatever holds
#    /srv/books, so the threshold works before the disk exists too)
pct=$(df --output=pcent "$DATA" | tail -1 | tr -dc 0-9)
if [ "$pct" -ge "$DISK_PCT" ]; then warn "books disk at ${pct}% (>= ${DISK_PCT}%): grow it (RUNBOOK) or clean"
else pass "books disk at ${pct}%"; fi
if mountpoint -q "$DATA"; then
  opts=$(findmnt -n -o OPTIONS "$DATA")
  for o in nosuid nodev noexec; do
    printf '%s' "$opts" | tr , '\n' | grep -qx $o || fail "books disk mounted without $o"
  done
elif grep -qE "[[:space:]]${DATA}[[:space:]]" /etc/fstab; then
  fail "$DATA is in /etc/fstab but NOT mounted: the app must stay down (RUNBOOK, after a reboot)"
else
  warn "$DATA has no file system of its own yet (V2-01 pending): it shares /"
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
exit $rc
