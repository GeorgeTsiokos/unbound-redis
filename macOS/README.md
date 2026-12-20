# macOS

This guide covers running Unbound and Redis **for local testing and development** with Apple's native [`container`](https://github.com/apple/container) CLI on **macOS 26+ (Apple silicon)**—not as a system-wide Mac or LAN resolver. If you use Docker Desktop, Colima, or OrbStack on macOS, use [`../docker-compose/`](../docker-compose/) instead.

For overall architecture, image provenance, and upstream options, see the [root README](../README.md).

## Requirements

- macOS 26 or later on Apple silicon (`arm64`)
- Apple's [`container`](https://github.com/apple/container/releases) CLI
- `jq` (`brew install jq`), used by [`up.sh`](up.sh)
- macOS built-in `bash`, `dig`, and `openssl`

## Quick start

From `macOS/`:

```sh
./up.sh
dig @127.0.0.1 -p 1053 example.com
```

While `forward-addr` in [`unbound.conf`](unbound.conf) still contains the `your-location-id` placeholder, `up.sh` forwards to `1.1.1.1` and `1.0.0.1` over DoT; edit `forward-addr` in [`unbound.conf`](unbound.conf) to use another upstream.

### Environment overrides and scripts

- `UNBOUND_IMAGE`: overrides the default Unbound image (useful for testing a local or pinned build).
- `DNS_BIND` / `DNS_PORT`: host listen address and port (default `127.0.0.1:1053`). Pass `DNS_PORT=<port> ./test.sh` if you override the port (`test.sh` queries `127.0.0.1`).
- [`up.sh`](up.sh): safe to rerun; uses digest-pinned default `REDIS_IMAGE` and `UNBOUND_IMAGE`, generates ephemeral per-run Redis ACL passwords and Unbound `secret-seed` inside `${XDG_STATE_HOME:-~/.local/state}/unbound-redis` (`0700` host barrier, `0600` unmounted `admin-password`, `0755`/`0644` mounted dirs/files for container UIDs `999` and `65532`), renders `unbound.conf`, and waits for both Redis (`256M` VM limit—Apple `container` requires >= 200 MiB—with `maxmemory 64mb`) and Unbound (`256M` VM limit) readiness before returning.
- [`down.sh`](down.sh): stops and removes both containers, deletes the `unbound-redis` network, removes all rendered config and ephemeral credential files, and reports only what was removed (exiting non-zero on real removal errors).
- [`test.sh`](test.sh): runs preflight checks (verifying Redis rejects unauthenticated `PING`), queries `example.com` (retrying the initial cold DoT handshake), verifies the record lands in Redis, restarts Unbound to confirm a Redis hit (`num.query.cachedb` increases), verifies a repeat query hits Unbound's in-memory cache without incrementing `num.query.cachedb`, and checks local `health.unbound.local.` resolution. Upstream-outage behavior is tested in [`../tests/compose-test.sh`](../tests/compose-test.sh).

Redis runs in memory only with no persistent volume, so stopping or replacing containers starts with an empty cache.

## Caveats

- macOS refuses to bind a specific host IP below port 1024, which is why the default is `127.0.0.1:1053`.
- Containers cannot resolve each other by bare hostname on a custom network yet ([apple/container#1809](https://github.com/apple/container/issues/1809)). [`up.sh`](up.sh) inspects Redis's IP and renders [`unbound.conf`](unbound.conf) into `~/.local/state/unbound-redis/conf/unbound.conf`.
- The Unbound image contains no shell, and `container` does not support single-file bind mounts, so the rendered configuration directory is mounted at `/etc/unbound`.

## CI status

GitHub's macOS runners lack nested virtualization, so CI cannot execute `container`. CI runs `shellcheck`, `unbound-checkconf`, a 4-way configuration drift check keeping shared Unbound settings aligned across [`../unbound.conf`](../unbound.conf), [`../docker-compose/unbound.conf`](../docker-compose/unbound.conf), [`../kubernetes/unbound.conf`](../kubernetes/unbound.conf), and [`unbound.conf`](unbound.conf), and a cross-deployment image pin drift check (plus Renovate extraction coverage) on [`up.sh`](up.sh). Run `./test.sh` locally on a Mac after changes to `macOS/`.
