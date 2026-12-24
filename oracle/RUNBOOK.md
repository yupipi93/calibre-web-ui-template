# books on the Oracle VM: runbook

Everything here runs **on the VM** as `ubuntu` in `~/code/calibre-web-ui-template/oracle`, except
`verify-containment.sh`, which runs on quantumpc. Two rules hold for every step:

- **Never restart Docker** (`live-restore` is off, so a restart stops Minecraft). If the daemon config
  changes, run `sudo dockerd --validate --config-file /etc/docker/daemon.json` first, then `sudo systemctl reload docker`.
- **`/srv/books/config/app.db` holds data that exists nowhere else.** Copy it before any risky step:
  `python3 -c "import sqlite3; sqlite3.connect('file:/srv/books/config/app.db?mode=ro',uri=True).backup(sqlite3.connect('/tmp/app.db.copy'))"`.
  The nightly backup (`~/books/bin/oracle.env`, 03:45 UTC) is the second copy.

## Look

```bash
./health-check.sh                   # PASS/WARN/FAIL; quantumpc's health.sh runs this over SSH
docker compose ps
docker logs --tail 50 books-calibre-web; docker logs --tail 50 books-edge
# from quantumpc, the full proof (exit 0 = contained):
~/code/calibre-web-ui-template/oracle/verify-containment.sh
```

## Start, stop

```bash
docker compose up -d                # both containers; the edge waits for the app
docker compose stop                 # both; nothing else on the VM is touched
docker compose restart books-edge   # e.g. after editing nginx/ (the pin map is read at start)
```

Both have `restart: unless-stopped`: after a reboot they come back by themselves, unless they were stopped by hand.

## Update the image

1. Build the new mt-books image on the VM as its own repository describes (`MULTITEC.md` section 5), and keep the old one.
2. Copy `app.db` (above).
3. Put the new image ID in `.env` as `BOOKS_APP_IMAGE=sha256:...`. Keep the old line as a comment, because it is the rollback.
4. `docker compose config -q && docker compose up -d calibre-web`, then wait for `healthy`.
5. From quantumpc, run `verify-containment.sh`. It must exit 0, except for items already open before the update.

The edge image is pinned by digest in `docker-compose.yml`. Change it there, commit, pull on the VM, then `docker compose up -d books-edge`.

## Roll back

- **Image:** put the previous `BOOKS_APP_IMAGE` back in `.env`, then `docker compose up -d calibre-web`.
- **Data:** stop the app (`docker compose stop calibre-web`) and copy the saved `app.db` back
  (`sudo install -m 0640 -o books -g books /tmp/app.db.copy /srv/books/config/app.db`). Then start it again.
  For an older state, `bin/qpc-books-restore-test` on quantumpc shows how to restore an archive from the drive.
- **gVisor on the edge** (only if it misbehaves): `BOOKS_EDGE_RUNTIME=runc` in `.env`, then `docker compose up -d books-edge`.
  `verify-containment.sh` then fails V2-03, as it should.
- **The whole contained setup:** `./install.sh --uninstall` removes the guard table, the key timer and their units.
  It keeps all data and accounts.

## After a reboot

What comes back by itself, in this order:
1. `books-guard.service`, the nft table (before `docker.service`);
2. Docker, then both containers (`unless-stopped`) on their networks with the pinned bridge names;
3. `books-iap-keys.timer` and `books-disk-guard.timer`, a minute after boot. The keys file lives on disk,
   so the app starts with the last good keys. The guard's marker lives on disk too: if the guard had
   stopped the app before the reboot, its first tick stops it again.

Check:

```bash
sudo nft list table inet books_guard | head -3
systemctl list-timers books-disk-guard.timer books-iap-keys.timer --no-pager
./health-check.sh
```

## Books disk: write limit and guard

`/srv/books` has no file system of its own (D29: the house never creates file systems). Its size is
bounded twice instead:

- **Slowed down:** compose caps the app's writes to `/dev/sda` at 25 MB/s (`blkio_config`,
  `BOOKS_APP_WRITE_BPS`). Measured under gVisor: fsync writes 26 MB/s; buffered writes get about 0.8 GB
  into memory first, then 21-25 MB/s. A 458 MB upload costs about 18 s of disk time.
- **Stopped:** `books-disk-guard.timer` runs `/usr/local/sbin/books-disk-guard tick` every minute as root.
  It stops **only** `books-calibre-web` when `/srv/books` holds more than 30 GB, or when `/` has less than
  15 GB free **and** `/srv/books` grew more than 1 GB in the last hour (Minecraft growing alone never
  trips it). It writes `/var/lib/books-disk-guard/STOPPED` with the reason, sends Sergio one Telegram
  message, and deletes nothing. While the marker exists, every tick stops the app again.

The numbers live in one file, `disk-guard/books-disk-guard.conf` (installed to `/etc/books-disk-guard.conf`
by `./install.sh`). Change them there, commit, pull, run `./install.sh`.

```bash
books-disk-guard status             # figures and verdict; exit 3 while it holds the app
books-disk-guard budget             # worst case written before it acts, against the free space
books-disk-guard --self-test        # throwaway folder and containers, tiny limits; never the real disk
```

**When the guard stopped the app** (`health-check.sh` FAILs, `qpc-books-check-oracle` says so):

```bash
books-disk-guard status                              # why
sudo du -xh --max-depth=2 /srv/books | sort -h | tail  # what grew
# fix the cause (a runaway upload, a conversion loop); delete nothing in a hurry, app.db first (top of this file)
sudo books-disk-guard clear && docker compose up -d   # the marker is kept as STOPPED.cleared-<time>
```

**Growing the limit:** raise `MAX_DATA_GB` in the config only while `books-disk-guard budget` still
passes (it requires more than 10 GB to stay free on `/` in the worst case). If `/` itself is short,
the VM's boot volume has to grow first; that is an OCI change for Sergio, not this runbook.

## Client certificates

Only the gate's certificate is pinned (`nginx/client-pins.map`; the old test client was removed on 2026-12-24).
To rotate: issue the new one with quantumpc's `bin/qpc-books-origin-pki`, add its fingerprint to the map,
commit, pull here, then `docker compose restart books-edge`. Then roll the gate onto the new secret, and
remove the old line the same way.
