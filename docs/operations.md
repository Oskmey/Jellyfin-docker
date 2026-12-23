# Operations

If Docker is not on `PATH`, replace `docker compose` below with your host's compose binary.

## Start and stop

Start all services using locally available images:
```bash
docker compose up -d --pull never
```
For a first installation, follow [`setup.md`](setup.md). For image changes, use the staged procedure in [`updating.md`](updating.md).

Stop all services:
```bash
docker compose down
```

Restart one service:
```bash
docker compose restart jellyfin
```

## Logs and status

Service status:
```bash
docker compose ps
```

Tail logs:
```bash
docker compose logs -f
```

Single service logs:
```bash
docker compose logs -f sonarr
```

Docker JSON logs are rotated by the stack defaults:
- `LOG_MAX_SIZE=10m`
- `LOG_MAX_FILE=3`

nginx access logs record the path without query strings or Referer headers. View them with `docker compose logs nginx-proxy`; Docker applies the rotation settings above.

nginx error logs can still contain full request URLs and headers during failures. Treat those logs as sensitive and redact tokens before sharing them.

## Health and preflight

Run environment checks:
```bash
./scripts/stack.sh doctor
./scripts/stack.sh security-check
```

If you need to repair `.env` formatting or permissions explicitly:
```bash
./scripts/stack.sh doctor --fix-env
./scripts/stack.sh security-check --fix-env
```

Proxy health endpoint:
```bash
curl -fsS "http://localhost:${NGINX_PORT:-8090}/health"
```

Check container health states after a restart or update:
```bash
docker compose ps
```

Look for `healthy` on services with healthchecks before treating the stack as ready.
The nginx `/health` endpoint checks proxy liveness, not upstream readiness. App checks do not prove authenticated integrations, imports, VPN traffic, or playback. An unhealthy state alone does not trigger `restart: unless-stopped`; that policy handles process exits. Startup dependencies apply only where Compose declares them. After recreating Gluetun, recreate its dependent qBittorrent container and verify tunnel listeners and download traffic.

Security model:
- qBittorrent is the only service routed through Gluetun/Mullvad.
- nginx is intended for LAN use. Router rules should keep `NGINX_PORT` non-public; Docker-published ports usually bypass the NAS host firewall. nginx also serves only private-network clients and local host names (see [`setup.md`](setup.md#lan-binding)).
- Seerr stays direct on its configured port.
- Gluetun binds its control API to `127.0.0.1:8000` inside the network namespace it shares with qBittorrent. Keep the port unpublished and mount `gluetun/control.toml` read-only. Its empty role list denies access. Without this file, [Gluetun v3.41.3 grants access to several routes](https://github.com/qdm12/gluetun/blob/v3.41.3/internal/server/middlewares/auth/settings.go#L67-L90).
- No service mounts the Docker socket.

## Memory on a small NAS

On a NAS with about 4 GB of RAM, the stack can exceed physical memory while downloading. Paging to the same HDD that holds media and databases then slows everything, including the VPN. Measure before changing anything:

```bash
docker stats --no-stream
free -m
vmstat 5      # watch the si/so swap columns during a download
docker compose logs gluetun | grep -i -E 'userspace|kernelspace|restarting'
```

If Gluetun reports the userspace WireGuard implementation, VPN throughput is CPU-bound on the NAS; freeing memory and CPU helps more than VPN settings.

Non-critical services have memory caps so their runtimes collect garbage sooner instead of growing into swap:

| Service | Variable | Default |
| --- | --- | --- |
| Prowlarr | `PROWLARR_MEM_LIMIT` | `768m` |
| Bazarr | `BAZARR_MEM_LIMIT` | `1g` |
| FlareSolverr | `FLARESOLVERR_MEM_LIMIT` | `1g` |

Set a variable in `.env` and recreate that service to change its cap. A container that keeps restarting with exit code 137 hit its cap; raise it. Jellyfin, qBittorrent, Sonarr, Radarr, and Seerr are deliberately uncapped. Also apply the qBittorrent and Jellyfin low-memory settings in [`first-run.md`](first-run.md).

If no Prowlarr indexer uses the FlareSolverr proxy tag, stopping FlareSolverr frees its headless browser.

## Backup basics

For a consistent raw backup, stop the configuration writers first. Before an upgrade, follow the image checkpoint and migration gates in [`updating.md`](updating.md):
```bash
docker compose stop
./scripts/stack.sh backup
```
Restart existing containers with `docker compose start` after a routine backup. Follow the update gate before recreating containers for a migration.

By default, archives are written to `${COMMON_PATH}/Backups` and include only app config folders:
- `Jellyfin/Config`
- `Jellyseerr/Config` (Seerr), excluding `Jellyseerr/Config/logs` because its live log symlinks would fail restore validation
- `Sonarr/Config`
- `Radarr/Config`
- `Prowlarr/Config`
- `Bazarr/Config`
- `Qbittorrent/Config`

New backups cover only the active configurations above. Service and configuration folders must be real directories. For example, a symlink from `Jellyfin` to another disk will stop the backup because restore cannot safely replace that layout. Before publishing a backup or pruning older copies, the helper checks that the archive contains only regular files and directories. Links and special files fail this check.

Restore still accepts `Homarr/AppData`, `Glances/glances.conf` and `Homepage/Config` in older archives. Check older archives with a dry run before relying on them. Restore rejects symlink entries, including any Seerr log links captured by earlier versions.

Keep `.env` and its secrets in a separate secure backup.

App archives can still contain saved credentials and API keys. Keep them outside Git, with restricted access, and copy important checkpoints off the NAS.

Media libraries and downloads are excluded. To write backups somewhere else:
```bash
./scripts/stack.sh backup --output-dir /path/to/backups
```

Validate an archive before restoring it. For populated directories, `--force` allows the overwrite check to pass. **Keep `--dry-run` for validation** so the command leaves all files untouched.

```bash
./scripts/stack.sh restore --dry-run --force \
  --archive /path/to/media-stack-configs-TIMESTAMP.SUFFIX.tar.gz
```

Stop the stack before a real restore. The restore command refuses to overwrite non-empty configuration folders unless you pass `--force`. Take a fresh backup before using that option.

Archived configuration targets are replaced, not merged: `--force` removes destination-only files inside those targets. Unarchived targets, sibling cache/media directories, and existing parent permissions are preserved. New backups include a unique suffix and publish only after archive creation succeeds.

Restore rejects symlinked service/configuration destinations and targets on a different filesystem from `COMMON_PATH`, so replacements can use same-filesystem renames. Use an application-native restore for separately mounted configuration paths. If replacement fails, the script restores displaced targets; if recovery itself fails, it reports the staging path and preserves the originals there for manual recovery.

Restore leaves `.env`, media libraries and downloads alone. A database migration rollback requires matching pre-upgrade images and data.

## Hardware acceleration checks

On Intel TerraMaster systems, Jellyfin expects `/dev/dri/renderD128` and a matching `JELLYFIN_RENDER_GID`.

Useful checks:
```bash
ls -l /dev/dri
getent group render
stat -c '%g' /dev/dri/renderD128
./scripts/stack.sh doctor
```

During a transcode, host tools such as `intel_gpu_top` can confirm whether the iGPU is active when available on your NAS.
Use the actual render device's numeric group if it differs from the named `render` group. `/dev/dri` access and a matching supplemental group are needed in addition to enabling QSV/VA-API in Jellyfin; an available encoder list alone does not prove a hardware transcode works.
