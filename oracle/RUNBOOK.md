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

The edge image is built on the VM from `edge/Dockerfile` (stock nginx stable pinned by digest, plus `apk upgrade`). To refresh it: bump the base there and the `image:` tag in `docker-compose.yml`, commit, pull on the VM, then `docker compose build --pull books-edge && docker compose up -d books-edge`. Rollback: put the previous tag back in `docker-compose.yml` (old images stay on the VM until removed) and `docker compose up -d books-edge`.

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
4. `books-quota.service` after the root is mounted (not before Docker, so it never delays Minecraft):
   remount with the quota options, `quotacheck -m`, `quotaon`, the limits.

Check:

```bash
sudo nft list table inet books_guard | head -3
systemctl list-timers books-disk-guard.timer books-iap-keys.timer --no-pager
books-quota status
./health-check.sh
```

## Books disk: quota, write limit and guard

`/srv/books` has no file system of its own (D29: the house never creates file systems). Three things
bound it:

- **First line, a hard wall (F7, W2-01):** an ext4 **user quota** for the books account (uid 2001) on
  the root: 30 GB and 200,000 files. `fallocate`, writes, many small files and holes filled later all
  get `EDQUOT` past it, through gVisor too (the sandbox has no `CAP_SYS_RESOURCE` and files it writes
  belong to 2001). It is switched on by a live remount (`usrjquota=aquota.user,jqfmt=vfsv1`, no
  read-only moment), `quotacheck -m` and `quotaon`: measured 3.5 s on the VM, 2 s of it the check.
  **`/etc/fstab` is not touched**, so after a reboot the root comes up without quotas and
  `books-quota.service` applies them again; if it fails, the VM is exactly as before and
  `health-check.sh` warns.
- **Slowed down:** compose caps the app's writes to `/dev/sda` at 25 MB/s (`blkio_config`). It does not
  stop `fallocate` (W2-01); the quota does.
- **Watched and stopped:** `books-disk-guard.timer` (every minute) sends one warning when `/srv/books`
  passes 24 GB, and stops **only** `books-calibre-web` past 28 GB, or with under 15 GB free on `/` and
  more than 1 GB growth in the hour. Marker `/var/lib/books-disk-guard/STOPPED`, one message, deletes
  nothing.

Every number lives in `disk-guard/books-disk-guard.conf` (installed to `/etc/books-disk-guard.conf`
by `./install.sh`). Change it there, commit, pull, run `./install.sh`.

```bash
books-quota status                  # quota on, use and limits of uid 2001; exit 1 if not enforced
sudo books-disk-guard budget        # worst case: an instant fill to the quota, against the free space
books-disk-guard status             # the guard's figures and verdict; exit 3 while it holds the app
books-disk-guard --self-test        # throwaway folder and containers, tiny limits; never the real disk
```

**Quota not enforced** (health check WARN, e.g. after a reboot where the unit failed):

```bash
journalctl -u books-quota -b --no-pager | tail
sudo systemctl restart books-quota && books-quota status
```

It never needs `/` read-only or a reboot. To switch it off: `sudo books-quota off` (the remount
options stay until the next boot and do nothing on their own).

**When the guard stopped the app** (`health-check.sh` FAILs, `qpc-books-check-oracle` says so):

```bash
books-disk-guard status                              # why
sudo du -xh --max-depth=2 /srv/books | sort -h | tail  # what grew
# fix the cause (a runaway upload, a conversion loop); delete nothing in a hurry, app.db first (top of this file)
sudo books-disk-guard clear && docker compose up -d   # the marker is kept as STOPPED.cleared-<time>
```

**Growing the limit:** raise `QUOTA_BLOCK_GB` (and `WARN_DATA_GB`, `MAX_DATA_GB` below it) only while
`sudo books-disk-guard budget` still passes: an instant fill to the quota must leave more than 10 GB free
on `/`. Then `./install.sh` (it re-applies the limits). If `/` itself is short,
the VM's boot volume has to grow first; that is an OCI change for Sergio, not this runbook.

## Client certificates

Only the gate's certificate is pinned for the website (`nginx/client-pins.map`; the old test client was removed on 2026-12-24).
To rotate: issue the new one with quantumpc's `bin/qpc-books-origin-pki`, add its fingerprint to the map,
commit, pull here, then `docker compose restart books-edge`. Then roll the gate onto the new secret, and
remove the old line the same way.

## E-readers (koreader.multitecua.com, issue 1 of mt-books)

A second door of the same edge, with its own certificate list, in front of `books-device`, which sees only
`/srv/books/outbox`. **Off unless all four are there:** `MT_KOREADER=1` and `BOOKS_DEVICE_IMAGE` in `.env`, the device
gate's fingerprint in `nginx/device-pins.map`, and the public gate itself.

