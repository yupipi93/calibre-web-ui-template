# books on the Oracle VM: contained

Compose project `books` on the Oracle VM (arm64). Hardened per the quantumpc repo's
`docs/plans/books-fortress/` (audit A1 section 3, decisions D12-D16, contracts C2-C4, C9, C10).
Lane L3 built it on 2026-12-24; F2 added the edge in gVisor, the health check and the RUNBOOK; F6 the write limit and the disk guard; F7 the quota.

```
gate (Cloud Run, IAP) --mTLS--> :9444 books-edge (nginx, gVisor, uid 2002) --books-app--> mt-books app (gVisor, uid 2001, 10.89.44.10)
```

| Layer | What holds |
|---|---|
| Account | the app runs as `books` (2001: no shell, no sudo, not in `docker`). `ubuntu` is only in group `books`, so it can read for the backup |
| Disk | an ext4 user quota on `/` for the books account (30 GB, 200,000 files; `fallocate` included, F7), re-applied after every boot by `books-quota.service`; writes capped at 25 MB/s; `books-disk-guard` warns past 24 GB and stops only the app past 28 GB, or past 1 GB/hour growth with under 15 GB free on `/`, keeping it stopped with a marker |
| Box | `runtime: runsc` for both containers (gVisor, kernel `4.19.0-gvisor` inside; gVisor cannot use Docker's DNS, so the app has a fixed address and the edge an `extra_hosts` line), `cap_drop: ALL`, `no-new-privileges`, read-only root, tmpfs `/tmp` and the cache, `pids_limit` |
| Network | the app sits only on `books-app` (`internal` + `isolated`: no route out and no host address on `br-books-app`). Host table `inet books_guard` drops every NEW connection from `br-books*` |
| Door | TLS 1.3 only. The client certificate must be signed by the books CA **and** its SHA-1 must be in `nginx/client-pins.map` (today only the gate's), otherwise 403. Any Host other than the public names gets 421. The upstream always gets `Host: books.multitecua.com`, `X-Forwarded-For` comes only from the gate's `X-Books-Client-Ip`, and identity headers are blanked |
| Supply chain | `books-app:hardened` has calibre baked in at build time from the mod pinned by digest. Nothing downloads at start. The ImageMagick policy is an allow-list and setuid bits are stripped |
| IAP keys | `books-iap-keys.timer` runs hourly as `books-keys` (2003) and fetches Google's keys into `/srv/books-iap-keys/public_key.json`, after validating them. The app gets them read-only at `/run/iap-keys` |

A second host of the same edge, `koreader.multitecua.com`, serves e-readers from `books-device` (optional, off by default):

```
device gate (Cloud Run) --mTLS, own pin list--> :9444 books-edge --books-device--> books-device (gVisor, 10.89.45.10, outbox read-only)
```

It shares no network, secret or certificate with the app. RUNBOOK, "E-readers".

## Files

| Path | What |
|---|---|
| `docker-compose.yml` | the two services and the two networks. **`BOOKS_APP_IMAGE`** in `.env` switches to the fork image (lane L1, then also `BOOKS_APP_HEALTH_PATH=/health`) |
| `app/` | `Dockerfile`, `policy.xml`, and `build.sh`, which builds on the VM with every `FROM` pinned by digest |
| `nginx/` | `books-edge.conf`, `client-pins.map` (the allow-list), `proxy-headers.inc`; for e-readers `device-edge.conf`, `device-pins.map` (committed empty), `device-headers.inc` |
| `guard/` | `books-guard.nft` and `books-guard.service`. The unit owns one table, has no `Requires=` on Docker, and never runs `flush ruleset` |
| `keys/` | the fetcher (`--self-test`) and its service and timer |
| `install.sh` | the host side, idempotent. `--migrate-from DIR` runs once, `--uninstall` keeps data and accounts |
| `health-check.sh` | runs on the VM: books data over 85 % of the disk guard's limit, app stopped by the guard, under 20 GB free on `/`, IAP keys older than 3 days, guard, both containers healthy in gVisor. `--self-test`. quantumpc's `health.sh` calls it |
| `disk-guard/` | `books-quota` (apply, status, off) and its boot unit; `books-disk-guard` (tick, status, clear, budget, `--self-test`), its every-minute timer, and the one config file for both. With the compose write limit (25 MB/s) it bounds `/srv/books`, which has no file system of its own (F6, D29) |
| `RUNBOOK.md` | start, stop, update, roll back, after a reboot, the disk guard |
| `verify-containment.sh` | **the proof**: every test in A1's table plus A3-03/06, C3, C4 and the V2 limits (IPv6, swap, edge runtime, write limit, disk guard, quota and W2's fallocate attack, start order), each with a negative control. Exit 0 = all pass. Runs on quantumpc |
| `verify-device.sh`, `test-device-edge.sh` | the proof of the e-reader door, run by `verify-containment.sh` on the VM; and the rig that runs it on quantumpc with throwaway certificates, then again with each defence removed, when it must fail |

## Paths on the VM

| Path | Owner, mode | What |
|---|---|---|
| `/srv/books/library`, `/srv/books/config` | `books:books` 2750, files 0640 | the library, `app.db` and `.key` |
| `/srv/books/outbox` | `books:books` 0750 | copies of the books queued for e-readers and `snapshot.json`; written by the app, read by `books-device` |
| `/srv/books-edge/certs` | `root:books-edge` 0750, `server.key` 0640 | the edge's server pair and the CA |
| `/srv/books-iap-keys` | `books-keys` 0755 | `public_key.json` |
| `/etc/books-guard/books-guard.nft` | root | the table |
| `/etc/docker/daemon.json` | root | **only** `runtimes.runsc`. Running the shim by name lost `docker logs` and exit codes on Docker 29.9.2, so this file was the fallback (validated, then reloaded, never restarted) |

## Operate

Day-to-day steps are in [RUNBOOK.md](RUNBOOK.md).

```bash
cd ~/code/calibre-web-ui-template/oracle
app/build.sh                        # after a change to the image (niced)
./install.sh                        # idempotent; prints CHANGED lines only for what it changed
docker compose config -q && docker compose up -d
# from quantumpc:
./verify-containment.sh             # exit 0 or it is not contained
```

- **Never restart Docker** (Minecraft runs here, and `live-restore` is off). Use `systemctl reload docker` after `dockerd --validate`.
- **Rotating a client certificate:** add the new fingerprint to `client-pins.map`, commit, pull on the VM, run `docker compose up -d books-edge` (the edge reads the map at start). Then roll the gate and remove the old line.
- **Without gVisor:** set `BOOKS_APP_RUNTIME=runc` in `.env`. `verify-containment.sh` then fails A1-10, as it should.
- The nightly backup (`~/books/bin/oracle.env`) reads `/srv/books` through group `books`.
