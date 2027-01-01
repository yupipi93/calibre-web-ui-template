#!/bin/bash
# install.sh - host side of the books containment on the Oracle VM (books fortress A1 3, D12-D16).
# Run ON THE VM as `ubuntu` (uses sudo). Idempotent: a second run changes nothing.
#
#   ./install.sh                              accounts, dirs, perms, books-guard, key timer, disk guard, quota, gVisor
#   ./install.sh --migrate-from ~/books       also MOVE library/, config/ (same disk, `mv`) and certs/
#                                             into /srv (refuses while books-calibre-web runs)
#   ./install.sh --no-gvisor                  skip gVisor (compose then needs BOOKS_APP_RUNTIME=runc)
#   (the account of the device service is made only if .env has BOOKS_DEVICE_IMAGE)
#   ./install.sh --uninstall                  remove units, table, key timer, disk guard, scripts. KEEPS data,
#                                             accounts, runsc and daemon.json (see below)
#
# What it NEVER does: restart Docker, `nft flush ruleset`, touch inet mcwall, netfilter-persistent,
# nftables.service, or any other container. Docker is only RELOADED, after `dockerd --validate`,
# and only when daemon.json is absent (it then writes a runtimes-only file); an existing
# daemon.json without runsc is reported, not edited.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
APP_UID=2001 EDGE_UID=2002 KEYS_UID=2003
DATA=/srv/books EDGE=/srv/books-edge KEYS=/srv/books-iap-keys
RUNSC_VERSION=20261224.0
RUNSC_SHA256=3cd4bdc69211aa6e7cf37b216f38fef88d23a29ba9a1296db3dab90d3dcd1fd9   # arm64 deb
GVISOR_KEY_FPR=6F1DF85E3A71C24918E727D56FC6D554E32BD943

MIGRATE="" GVISOR=1 UNINSTALL=0
while [ $# -gt 0 ]; do
  case "$1" in
    --migrate-from) MIGRATE=$(cd "$2" && pwd); shift 2 ;;
    --no-gvisor) GVISOR=0; shift ;;
    --uninstall) UNINSTALL=1; shift ;;
    *) sed -n '2,17p' "$0"; exit 2 ;;
  esac
done
say() { printf '%s\n' "$*"; }
changed() { say "CHANGED $*"; }

install_file() {  # install_file <src> <dest> <mode> [owner:group]; prints CHANGED only on change
  local src=$1 dst=$2 mode=$3 own=${4:-root:root}
  if sudo test -f "$dst" && sudo cmp -s "$src" "$dst" \
     && [ "$(sudo stat -c '%a %U:%G' "$dst")" = "$mode $own" ]; then return 1; fi
  sudo install -D -m "$mode" -o "${own%%:*}" -g "${own##*:}" "$src" "$dst"; changed "$dst"; return 0
}

account() {  # account <name> <uid>: system user + group of the same id, no shell, no home
  local n=$1 id=$2
  getent group "$n" >/dev/null || { sudo groupadd --system --gid "$id" "$n"; changed "group $n ($id)"; }
  getent passwd "$n" >/dev/null || { sudo useradd --system --uid "$id" --gid "$id" --no-create-home \
      --home-dir /nonexistent --shell /usr/sbin/nologin "$n"; changed "user $n ($id)"; }
  [ "$(id -u "$n")" = "$id" ] || { say "FAIL $n exists with uid $(id -u "$n"), want $id"; exit 1; }
}