**After pulling this version for the first time, run `./install.sh` before `docker compose up -d`, also with the feature
off:** the app now mounts `/srv/books/outbox`, and without the folder it refuses to start.

**Switch on**
1. Build on the VM from mt-books: `docker build -t books-device:<commit> device/`, and put its image ID in `.env` as
   `BOOKS_DEVICE_IMAGE=sha256:...`. It runs as uid 2004; `./install.sh` refuses that if another account has it.
2. `MT_KOREADER=1` in `.env`, then `./install.sh && docker compose config -q && docker compose up -d`.
3. Only then, and only after the client address is measured (mt-books-gate RUNBOOK 5.1, step 8), the certificate: its fingerprint in `nginx/device-pins.map` (**never** in `client-pins.map`, which opens the
   website), commit, pull here, `docker compose restart books-edge`.
4. From quantumpc: `verify-containment.sh`. With `device.crt` and `device.key` in its PKI folder it runs `verify-device.sh` too.

**Switch off**, fastest first. Each one is enough, and the website does not notice:

| What | How | Takes effect |
|---|---|---|
| Nobody gets in | empty `nginx/device-pins.map`, `docker compose restart books-edge` (also restarts the website's door, seconds) | at once |
| The service goes | `docker compose stop books-device` | at once |
| No pass is valid | take `MT_KOREADER` out of `.env`, `docker compose up -d calibre-web` | when the app writes its snapshot |

To take it out for good, remove the three lines from `.env`, then `docker compose up -d`.

With `MT_KOREADER` out, the app also deletes its copies. On again, every book has a new address, so each e-reader lists its
books once more and says they are duplicates: "Do nothing" is the right answer, and no file is lost. For a short stop use
the first or the second way, which keep the addresses.

**Revoke one pass:** on the website, the member their own, an admin anybody's. It holds from the e-reader's next request.
If the app is down and it cannot wait, `docker compose stop books-device`.

**Rotate the certificate:** issue the new one, add its fingerprint as a second line, commit, pull, restart the edge, roll the
device gate onto the new secret, then remove the old line the same way. A leaked key: remove its line first.

**It answers nobody** (`books-device` unhealthy, 503): the snapshot is missing, broken or over 30 minutes old, so the
app is not writing it. `docker logs --tail 20 books-device` says which; `sudo ls -la /srv/books/outbox`; then look at the app.

`/srv/books/outbox` holds copies (2 GB at most) and can be rebuilt by the app, so it is not in the backup.
To try a change of this door without the VM: `./test-device-edge.sh <books-device image>` on quantumpc.

## Catalogue tidy-up: titles, authors, covers (`qpc-books-curate`, books fortress C1, ADR 0133 in quantumpc)

Runs **from quantumpc** (`~/code/quantumpc-management-agent/bin/qpc-books-curate`), reaches this VM over SSH and works in
`~/books-curate/` here. Books are opened only in a throwaway box made from the app's own image (gVisor, `--network none`,
uid 2001, read-only root, no capabilities, 1 GB, 1 CPU, library read-only); changes are written by calibre's own library
API in the same kind of box with the library read-write. The app is never stopped.

```bash
# on quantumpc
bin/qpc-books-curate report                       # numbers now: no cover, bad titles, junk authors...
bin/qpc-books-curate scan --all --run NAME        # read every book (3 boxes, ~13 min for 1,327)
bin/qpc-books-curate plan --run NAME              # identify and decide (model + Open Library/Crossref); plan.md
bin/qpc-books-curate apply --run NAME --limit 50  # verified copy of metadata.db and app.db first, then a batch
bin/qpc-books-curate undo --run NAME [--book ID]  # put back one book or everything that run changed
bin/qpc-books-curate audit --run NAME            # C2: a model reads each book as a reader would (title, author,
                                                  #     series, language, cover sheets); audit.json
bin/qpc-books-curate fix --run NAME               # C2: the audit's doubts with a second source; review.md for the rest
bin/qpc-books-curate dupes                        # duplicates with advice per group, deletes nothing
bin/qpc-books-curate test-books ; bin/qpc-books-curate prove-app [--damage]   # the proofs
```

- **Copies before every apply:** `~/books-curate/runs/<run>-apply-<time>/{metadata.db,app.db}.before` here and in
  `~/.local/state/books-curate/runs/<run>/applies/` on quantumpc, with the old covers and `record.json` (old and new
  values). To go back further than `undo`, stop the app and put `metadata.db.before` back exactly like the `app.db`
  rollback above (owner `books`, mode 0640).
