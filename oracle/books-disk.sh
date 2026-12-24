#!/bin/bash
# books-disk.sh - /srv/books on a file system of its own (books fortress F2, V2-01, D27). Run ON THE VM.
#
#   ./books-disk.sh check            preconditions and the current state; changes nothing
#   ./books-disk.sh migrate          copy /srv/books into the image, verify every file by hash, swap
#   ./books-disk.sh prove-unmounted  stop, unmount, show the app cannot start or write, mount, start
#   ./books-disk.sh grow <GB>        stop, enlarge the image and its file system offline, start
#
# The image (/var/lib/books/books.img, sparse, fixed size) must ALREADY hold an empty ext4 file
# system labelled "books": creating one is a step this script never takes (RUNBOOK, "books disk";
# the house's storage guard reserves it). migrate refuses anything else.
#
# Data rule: nothing is deleted. The old folder is RENAMED to /srv/books.pre-disk-<stamp> on the same
# disk and stays until the orchestrator has compared it (every table of app.db, every file by hash).
# Never restarts Docker; stops and starts only the two books containers.
set -euo pipefail
IMG=/var/lib/books/books.img
DATA=/srv/books
NEW=/mnt/books-new
OPTS=loop,nosuid,nodev,noexec,nofail,x-systemd.before=docker.service
FSTAB_LINE="$IMG $DATA ext4 $OPTS 0 0"
ORACLE=$(cd "$(dirname "$0")" && pwd)
say() { printf '%s\n' "$*"; }
die() { say "FAIL $*"; exit 1; }
free_gb() { echo $(( $(df --output=avail -B1 "$1" | tail -1) / 1073741824 )); }
stack() { (cd "$ORACLE" && docker compose "$@"); }
wait_healthy() {
  for _ in $(seq 1 60); do
    [ "$(docker inspect -f '{{.State.Health.Status}}' books-calibre-web 2>/dev/null)" = healthy ] &&
    [ "$(docker inspect -f '{{.State.Health.Status}}' books-edge 2>/dev/null)" = healthy ] && return 0
    sleep 5
  done; return 1
}
manifest() {  # manifest <root>: "<sha256> <mode> <uid>:<gid> <path>" for every file, sorted
  sudo find "$1" -type f -printf '%P\n' | LC_ALL=C sort | while IFS= read -r f; do
    printf '%s %s %s\n' "$(sudo sha256sum "$1/$f" | cut -d' ' -f1)" "$(sudo stat -c '%a %u:%g' "$1/$f")" "$f"
  done
}
image_ok() { [ -f "$IMG" ] && [ "$(sudo blkid -o value -s TYPE "$IMG" 2>/dev/null)" = ext4 ] && [ "$(sudo blkid -o value -s LABEL "$IMG" 2>/dev/null)" = books ]; }

check() {
  local used img_gb
  used=$(( $(sudo du -sb "$DATA" | cut -f1) / 1073741824 + 1 ))
  say "data in $DATA: ${used} GB; free on /: $(free_gb /) GB"
  if mountpoint -q "$DATA"; then say "OK   $DATA is already its own file system ($(findmnt -n -o SOURCE,OPTIONS "$DATA"))"; return 0; fi
  if image_ok; then
    img_gb=$(( $(stat -c %s "$IMG") / 1073741824 ))
    say "OK   $IMG holds an ext4 file system labelled books, ${img_gb} GB (sparse: $(( $(stat -c %b "$IMG") * 512 / 1048576 )) MB used now)"
    [ "$img_gb" -ge $(( used * 13 / 10 )) ] || die "image ${img_gb} GB is too small for ${used} GB plus 30 %"
    [ "$(free_gb /)" -ge $(( used + 8 )) ] || die "the copy needs ${used} GB plus 8 GB headroom free on /"
    say "READY migrate"
  else
    say "WAIT $IMG does not hold an ext4 file system labelled books yet (RUNBOOK, 'books disk')"; return 1
  fi
}

