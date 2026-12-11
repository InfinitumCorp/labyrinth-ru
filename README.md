# labyrinth-ru

Labyrinth *LBRNTH™ in Russia, by **Infinitum Corporation®**. This repo holds what is specific to the
Russia deployment: server setup, TLS, backups and checks. The application code stays in
[InfinitumCorp/infinitum-nexus](https://github.com/InfinitumCorp/infinitum-nexus) (`apps/lbrnth-host`,
`packages/lbrnth`), pinned by commit in `scripts/setup.sh`. No secrets are in this repo: they are
generated on the server or piped in.

## What runs where

| | |
|---|---|
| Server | `labyrinth-russia`, Yandex Cloud ru-central1-e, Ubuntu 24.04, 2 vCPU / 4 GB / 20 GB SSD |
| Public name | `https://lbrnth.cumuluscloud.app` (Cloudflare DNS only, not proxied) |
| Service | `lbrnth-host.service` (systemd, user `lbrnth`), `127.0.0.1:8080`, behind nginx |
| Database | Postgres on the same server, database `lbrnth`, loopback only, role `lbrnth_host` |
| Backups | `lbrnth-pgdump.timer` daily 23:40 UTC to `/var/backups/lbrnth` (keeps 7), then the 00:00 UTC disk snapshot |
| Identity | Cumulus ID, live through `https://id.cumuluscloud.app/api/id/labyrinth-directory` |

The product sites (id.cumuluscloud.app, rchtch.app, mail.cumuluscloud.app) relay `POST /api/labyrinth`
here server to server. Each one's `LBRNTH_ENDPOINT` is `https://lbrnth.cumuluscloud.app/api/labyrinth`.
Every org's data is one AES-256-GCM envelope under a per-org key derived from the master key.

## Set up or upgrade

```bash
# once: the CID directory key, piped from Secret Manager, never printed
gcloud secrets versions access latest --secret lbrnth-cid-directory-key --project infinitum-identity \
  | ssh labyrinth-russia 'sudo install -D -m 0600 /dev/stdin /etc/lbrnth/cid-directory-key'
# GitHub is often unreachable from the server: upload the pinned code from your PC
SHA=$(sed -n 's/^SHA=\${NEXUS_SHA:-\(.*\)}$/\1/p' scripts/setup.sh)
curl -fsSL "https://codeload.github.com/InfinitumCorp/infinitum-nexus/tar.gz/$SHA" \
  | ssh labyrinth-russia "cat > /tmp/infinitum-nexus-$SHA.tar.gz"
# then (again to upgrade after bumping SHA)
ssh labyrinth-russia 'bash -s' < scripts/setup.sh
bash scripts/check.sh
```

`setup.sh` is safe to re-run. It keeps the database, master key and DB password; to upgrade, bump
`SHA` to a newer infinitum-nexus main commit.

## Operate

- Grant a plan: `sudo -u postgres psql -d lbrnth -c "insert into lbrnth.entitlements (org_id, plan, active, source) values ('<cid org id>', 'standard', true, 'operator')"`
- Logs: `sudo journalctl -u lbrnth-host -n 100`
- Restore: stop `lbrnth-host`, then `sudo -u postgres pg_restore -d lbrnth --clean /var/backups/lbrnth/lbrnth-YYYYMMDD.dump`.
- **Master key**: `/etc/lbrnth/master-key`. Losing it loses every org's data. Keep an offline copy.

## Encryption (512-bit)

Every organization is one IF512 envelope: two independent AES-256-GCM layers under a 64-byte
(512-bit) per-organization key, derived from `/etc/lbrnth/master-key` (see infinitum-nexus
`docs/ENCRYPTION.md`). A master key made before 512-bit support is 32 bytes; until it is rotated,
organization keys carry 256 bits.

Rotate a 32-byte master key to 64 bytes (needs a deployed SHA that includes infinitum-nexus #377):

```bash
ssh labyrinth-russia 'bash -s' < scripts/rotate-512.sh              # dry run
ssh labyrinth-russia 'bash -s -- --apply' < scripts/rotate-512.sh   # re-encrypt, about a minute of downtime
bash scripts/check.sh
```

It takes a fresh backup, re-encrypts every organization into a new database under a new 64-byte key,
swaps the databases and key files, and restarts. It keeps the old database (`lbrnth_256_<stamp>`)
and old key (`master-key.256-<stamp>`) for rollback.

- **Rollback:** stop `lbrnth-host`, rename `lbrnth` back to `lbrnth512` and `lbrnth_256_<stamp>` back to `lbrnth`,
  restore `master-key.256-<stamp>` as `master-key`, re-run `setup.sh`.
- **Retire the old key** after the workspace checks out: copy the new `master-key` offline, then
  `sudo -u postgres dropdb lbrnth_256_<stamp>` and `sudo shred -u /etc/lbrnth/master-key.256-<stamp>`.
  Backups older than the rotation still need the old key, so keep its offline copy for 7 days.

## Known limits

- The VM's public IP is dynamic until the static-IP quota increase lands. If the VM is stopped
  and the IP changes, update the DNS record and re-run `setup.sh`.
- Port 22 is open only to the admin IP.
