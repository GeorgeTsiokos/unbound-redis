# Synology DSM / Container Manager Example

Example Docker Compose setup for long-term testing of `unbound-redis` on a Synology NAS (DSM 7.2+ with Container Manager). It extends the base [Docker Compose deployment](../../README.md) with bounded JSON log rotation, explicit `tmpfs` size caps, and configurable `DNS_BIND` / `DNS_PORT` variables.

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

1. **Generate random credentials** (keeps `users.acl` and `cachedb-secret.conf` in sync):

   ```sh
   cd /volume1/docker/unbound-redis
   UNBOUND_PASS="$(openssl rand -hex 16)"
   ADMIN_PASS="$(openssl rand -hex 16)"
   SECRET_SEED="$(openssl rand -hex 16)"

   sed -i "s/change-me-unbound-password/${UNBOUND_PASS}/g; s/change-me-admin-password/${ADMIN_PASS}/g" users.acl
   sed -i "s/change-me-unbound-password/${UNBOUND_PASS}/g; s/change-me-secret-seed/${SECRET_SEED}/g" cachedb-secret.conf
   echo "Admin password (save for redis-cli inspection): ${ADMIN_PASS}"
   ```

2. **Configure `.env`** with your Synology NAS LAN IP (and `DNS_PORT=5353` if Synology DNS Server or another service already binds port `53`):

   ```dotenv
   DNS_BIND=192.168.1.50
   DNS_PORT=53
   ```

3. **Edit `unbound.conf`**:
   - Replace `your-location-id` on both `forward-addr` lines with your Cloudflare Zero Trust Gateway DNS location ID (or switch both lines to `1.1.1.1@853#cloudflare-dns.com` and `1.0.0.1@853#cloudflare-dns.com` to test against public Cloudflare DoT).
   - Add your LAN subnet under `access-control` so LAN clients are permitted (by default [`docker-compose/unbound.conf`](../../unbound.conf) only permits `127.0.0.0/8` and `172.16.0.0/12`):

     ```text
     access-control: 192.168.0.0/16 allow
     access-control: 10.0.0.0/8 allow
     ```

4. **Set Synology file ownership and permissions** (required because both containers run non-root with `cap_drop: [ALL]`):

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
   - From another host on your LAN:

     ```sh
     dig @192.168.1.50 health.check
     dig @192.168.1.50 example.com
     ```

## Long-term monitoring

Inspect Unbound cache hits, Redis hits (`num.query.cachedb`), expired/stale serves (`total.num.expired`), and prefetches:

```sh
sudo docker compose -f /volume1/docker/unbound-redis/compose.yaml exec unbound \
  /usr/sbin/unbound-control -c /etc/unbound/unbound.conf stats_noreset \
  | grep -E '^(total\.num\.(queries|cachehits|cachemiss|prefetch|expired)|num\.query\.cachedb|mem\.)'
```

Inspect Redis key count, hit/miss stats, evictions, and memory usage:

```sh
sudo docker compose -f /volume1/docker/unbound-redis/compose.yaml exec -e REDISCLI_AUTH='<admin-password>' redis \
  redis-cli --user admin info stats memory keyspace
```

Check container memory and CPU utilization:

```sh
sudo docker stats --no-stream unbound-redis-unbound-1 unbound-redis-redis-1
```
