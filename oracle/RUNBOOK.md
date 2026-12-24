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
1. the books disk, from `/etc/fstab` (`nofail`, so a broken image never stops the boot);
2. `books-guard.service`, the nft table (before `docker.service`);
3. Docker, then both containers (`unless-stopped`) on their networks with the pinned bridge names;
4. `books-iap-keys.timer`, a minute after boot. The keys file lives on disk, so the app starts with the last good keys.

Check:

```bash
findmnt /srv/books                  # must show the image, with nosuid,nodev,noexec
sudo nft list table inet books_guard | head -3
./health-check.sh
```

**If `/srv/books` is not mounted**, the app does not start: its data folders do not exist, and Docker
never creates them (`create_host_path: false`). The empty mount point underneath is immutable, so
nothing can be written there either. Fix the mount (`sudo mount /srv/books`, read `journalctl -b -u
srv-books.mount`), then run `docker compose up -d`. If the image is damaged: stop, keep the image file,
and run `sudo e2fsck -n /var/lib/books/books.img` first (`-n` only reads). The last copy of the data
is the nightly backup in the shared drive.

## Books disk

`/srv/books` gets a file system of its own: one sparse, fixed-size image file, `/var/lib/books/books.img`,
mounted `nosuid,nodev,noexec`. A full library then cannot fill `/`, where Minecraft and Docker live (V2-01).

**Creating it (once).** The empty ext4 file system in the image is the one step `books-disk.sh` never
takes, because the house's storage guard keeps file-system creation for the orchestrator or Sergio.
That step:

```bash
sudo install -d -m 0700 /var/lib/books
sudo truncate -s 30G /var/lib/books/books.img      # sparse: uses only what is written
sudo mkfs.ext4 -L books -m 0 /var/lib/books/books.img
```

After that, everything else is scripted:

```bash
./books-disk.sh check               # READY migrate, with the space check
./books-disk.sh migrate             # stops the app, copies, compares every file by hash, swaps, starts
./books-disk.sh prove-unmounted     # the app refuses to start, and writes nothing, without the disk
```

The old folder stays as `/srv/books.pre-disk-<stamp>`. Delete it only after its comparison (every table
of `app.db`, every file by hash).

**Grow it**, when `health-check.sh` warns at 85 %: `./books-disk.sh grow 40` (stops the app, enlarges
the image and the file system offline, then starts it). It refuses if `/` would fall below 20 GB free.
Because the image is sparse, `/` must keep enough room for what the library will really use. That is
why the health check also warns below 20 GB free on `/`.

## Client certificates

Only the gate's certificate is pinned (`nginx/client-pins.map`; the old test client was removed on 2026-12-24).
To rotate: issue the new one with quantumpc's `bin/qpc-books-origin-pki`, add its fingerprint to the map,
commit, pull here, then `docker compose restart books-edge`. Then roll the gate onto the new secret, and
remove the old line the same way.
