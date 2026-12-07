#!/bin/bash
# Moves the Labyrinth host from a 32-byte master key to a 64-byte (512-bit) one, so every
# organization is sealed with IF512 under a full 512-bit key. Runs ON labyrinth-russia:
#
#   ssh labyrinth-russia 'bash -s' < scripts/rotate-512.sh              # dry run: changes nothing lasting
#   ssh labyrinth-russia 'bash -s -- --apply' < scripts/rotate-512.sh   # does it (a minute of downtime)
#
# How: a fresh database lbrnth512 is created with the same migrations, a new 64-byte key is
# generated, and infinitum-nexus's move-cli copies every organization into it, opening each
# envelope under the old key and sealing it under the new one. Then the databases are swapped by
# name, the key files are swapped, and the host restarts. The old database and key are KEPT for
# rollback (see README); nothing is deleted. Keys never leave the server and are never printed.
#
# Needs the deployed code to accept 64-byte keys (infinitum-nexus PR #377): bump SHA in setup.sh
# to a main commit that includes it and run setup.sh first. This script checks.
set -euo pipefail
APPLY=""; [ "${1:-}" = "--apply" ] && APPLY=1
log() { echo "[rotate-512] $*"; }
STAMP=$(date -u +%Y%m%d%H%M)
REL=$(readlink -f /opt/lbrnth/current)
TMPROLE=lbrnth_move

cleanup_temp() {
  sudo -u postgres psql -qtA -c "select 1 from pg_roles where rolname = '$TMPROLE'" | grep -q 1 && {
    for db in lbrnth lbrnth512; do
      sudo -u postgres psql -qtA -c "select 1 from pg_database where datname = '$db'" | grep -q 1 \
        && sudo -u postgres psql -d "$db" -q -c "drop owned by $TMPROLE" >/dev/null 2>&1 || true
    done
    sudo -u postgres psql -q -c "drop role if exists $TMPROLE" >/dev/null
  }
  sudo rm -f /etc/lbrnth/move-target-url
}

# 1. Preconditions
KEYLEN=$(sudo base64 -d /etc/lbrnth/master-key | wc -c)
if [ "$KEYLEN" = 64 ]; then log "master key is already 64 bytes; nothing to do"; exit 0; fi
if [ "$KEYLEN" != 32 ]; then log "unexpected master key length ($KEYLEN bytes); stopping"; exit 1; fi
if ! sudo grep -q 'masterKey.length !== 64 && masterKey.length !== 32' "$REL/apps/lbrnth-host/src/config.ts"; then
  log "the deployed code ($REL) still requires a 32-byte key."
  log "bump SHA in scripts/setup.sh to a main commit that includes infinitum-nexus #377, run setup.sh, then run this again."
  exit 1
fi
if sudo -u postgres psql -qtA -c "select 1 from pg_database where datname = 'lbrnth512'" | grep -q 1; then
  log "database lbrnth512 already exists (an earlier run?). Inspect it, drop it, then run this again."
  exit 1