uninstall() {
  [ -x /usr/local/sbin/books-quota ] && { sudo /usr/local/sbin/books-quota off >/dev/null 2>&1 && changed "quota off on /"; }
  for u in books-quota.service books-disk-guard.timer books-disk-guard.service books-iap-keys.timer books-iap-keys.service books-guard.service; do
    if systemctl cat "$u" >/dev/null 2>&1; then sudo systemctl disable --now "$u" 2>/dev/null || true; changed "stopped $u"; fi
  done
  sudo nft list table inet books_guard >/dev/null 2>&1 && { sudo nft delete table inet books_guard; changed "table inet books_guard deleted"; }
  for f in /etc/systemd/system/books-iap-keys.timer /etc/systemd/system/books-iap-keys.service \
           /etc/systemd/system/books-guard.service /usr/local/libexec/books-iap-keys-fetch \
           /etc/books-guard/books-guard.nft /etc/systemd/system/books-disk-guard.service \
           /etc/systemd/system/books-disk-guard.timer /usr/local/sbin/books-disk-guard /etc/books-disk-guard.conf \
           /etc/systemd/system/books-quota.service /usr/local/sbin/books-quota; do
    sudo test -e "$f" && { sudo rm -f "$f"; changed "removed $f"; }
  done
  sudo rmdir /etc/books-guard 2>/dev/null || true
  sudo systemctl daemon-reload
  say "KEPT  $DATA $EDGE $KEYS and accounts books/books-edge/books-keys (data is never deleted here)"
  say "KEPT  runsc and /etc/docker/daemon.json (removing a runtime needs a reload with no runsc container left;"
  say "      do it by hand: sudo rm /etc/docker/daemon.json && sudo systemctl reload docker)"
}

if [ "$UNINSTALL" = 1 ]; then uninstall; exit 0; fi

# --- 1. accounts (D12). ubuntu reads the data through group books (backup), never writes it.
account books "$APP_UID"; account books-edge "$EDGE_UID"; account books-keys "$KEYS_UID"
id -nG ubuntu | tr ' ' '\n' | grep -qx books || { sudo usermod -aG books ubuntu; changed "ubuntu joined group books"; }
# the device service (KC8) is optional. Its uid must be nobody else's: 2003 is books-keys here.
envval() { sed -n "s/^$1=//p" "$HERE/.env" 2>/dev/null | tail -1; }
DEVICE=""
if [ -n "$(envval BOOKS_DEVICE_IMAGE)" ]; then
  DEVICE_UID=$(envval BOOKS_DEVICE_UID); DEVICE_UID=${DEVICE_UID:-2003}
  owner=$(getent passwd "$DEVICE_UID" | cut -d: -f1) || true   # nobody has it: getent exits 2
  if [ -n "$owner" ] && [ "$owner" != books-device ]; then
    say "FAIL uid $DEVICE_UID for books-device is the account $owner: set a free one as BOOKS_DEVICE_UID in .env (2004)"; exit 1; fi
  account books-device "$DEVICE_UID"; DEVICE=books-device
fi
for n in books books-edge books-keys $DEVICE; do
  if id -nG "$n" | tr ' ' '\n' | grep -qx -E 'sudo|docker|adm'; then say "FAIL $n is in a privileged group"; exit 1; fi
done

# --- 2. migration (one time): same filesystem, so `mv` is a rename and needs no space.
if [ -n "$MIGRATE" ]; then
  if docker ps --format '{{.Names}}' | grep -qx books-calibre-web; then
    say "FAIL books-calibre-web is running; docker compose down first"; exit 1; fi
  sudo install -d -m 0750 -o books -g books "$DATA"
  for d in library config; do
    if sudo test -e "$DATA/$d"; then say "skip  $DATA/$d already exists"
    elif [ -d "$MIGRATE/$d" ]; then
      [ "$(stat -c %d "$MIGRATE/$d")" = "$(stat -c %d /srv)" ] || { say "FAIL $MIGRATE/$d is on another filesystem"; exit 1; }
      sudo mv "$MIGRATE/$d" "$DATA/$d"; changed "moved $MIGRATE/$d -> $DATA/$d"
    fi
  done
  if [ -d "$MIGRATE/certs" ] && ! sudo test -e "$EDGE/certs/server.key"; then
    sudo install -d -m 0750 -o root -g books-edge "$EDGE/certs"
    for f in server.crt ca.crt; do sudo install -m 0644 -o root -g root "$MIGRATE/certs/$f" "$EDGE/certs/$f"; done
    sudo install -m 0640 -o root -g books-edge "$MIGRATE/certs/server.key" "$EDGE/certs/server.key"
    sudo rm -f "$MIGRATE/certs/server.key"; changed "certs moved to $EDGE/certs (server.key 0640 root:books-edge)"
  fi
fi