migrate() {
  mountpoint -q "$DATA" && { say "nothing to do: $DATA is already mounted"; return 0; }
  check
  local stamp; stamp=$(date -u +%Y%m%dT%H%M%SZ)
  say "-- stop the two books containers"; stack stop
  sudo install -d -m 0700 "$NEW"
  sudo mount -o "${OPTS%%,nofail*}" "$IMG" "$NEW"
  [ -z "$(sudo ls -A "$NEW" | grep -v '^lost+found$')" ] || { sudo umount "$NEW"; die "the image is not empty"; }
  say "-- copy (rsync, numeric ids, hard links, ACLs, xattrs)"
  sudo rsync -aHAX --numeric-ids "$DATA"/ "$NEW"/
  sudo chown books:books "$NEW"; sudo chmod 0750 "$NEW"
  say "-- verify every file by hash, mode and owner"
  manifest "$DATA" > "/tmp/books-disk-before.$stamp"
  manifest "$NEW" | grep -v ' lost+found/' > "/tmp/books-disk-after.$stamp"
  if ! cmp -s "/tmp/books-disk-before.$stamp" "/tmp/books-disk-after.$stamp"; then
    sudo umount "$NEW"; stack start
    die "copy differs (diff /tmp/books-disk-before.$stamp /tmp/books-disk-after.$stamp); old folder untouched, app restarted"
  fi
  say "     $(wc -l < "/tmp/books-disk-before.$stamp") files identical"
  sudo python3 -c "import sqlite3,sys;r=sqlite3.connect('file:'+sys.argv[1]+'?mode=ro',uri=True).execute('pragma integrity_check').fetchone()[0];print('     app.db integrity:',r);sys.exit(r!='ok')" "$NEW/config/app.db"
  sudo umount "$NEW"; sudo rmdir "$NEW"
  say "-- swap: rename the old folder (kept), immutable empty mount point, fstab, mount"
  sudo mv "$DATA" "$DATA.pre-disk-$stamp"
  sudo install -d -m 0755 -o root -g root "$DATA"
  sudo chattr +i "$DATA"
  grep -qF "$FSTAB_LINE" /etc/fstab || { sudo cp /etc/fstab "/etc/fstab.before-books-disk-$stamp"; echo "$FSTAB_LINE" | sudo tee -a /etc/fstab >/dev/null; }
  sudo systemctl daemon-reload
  sudo mount "$DATA"
  mountpoint -q "$DATA" || die "mount failed; old data is at $DATA.pre-disk-$stamp (rename it back)"
  say "-- start"; stack up -d
  wait_healthy || die "containers not healthy after the swap"
  say "OK   $DATA is its own file system; old folder kept at $DATA.pre-disk-$stamp (delete only after the orchestrator's comparison)"
}

prove_unmounted() {
  mountpoint -q "$DATA" || die "$DATA is not mounted; nothing to prove"
  stack stop
  sudo umount "$DATA"
  local rc=0
  if stack up -d calibre-web >/tmp/books-disk-prove.log 2>&1; then rc=1; fi
  local st; st=$(docker inspect -f '{{.State.Status}}' books-calibre-web 2>/dev/null || echo absent)
  local n; n=$(sudo ls -A "$DATA" | wc -l)
  say "app start with the disk unmounted: $( [ $rc = 0 ] && echo refused || echo STARTED ) (container: $st); entries under the bare mount point: $n"
  tail -2 /tmp/books-disk-prove.log
  sudo mount "$DATA"; stack up -d; wait_healthy || die "not healthy after remount"
  [ $rc = 0 ] && [ "$n" = 0 ] && [ "$st" != running ] || die "the app started or wrote with the disk unmounted"
  say "OK   unmounted: app refused, nothing written; remounted and healthy"
}

grow() {
  local gb=${1:?size in GB}; mountpoint -q "$DATA" || die "$DATA is not mounted"
  local cur=$(( $(stat -c %s "$IMG") / 1073741824 )); [ "$gb" -gt "$cur" ] || die "new size ${gb} GB must exceed ${cur} GB"
  [ "$(free_gb /)" -ge $(( gb - cur + 20 )) ] || die "/ would fall under 20 GB free"
  stack stop; sudo umount "$DATA"
  sudo truncate -s "${gb}G" "$IMG"
  local dev; dev=$(sudo losetup --find --show "$IMG")
  sudo e2fsck -f -y "$dev"; sudo resize2fs "$dev"; sudo losetup -d "$dev"
  sudo mount "$DATA"; stack up -d; wait_healthy
  say "OK   books disk now $(df -h --output=size "$DATA" | tail -1 | tr -d ' ')"
}

case "${1:-check}" in
  check) check ;;
  migrate) migrate ;;
  prove-unmounted) prove_unmounted ;;
  grow) shift; grow "$@" ;;
  *) sed -n '2,15p' "$0"; exit 2 ;;
esac