- **Schema:** the first write by calibre 9.21 upgraded `metadata.db` from schema 26 to 28 (2026-12-26). The fork reads it
  (`prove-app`); the copy taken before that first apply is the 26 version.
- **New covers show at once:** their rows in `app.db`'s `thumbnail` table are expired; the app's 04:00 task regenerates them.
- **Nightly** (quantumpc cron 03:10 local, before the 03:45 UTC backup): books added or changed since the last run; silent
  when there is nothing. A book a member edited by hand is looked at only for its cover. **Weekly** (Monday 10:00): one
  Telegram message only if books wait for review, with buttons for the clearest proposals.
- **Second pass (C2, 2026-12-26):** the nightly also audits and fixes the books it read (second stage, same apply,
  copies and ledger). A full re-measure needs `scan --ids <every id>` (plain `--all` skips books the tool already
  changed). Measured after the pass: about 4 wrong books in 100 (fresh random samples read one by one).
- **Third pass (C3, 2026-12-26):** a doubt settled by hand is a **verdict** (`qpc-books-curate verdict --run R --book ID
  --field title|authors|series|languages|cover (--right | --set VALUE --source A --source B) --reason ...`), kept in
  `~/.local/state/books-curate/verdicts.json` on quantumpc and honoured while the field keeps the value it was read on.
  `covers --run R` draws contact sheets of 40 for a look; `sweep` lists books of the kinds the samples found; `judge`
  asks Opus for advice on the doubts left. An audit reads only books whose pages that run scanned. Measured after the
  pass: doubts 0; a fresh random 150 read by hand, 0 wrong.
- **Duplicates (C4, 2026-12-26):** Sergio allowed removing duplicated entries without asking again. Before any
  removal: the backup run here, the house check and the vault on quantumpc. Then:

  ```bash
  bin/qpc-books-curate fulltext --run R --ids 1,2,3      # whole text of every file, in the box (words, shingles, imprint)
  bin/qpc-books-curate dedupe --decisions FILE [--ids D,...] [--dry-run]   # merge decided pairs
  bin/qpc-books-curate undo-dedupe --apply dedupe-<time> [--book D]       # put a removed entry back, same id
  ```

  A merge archives the dropped entry (folder, OPF, meta.json, any replaced file of the kept one) in
  `~/books-curate/removed/<apply>/` here and in `~/.local/state/books-curate/removed/<apply>/` on quantumpc for 90
  days, moves its other formats into the kept entry, removes it with calibre's API, and moves members' rows in
  `app.db` (shelves, downloads, read marks, bookmarks, archive, Kobo) to the kept entry, a union with a journal.
  Every removal is listed with its reason in `~/.local/state/books-curate/duplicates-removed.md` on quantumpc.
  Look-alikes of another edition, translation or volume stay, their titles say which, and `distinct.json` keeps
  them off the duplicates list. The nightly puts a file that is already in the library (same bytes) on the weekly
  question with a Merge button; nothing goes without that yes. Old links to a removed id answer "not found".
- **Big shelves (C5, 2026-12-26):** eight public shelves of the admin account work as filters (Ciencia y
  matemáticas, Empresa y crecimiento personal, Ensayo e historia, Fantasía y ciencia ficción, Informática y datos,
  Novelas, Programación, Tesis y manuales; rules in `config/books-shelves.json` in quantumpc). Every book is on one,
  a technical book sometimes on two. From quantumpc:

  ```bash
  bin/qpc-books-curate shelves-check                 # every book on a big shelf, none empty, roles as decided
  bin/qpc-books-curate shelves-place --book 123 --shelf P   # a person's decision; never moved by the tool again
  bin/qpc-books-curate shelves-undo --run c5         # the whole first placement back (journal, app.db copy first)
  bin/qpc-books-curate shelves-roles [--undo]        # members 326 -> 262, MT_DEFAULT_ROLE=262 in .env, restart
  ```

  Every write to `app.db` makes a verified copy first in `~/books-curate/backups/` here. The nightly puts new books
  on their shelf; a doubt goes to the weekly list with a "Put it there" button; a book a person moved is left where
  it is. Members (role 262 since C5) cannot edit, empty or delete a public shelf; their own private shelves need no
  role. `shelves-roles` refuses until the running image carries mt-books C5 (`cps/mt/shelves.py`): without it a
  member who sorts a public shelf is refused and loops on redirects. Deploy the image first, then run it.
  The compose default for `MT_DEFAULT_ROLE` stays 326 on purpose: `shelves-roles` writes 262 in `.env`, after the deploy.