# --- 3. directories and permissions (D12, A1-12). Dirs 2750 (setgid keeps group books), files
#        0640: the app (owner) writes, ubuntu (group) reads for the backup, nobody else anything.
sudo install -d -m 0750 -o books -g books "$DATA"
for d in config library; do sudo install -d -m 2750 -o books -g books "$DATA/$d"; done
# KC1: written by the app, read by the device service; always there, because the app mounts it
sudo test -d "$DATA/outbox" || changed "$DATA/outbox created"
sudo install -d -m 0750 -o books -g books "$DATA/outbox"
n=$(sudo find "$DATA" \( ! -user books -o ! -group books \) -print | wc -l)
[ "$n" = 0 ] || { sudo chown -R books:books "$DATA"; changed "chown books:books on $n paths"; }
n=$(sudo find "$DATA/config" "$DATA/library" -type d \( ! -perm -2750 -o -perm /0027 \) -print | wc -l)
[ "$n" = 0 ] || { sudo find "$DATA/config" "$DATA/library" -type d \( ! -perm -2750 -o -perm /0027 \) -exec chmod 2750 {} +; changed "chmod 2750 on $n dirs"; }
# files: owner rw (calibre-web writes with umask 022, so 0644 appears; only the world bit and
# group write are removed, and group read is ensured for the backup)
n=$(sudo find "$DATA" -type f \( -perm /0027 -o ! -perm -0640 \) -print | wc -l)
[ "$n" = 0 ] || { sudo find "$DATA" -type f \( -perm /0027 -o ! -perm -0640 \) -exec chmod u+rw,g+r,g-wx,o-rwx {} +; changed "file modes fixed on $n files"; }
sudo install -d -m 0755 -o root -g root "$EDGE"
sudo install -d -m 0750 -o root -g books-edge "$EDGE/certs"
sudo install -d -m 0755 -o books-keys -g books-keys "$KEYS"

# --- 4. books-guard: own table, own unit (A1 3.3, D14)
g=0
install_file "$HERE/guard/books-guard.nft" /etc/books-guard/books-guard.nft 644 && g=1
install_file "$HERE/guard/books-guard.service" /etc/systemd/system/books-guard.service 644 && g=1
# --- 5. key timer (C4, D15)
k=0
install_file "$HERE/keys/books-iap-keys-fetch" /usr/local/libexec/books-iap-keys-fetch 755 && k=1
install_file "$HERE/keys/books-iap-keys.service" /etc/systemd/system/books-iap-keys.service 644 && k=1
install_file "$HERE/keys/books-iap-keys.timer" /etc/systemd/system/books-iap-keys.timer 644 && k=1
[ $((g + k)) = 0 ] || sudo systemctl daemon-reload
sudo nft -c -f /etc/books-guard/books-guard.nft
systemctl is-enabled -q books-guard.service || { sudo systemctl enable -q books-guard.service; changed "books-guard enabled"; }
if ! systemctl is-active -q books-guard.service; then sudo systemctl start books-guard.service; changed "books-guard started"
elif [ "$g" = 1 ]; then sudo systemctl reload books-guard.service; changed "books-guard reloaded"; fi
[ "$(sudo nft list tables | grep -c 'inet books_guard')" = 1 ] || { say "FAIL books_guard table count"; exit 1; }
systemctl is-enabled -q books-iap-keys.timer || { sudo systemctl enable -q books-iap-keys.timer; changed "key timer enabled"; }
systemctl is-active -q books-iap-keys.timer || { sudo systemctl start books-iap-keys.timer; changed "key timer started"; }
if [ "$k" = 1 ] || ! sudo test -s "$KEYS/public_key.json"; then
  sudo systemctl start books-iap-keys.service; changed "keys fetched"; fi
sudo test -s "$KEYS/public_key.json" || { say "FAIL $KEYS/public_key.json missing"; exit 1; }

