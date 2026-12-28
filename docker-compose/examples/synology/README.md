# Synology DSM / Container Manager Example

Example Docker Compose setup for running `unbound-redis` on a Synology NAS (DSM 7.2+ with Container Manager). It extends the base [Docker Compose deployment](../../README.md) with bounded JSON log rotation, explicit `tmpfs` size caps, and configurable `DNS_BIND` / `DNS_PORT` variables.

## Folder layout

Place these files together on your Synology (for example under `/volume1/docker/unbound-redis`):

```text
/volume1/docker/unbound-redis/
├── compose.yaml
├── .env
├── unbound.conf
├── users.acl
└── cachedb-secret.conf
```

Copy [`compose.yaml`](compose.yaml) and [`.env.example`](.env.example) (renamed to `.env`) from this directory, and copy the three configuration templates from [`docker-compose/`](../../):

- [`unbound.conf`](../../unbound.conf)
- [`users.acl`](../../users.acl)
- [`cachedb-secret.conf`](../../cachedb-secret.conf)

## Setup

1. **Generate random credentials** (keeps `users.acl` and `cachedb-secret.conf` in sync; Redis refuses to start if `change-me-*` placeholders remain). Either run `sudo scripts/init-secrets.sh compose /volume1/docker/unbound-redis` (and optionally `sudo scripts/init-secrets.sh --check compose /volume1/docker/unbound-redis` to verify `secret-seed` and password alignment) from a clone—which writes both files with mode `0600` and container UID ownership `999:1000` and `65532:65532` automatically when run as root—or run directly on the NAS (uses `umask 077` and atomic heredoc writes so secrets are never world-readable or exposed in process arguments):

   ```sh
   (
     set -eu
     umask 077
     cd /volume1/docker/unbound-redis
     UNBOUND_PASS="$(openssl rand -hex 16)"
     ADMIN_PASS="$(openssl rand -hex 16)"
     SECRET_SEED="$(openssl rand -hex 16)"

     tmp_acl="$(mktemp users.acl.tmp.XXXXXX)"
     cat > "$tmp_acl" <<EOF
   user default on >${UNBOUND_PASS} ~* -@all +get +set +setex +expire +select +ping
   user admin on >${ADMIN_PASS} ~* &* +@all
   EOF
     chmod 600 "$tmp_acl"
     mv "$tmp_acl" users.acl

     tmp_cfg="$(mktemp cachedb-secret.conf.tmp.XXXXXX)"
     cat > "$tmp_cfg" <<EOF
   cachedb:
       secret-seed: "${SECRET_SEED}"
       redis-server-password: "${UNBOUND_PASS}"
   EOF
     chmod 600 "$tmp_cfg"
     mv "$tmp_cfg" cachedb-secret.conf
   )
   ```

2. **Configure `.env`** with your Synology NAS LAN IP (and `DNS_PORT=5353` if Synology DNS Server or another service already binds port `53`):

   ```dotenv
   DNS_BIND=192.168.1.50
   DNS_PORT=53
   ```

3. **Edit `unbound.conf`**:
   - Replace `your-location-id` on both `forward-addr` lines (`<address>@853#<cert-name>`: the upstream resolver's address, port `853`, and after `#` the name its TLS certificate must match) with your Cloudflare Zero Trust Gateway DNS location ID, or switch both lines to another upstream from the [root README](../../../README.md#configuration) (such as `1.1.1.1@853#cloudflare-dns.com` and `1.0.0.1@853#cloudflare-dns.com`).
   - Add your LAN subnet under `access-control` so LAN clients are permitted (by default [`docker-compose/unbound.conf`](../../unbound.conf) only permits `127.0.0.0/8` and `172.16.0.0/12`):

     ```text
     access-control: 192.168.0.0/16 allow
     access-control: 10.0.0.0/8 allow
     ```

4. **Set Synology file ownership and permissions** (required because both containers run non-root with `cap_drop: [ALL]`; `users.acl` and `cachedb-secret.conf` are already mode `0600` from Step 1, and `chmod 600` below confirms it):

   ```sh
   sudo chmod 755 /volume1/docker/unbound-redis
   sudo chown 999:1000 /volume1/docker/unbound-redis/users.acl
   sudo chmod 600 /volume1/docker/unbound-redis/users.acl
   sudo chown 65532:65532 /volume1/docker/unbound-redis/cachedb-secret.conf
   sudo chmod 600 /volume1/docker/unbound-redis/cachedb-secret.conf
   sudo chmod 644 /volume1/docker/unbound-redis/unbound.conf
   ```

5. **Start the stack** via SSH (or in **Container Manager > Project > Create** pointing at `/volume1/docker/unbound-redis`):

   ```sh
   cd /volume1/docker/unbound-redis
   sudo docker compose up -d
   ```

6. **DSM Firewall & smoke test**:
   - If DSM Firewall is enabled (*Control Panel > Security > Firewall*), allow UDP and TCP on `DNS_PORT` (default `53`) from your LAN subnet only.
   - From another host on your LAN (pass `-p <DNS_PORT>` if you changed `DNS_PORT` from `53`):

     ```sh
     dig @192.168.1.50 health.unbound.local.   # expects 192.0.2.97
     dig @192.168.1.50 example.com
     ```

## Monitoring

Inspect Unbound cache hits, Redis hits (`num.query.cachedb`), expired/stale serves (`total.num.expired`), and prefetches:

```sh
sudo docker compose -f /volume1/docker/unbound-redis/compose.yaml exec unbound \
  /usr/sbin/unbound-control -c /etc/unbound/unbound.conf stats_noreset \
  | grep -E '^(total\.num\.(queries|cachehits|cachemiss|prefetch|expired)|num\.query\.cachedb|mem\.)'
```

Inspect Redis key count, hit/miss stats, evictions, and memory usage (reads the `admin` password from `/etc/redis/users.acl` inside the container so it stays out of host process listings and shell history):

```sh
sudo docker compose -f /volume1/docker/unbound-redis/compose.yaml exec redis \
  sh -c 'REDISCLI_AUTH="$(awk '\''/^user admin / {sub(/^>/, "", $4); print $4}'\'' /etc/redis/users.acl)"; export REDISCLI_AUTH; exec redis-cli --user admin info stats memory keyspace'
```

Check container memory and CPU utilization:

```sh
sudo docker stats --no-stream unbound-redis-unbound-1 unbound-redis-redis-1
```