fi
for f in "$REL"/supabase/migrations/*lbrnth*.sql; do
  case "$(basename "$f")" in 20261111_lbrnth_store.sql|20261111_lbrnth_host_role_grants.sql) ;; *) log "note: $(basename "$f") is not applied by setup.sh either; check it before applying";; esac
done
log "source: $(sudo -u postgres psql -d lbrnth -qtA -c 'select count(*) from lbrnth.org_snapshots') organization snapshots"

# 2. Target database with the same schema and grants as setup.sh gives the live one
sudo -u postgres createdb lbrnth512
trap 'log "failed; the live database and key were not touched"; cleanup_temp' ERR
sudo -u postgres psql -d lbrnth512 -q -v ON_ERROR_STOP=1 -f "$REL/supabase/migrations/20261111_lbrnth_store.sql" >/dev/null
sudo -u postgres psql -d lbrnth512 -q -v ON_ERROR_STOP=1 -f "$REL/supabase/migrations/20261111_lbrnth_host_role_grants.sql" >/dev/null

# 3. A temporary operator role for the copy (insert on snapshots and entitlements), dropped afterwards
MOVEPW=$(openssl rand -hex 24)
sudo -u postgres psql -q -v ON_ERROR_STOP=1 -v pw="$MOVEPW" <<'SQL' >/dev/null
select format('create role lbrnth_move login password %L', :'pw') \gexec
SQL
sudo -u postgres psql -d lbrnth512 -q -v ON_ERROR_STOP=1 <<'SQL' >/dev/null
grant usage on schema lbrnth to lbrnth_move;
grant select, insert on all tables in schema lbrnth to lbrnth_move;
grant usage on all sequences in schema lbrnth to lbrnth_move;
SQL
printf 'postgresql://%s:%s@127.0.0.1:5432/lbrnth512' "$TMPROLE" "$MOVEPW" | sudo install -m 0600 /dev/stdin /etc/lbrnth/move-target-url
unset MOVEPW

# 4. The new 64-byte key (kept if an earlier dry run made one)
if ! sudo test -f /etc/lbrnth/master-key.512; then
  openssl rand -base64 64 | tr -d '\n' | sudo install -m 0600 /dev/stdin /etc/lbrnth/master-key.512
fi

move() {
  (cd "$REL" && sudo env TARGET_MASTER_KEY_FILE=/etc/lbrnth/master-key.512 TARGET_DATABASE_URL_FILE=/etc/lbrnth/move-target-url \
    /usr/local/bin/node --experimental-strip-types apps/lbrnth-host/src/move-cli.ts --all "$@")
}

if [ -z "$APPLY" ]; then
  move
  cleanup_temp
  sudo -u postgres dropdb lbrnth512
  trap - ERR
  log "dry run done: nothing changed (the new key file /etc/lbrnth/master-key.512 is kept for the real run)."
  log "run again with --apply to re-encrypt."
  exit 0
fi

# 5. Copy with the host stopped, so no write lands between the copy and the swap
sudo /usr/local/sbin/lbrnth-pgdump
log "fresh backup written to /var/backups/lbrnth"
sudo systemctl stop lbrnth-host
trap 'log "failed; restarting the host on the old database and key"; cleanup_temp; sudo systemctl start lbrnth-host' ERR
move --apply
SRC=$(sudo -u postgres psql -d lbrnth -qtA -c 'select count(*) from lbrnth.org_snapshots')
DST=$(sudo -u postgres psql -d lbrnth512 -qtA -c 'select count(*) from lbrnth.org_snapshots')
if [ "$SRC" != "$DST" ]; then log "count mismatch: $SRC source, $DST copied"; false; fi
log "re-encrypted $DST organizations under the 512-bit key"
cleanup_temp

# 6. Swap databases by name and the key files, then point the env at the new key
sudo -u postgres psql -q -v ON_ERROR_STOP=1 <<SQL >/dev/null
select pg_terminate_backend(pid) from pg_stat_activity where datname in ('lbrnth', 'lbrnth512') and pid <> pg_backend_pid();
alter database lbrnth rename to lbrnth_256_$STAMP;
alter database lbrnth512 rename to lbrnth;
SQL
sudo mv /etc/lbrnth/master-key "/etc/lbrnth/master-key.256-$STAMP"
sudo mv /etc/lbrnth/master-key.512 /etc/lbrnth/master-key
sudo awk -v kf=/etc/lbrnth/master-key 'BEGIN { getline k < kf } /^LBRNTH_MASTER_KEY=/ { print "LBRNTH_MASTER_KEY=" k; next } { print }' /etc/lbrnth/env \
  | sudo install -m 0600 /dev/stdin /etc/lbrnth/env.new
sudo mv /etc/lbrnth/env.new /etc/lbrnth/env
trap - ERR

# 7. Start and check
sudo systemctl start lbrnth-host
for _ in $(seq 1 30); do curl -fsS http://127.0.0.1:8080/health >/dev/null 2>&1 && break; sleep 1; done
log "health: $(curl -s http://127.0.0.1:8080/health)"
log "done. Kept for rollback: database lbrnth_256_$STAMP and key /etc/lbrnth/master-key.256-$STAMP."
log "next: copy the NEW /etc/lbrnth/master-key offline, check the workspace, then follow README > Encryption to retire the old ones."
