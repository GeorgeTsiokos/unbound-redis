# Docker Compose

Single-host deployment of Unbound and Redis. For overall architecture, image provenance, and upstream options, see the [root README](../README.md).

| File | Purpose |
|---|---|
| [`compose.yaml`](compose.yaml) | Runs `unbound` (`backend`, `egress`) and `redis` (`backend` internal network) |
| [`unbound.conf`](unbound.conf) | Unbound configuration, mounted read-only |
| [`users.acl`](users.acl) | Redis ACL file (`default` cache-only user + `admin` user) |
| [`cachedb-secret.conf`](cachedb-secret.conf) | Unbound `secret-seed` and Redis password include file |

Redis holds the shared cache in memory only—there is no volume, AOF, or RDB snapshot. Restarting `unbound` preserves cached answers in Redis, whereas recreating `redis`, running `docker compose down`, or rebooting the host clears the cache.

## Quick start

1. Replace every `change-me-*` placeholder in [`users.acl`](users.acl) and [`cachedb-secret.conf`](cachedb-secret.conf) with random values (for example, `openssl rand -hex 16`), keeping the passwords matching across both files.
2. In [`unbound.conf`](unbound.conf), replace `your-location-id` on both `forward-addr` lines with the DoT subdomain of your Cloudflare Zero Trust Gateway DNS location:

   ```text
   forward-addr: 162.159.36.5@853#your-location-id.cloudflare-gateway.com
   forward-addr: 162.159.46.5@853#your-location-id.cloudflare-gateway.com
   ```

3. By default, DNS binds to `127.0.0.1` so the stack is not exposed as an open resolver. To serve other hosts, create a `.env` file next to [`compose.yaml`](compose.yaml) and set `DNS_BIND` to the host IP clients should query:

   ```dotenv
   DNS_BIND=192.168.1.10
   ```

   [`unbound.conf`](unbound.conf) permits `127.0.0.0/8` and the default Docker bridge range (`172.16.0.0/12`). For LAN clients, add an `access-control: <your LAN CIDR> allow` line to [`unbound.conf`](unbound.conf). If Docker allocates the Compose network from `192.168.0.0/16` (check `docker network inspect`), add `access-control: 192.168.0.0/16 allow` as well or pin the subnet to `172.x` via `ipam` in [`compose.yaml`](compose.yaml).

4. Start the stack:

   ```sh
   docker compose up -d
   ```

5. Query the resolver (host port 53 maps to container port 5353 because Unbound runs as a non-root user):

   ```sh
   dig @127.0.0.1 example.com
   ```

   If you set `DNS_BIND`, query that address instead of `127.0.0.1`.

## Verify

Check how many keys are cached in Redis (using the `admin` user password from [`users.acl`](users.acl)):

```sh
docker compose exec -e REDISCLI_AUTH=<admin-password> redis redis-cli --user admin dbsize
```

Inspect Unbound statistics (`num.query.cachedb` counts answers served from Redis):

```sh
docker compose exec unbound /usr/sbin/unbound-control -c /etc/unbound/unbound.conf stats_noreset
```

## Security notes

- **Container hardening:** Unbound runs as UID `65532` and Redis runs as UID `999`. Both containers use a read-only root filesystem (with `tmpfs` mounts for `/tmp` and `/data`), drop all Linux capabilities (`cap_drop: [ALL]`), and set `no-new-privileges:true`.
- **Resource limits:** [`compose.yaml`](compose.yaml) caps memory (`mem_limit: 128m` for Redis with `--maxmemory 64mb`, `mem_limit: 256m` for Unbound) and process counts (`pids_limit: 128`).
- **Resolver fingerprint:** [`unbound.conf`](unbound.conf) enables `hide-identity: yes` and `hide-version: yes` so Unbound does not disclose its hostname or version to `CHAOS` queries.
- **Exposure & NAT edge cases:** DNS binds to `127.0.0.1` by default; widen it deliberately with `DNS_BIND` and matching `access-control` rules. Note that Docker-published ports bypass `ufw` on Linux by default, and Docker Desktop or rootless Docker SNAT client connections to the bridge gateway IP (preventing per-client `access-control` filtering).
- **Redis trust boundary:** Redis enforces ACL authentication (`default` restricted to cache commands, `admin` for inspection), uses a per-deployment `secret-seed` via [`cachedb-secret.conf`](cachedb-secret.conf), is not published on a host port, and sits on an `internal: true` `backend` network with zero internet egress. Because Unbound trusts cached Redis entries, keep host access and [`users.acl`](users.acl)/[`cachedb-secret.conf`](cachedb-secret.conf) restricted to trusted operators.

## Examples

- **[`examples/synology/`](examples/synology/):** Synology DSM / Container Manager deployment for long-term testing (adds bounded JSON log rotation, explicit `tmpfs` size caps, `DNS_PORT` override, and NAS file permissions).

## Tests

[`tests/compose-test.sh`](../tests/compose-test.sh) runs an end-to-end check from the repository root: it verifies that a first query populates Redis, a restarted Unbound answers from Redis and promotes the answer to its in-memory cache on repeat queries, stale records are served while upstream DoT is disconnected, unseen names fail during that outage, and hot names continue to answer from memory when both Redis and upstream are down.

```sh
IMAGE=unbound-redis:dev CF_GATEWAY_ID=<location-id> tests/compose-test.sh
```

`IMAGE` selects the Unbound image under test. When `CF_GATEWAY_ID` is unset, the test forwards to `1.1.1.1` over DNS-over-TLS with certificate verification.
