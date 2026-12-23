# books on the Oracle VM

Compose project `books`: `calibre-web` (no published port, 1 GB, 1 CPU) behind `books-edge`
(nginx, `:9444`, mTLS with the CA "MultitecUA books origin CA"). Prepared 2026-12-23; the live
site stays at home (`../docker-compose.yml`) until Sergio picks the switch day.

| Path on the VM | What |
|---|---|
| `~/code/calibre-web-ui-template/oracle/` | this folder (git clone) |
| `/home/ubuntu/books/library` | copy of the library, filled by quantumpc `bin/qpc-books-sync-oracle` |
| `/home/ubuntu/books/config` | `app.db` + `.key`, same tool |
| `/home/ubuntu/books/certs` | `server.crt`, `server.key` (0600), `ca.crt` (`bin/qpc-books-origin-pki`) |

```bash
cd ~/code/calibre-web-ui-template/oracle
docker compose config -q && docker compose build && docker compose up -d
```

Everything else (backups, checks, the switch) is in the quantumpc repo:
`docs/guides/books-move-to-oracle-runbook.md`.