# --- 5b. disk guard (F6, D29): stops only books-calibre-web when /srv/books grows too far
d=0
install_file "$HERE/disk-guard/books-disk-guard" /usr/local/sbin/books-disk-guard 755 && d=1
install_file "$HERE/disk-guard/books-disk-guard.conf" /etc/books-disk-guard.conf 644 && d=1
install_file "$HERE/disk-guard/books-disk-guard.service" /etc/systemd/system/books-disk-guard.service 644 && d=1
install_file "$HERE/disk-guard/books-disk-guard.timer" /etc/systemd/system/books-disk-guard.timer 644 && d=1
# --- 5c. quota for the books account (F7, W2-01): the hard wall the write cap is not
dpkg-query -W -f '${Status}' quota 2>/dev/null | grep -q 'install ok installed' \
  || { sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -q --no-install-recommends quota >/dev/null; changed "package quota installed"; }
install_file "$HERE/disk-guard/books-quota" /usr/local/sbin/books-quota 755 && d=1
install_file "$HERE/disk-guard/books-quota.service" /etc/systemd/system/books-quota.service 644 && d=1
sudo install -d -m 0755 -o root -g root /var/lib/books-disk-guard
[ "$d" = 0 ] || sudo systemctl daemon-reload
systemctl is-enabled -q books-disk-guard.timer || { sudo systemctl enable -q books-disk-guard.timer; changed "disk guard timer enabled"; }
systemctl is-active -q books-disk-guard.timer || { sudo systemctl start books-disk-guard.timer; changed "disk guard timer started"; }
systemctl is-enabled -q books-quota.service || { sudo systemctl enable -q books-quota.service; changed "quota unit enabled"; }
if ! systemctl is-active -q books-quota.service || ! sudo /usr/local/sbin/books-quota status >/dev/null 2>&1; then
  sudo systemctl restart books-quota.service && changed "quota applied" || say "WARN books-quota apply failed: journalctl -u books-quota (the root is unchanged)"
fi

# --- 6. gVisor (A1 3.4, D13, D16)
if [ "$GVISOR" = 1 ]; then
  if ! command -v runsc >/dev/null || [ "$(dpkg-query -W -f '${Version}' runsc 2>/dev/null)" != "$RUNSC_VERSION" ]; then
    t=$(mktemp -d); trap 'rm -rf "$t"' EXIT
    curl -fsSL -o "$t/key" https://gvisor.dev/archive.key
    gpg --batch --no-default-keyring --keyring "$t/kr" --import "$t/key" 2>/dev/null
    gpg --batch --no-default-keyring --keyring "$t/kr" --with-colons --fingerprint | grep -q "^fpr:::::::::$GVISOR_KEY_FPR:" \
      || { say "FAIL gVisor signing key fingerprint changed"; exit 1; }
    curl -fsSL -o "$t/runsc.deb" "https://storage.googleapis.com/gvisor/releases/pool/$RUNSC_VERSION/binary-arm64/runsc.deb"
    echo "$RUNSC_SHA256  $t/runsc.deb" | sha256sum -c --quiet || { say "FAIL runsc.deb checksum"; exit 1; }
    sudo dpkg -i "$t/runsc.deb" >/dev/null; changed "runsc $RUNSC_VERSION installed"
  fi
  if ! docker info -f '{{range $k,$v := .Runtimes}}{{$k}} {{end}}' | tr ' ' '\n' | grep -qx runsc; then
    if sudo test -e /etc/docker/daemon.json; then
      say "FAIL /etc/docker/daemon.json exists without runsc: add \"runtimes\":{\"runsc\":{\"path\":\"/usr/bin/runsc\"}},"
      say "     run dockerd --validate, then systemctl reload docker (NEVER restart)"; exit 1
    fi
    # The shim by name (runtime io.containerd.runsc.v1) was tried first on 2026-12-24 and loses
    # stdout/logs and exit codes on Docker 29.9.2, so a runtimes-only daemon.json it is.
    printf '{\n  "runtimes": {\n    "runsc": { "path": "/usr/bin/runsc" }\n  }\n}\n' > /tmp/books-daemon.json
    sudo dockerd --validate --config-file /tmp/books-daemon.json
    sudo install -m 0644 -o root -g root /tmp/books-daemon.json /etc/docker/daemon.json; rm -f /tmp/books-daemon.json
    sudo dockerd --validate --config-file /etc/docker/daemon.json
    sudo systemctl reload docker; changed "daemon.json written, docker RELOADED (not restarted)"
  fi
fi
say "OK install complete"
