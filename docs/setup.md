# Setup

## Prerequisites

- Linux host with Docker Engine
- Docker Compose (`docker compose` plugin or `docker-compose` binary)
- User permissions to run Docker
- Mullvad WireGuard details
- Intel TerraMaster NAS users: TOS 6/7 with `/dev/dri` exposed for Jellyfin hardware acceleration
- If Docker is not on `PATH`, set `DOCKER_BIN` and/or `DOCKER_COMPOSE_BIN` before running the helper scripts.

## Interactive setup (recommended)

```bash
./scripts/stack.sh setup
```

What it does:
- prompts for required settings
- writes `.env`
- creates missing media/config directories under `COMMON_PATH` and reuses existing folders safely
- detects the render device's numeric group for Jellyfin, falling back to the host `render` group
- generates the Homarr encryption key and Gluetun telemetry API key when missing
- creates Homarr, Glances, and Gluetun configuration directories with restricted permissions
- runs compose preflight validation (auto-detects `docker compose` or `docker-compose`, with override support)

## Non-interactive setup

Use this when provisioning through scripts or CI:

```bash
./scripts/stack.sh setup --non-interactive --env-file .env
```

Requirements:
- `.env` already exists
- all required variables are populated

If configuring manually, copy `.env.example`, edit it, then run the non-interactive setup command above. It creates mandatory Gluetun auth and Glances configuration files and generates missing secrets. `HOMARR_BASE_URL` must be the browser-facing origin without a path, such as `http://nas.local:8090`.

Mullvad provider mode requires `WIREGUARD_PRIVATE_KEY` and `WIREGUARD_ADDRESSES` from your downloaded configuration. Gluetun selects its server through `SERVER_COUNTRIES`; it supplies the server public key and endpoint. Legacy `WIREGUARD_PUBLIC_KEY` and `WIREGUARD_ENDPOINT` entries are unnecessary. The full-tunnel allowed IP default and explicit `VPN_INTERFACE=tun0` preserve qBittorrent's binding.

## Homarr configuration

Set the Homarr and Seerr browser URLs to the LAN addresses clients actually use. Setup generates Homarr's encryption key and the Gluetun telemetry key. Preserve both keys when migrating an existing installation.

Homarr is configured after first start because its database contains users and encrypted credentials. Follow [`homarr.md`](homarr.md) for the exact boards, integrations, privacy boundaries, appearance, and backup procedure.

## TerraMaster Docker Manager

On TOS 6/7, keep this stack as one Docker Manager project when possible. Use the repository's `docker-compose.yml` and `.env` together so service names, networks, healthchecks, and shared paths stay consistent.

Do not start by changing NAS kernel modules or graphics drivers if transcoding fails. First verify:
- `/dev/dri` exists on the NAS
- `/dev/dri/renderD128` exists
- `JELLYFIN_RENDER_GID` matches the host render group or the render device group
- Jellyfin playback settings are configured for Intel QSV or VA-API

## LAN binding

`BIND_IP=0.0.0.0` exposes the nginx and Seerr ports on all NAS interfaces, which is convenient for normal LAN use. Use `BIND_IP=127.0.0.1` for localhost-only testing.

Keep both exposed ports behind your router. Docker-published ports usually bypass the NAS host firewall, so do not rely on it alone. Do not forward nginx, Seerr, or the qBittorrent WebUI publicly.

nginx adds two LAN-only checks in `nginx/conf.d/default.conf`:

- **Client address.** Only private and loopback addresses are served: `10.0.0.0/8`, `172.16.0.0/12`, `192.168.0.0/16`, `127.0.0.0/8`, IPv6 ULA and link-local. Other clients get 403, even if a router port-forward is added by mistake. This works only when nginx sees the real client address. Rootless Docker/Podman port forwarding, or a router that rewrites the source of forwarded traffic, makes every client look private, so the router stays the main boundary.
- **Host name.** Only IP addresses, `localhost`, single-label names such as `nas`, and names ending in `.local`, `.lan`, `.home`, `.home.arpa`, `.internal` or `.localdomain` are served. Other names get 421, so a public domain pointed at your LAN cannot reach the apps through a visitor's browser (DNS rebinding). If you open the stack through another name, such as your router's domain (`nas.fritz.box`) or a custom domain in local DNS, add it to the `lan_host` map, for example `~\.fritz\.box$ 1;`. Then reload nginx with `docker compose exec nginx-proxy nginx -s reload`. Setup and doctor warn when the `HOMARR_BASE_URL` host would be rejected.

## Start stack

For an existing installation, use the checkpoint and migration procedure in [`updating.md`](updating.md) before recreating containers. The command below is for initial startup.

```bash
docker compose up -d
```

If Docker is not on `PATH`, run your host's compose binary directly:
```bash
/path/to/docker-compose up -d
```

## Verify

```bash
./scripts/stack.sh doctor
./scripts/stack.sh security-check
curl -fsS "http://localhost:${NGINX_PORT:-8090}/health"
```

Both check scripts are read-only by default. If you want them to normalize `.env` line endings or tighten `.env` permissions when supported, rerun them with `--fix-env`.

Notes:
- qBittorrent is the only service intentionally routed through Gluetun/Mullvad.
- nginx is intended for LAN use. Keep `NGINX_PORT` behind your router.
- Seerr remains direct on its configured port and is not protected by nginx access rules.
- The stack uses container healthchecks so dependent services wait for healthier upstreams during startup.
- Healthchecks report status; they do not automatically restart unhealthy containers or prove download/import/playback works. Only configured `depends_on` relationships wait for startup health.
- Docker JSON logs are rotated with `LOG_MAX_SIZE` and `LOG_MAX_FILE` to reduce long-term NAS disk growth.
