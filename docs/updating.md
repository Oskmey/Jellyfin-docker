# Updating

Services use literal `:latest` image tags, except Gluetun, which uses `:v3` to follow its newest stable release instead of development builds. Pulls are manual, staged per service, and gated by release notes and runtime checks. Inspect the image actually pulled before deploying it: a floating tag can change after this document is written.

## Retire the dashboard

Use this procedure for a deployment that still runs Homarr and Glances. Keep image upgrades separate.

1. In the previous checkout, record the [image checkpoint](#create-a-complete-checkpoint) and which services are running. Save the original Compose and nginx files, `.env` with all old keys, and the old Gluetun auth file outside Git with restricted access. Keep the previous checkout and images available for rollback.
2. Run `docker compose stop` before copying any application data. Take a private snapshot of the stopped configuration directories, including retired services. If using the old backup command, verify the archive with `./scripts/stack.sh restore --dry-run --force --archive /path/to/archive.tar.gz`. Keep `--dry-run` to prevent changes to existing configs. If Seerr log symlinks prevent validation, keep a separate verified filesystem snapshot before continuing.
3. Still in the previous checkout, remove only the stopped dashboard containers with `docker compose rm homarr glances`. Leave their data, media, downloads and other containers in place.
4. Switch to the revised files in the same project directory. Keep the same Compose project name, storage paths, WireGuard settings and Seerr port. Remove obsolete dashboard and telemetry settings from the working `.env`. Confirm that local image tags match the recorded IDs before recreating anything.

```bash
./scripts/stack.sh doctor
docker compose up -d --force-recreate --pull never gluetun qbittorrent
docker compose up -d --no-deps --force-recreate --pull never nginx-proxy jellyseerr
```

Recreating Seerr applies its lighter `wget` health check. Restart only the other services that were running with `docker compose start <service> ...`. Run the [functional checks](#deploy-one-stage) below. From the LAN, verify `/health` returns 200, `/` and `/homepage` return 404, and existing app bookmarks and the direct Seerr port work.

## Release snapshot: 2026-10-08

| Service | Verified release/build behind the selected image |
| --- | --- |
| Jellyfin | [12.2](https://github.com/jellyfin/jellyfin/releases/tag/v12.2) |
| Seerr (`jellyseerr`) | [v3.5.0](https://github.com/seerr-team/seerr/releases/tag/v3.5.0) |
| Sonarr | 4.0.20.3014-ls326 |
| Radarr | 6.4.4.10685-ls319 |
| Prowlarr | 2.6.5.5623-ls163 |
| Bazarr | v1.6.2-ls367 |
| qBittorrent | 5.2.4 / libtorrent 2.0.15, ls479 |
| FlareSolverr | v3.5.2 |
| Gluetun | `v3` stable release tag (previously a `latest` master build) |
| nginx | 1.31.6 mainline, October 6 rebuild |

Gluetun `latest` is a master build, so the stack uses its stable `v3` tag for the VPN path. nginx `latest` is mainline, not its stable branch; that remains deliberate under the tag policy. The snapshot records researched versions, not a promise of what a later pull will contain.

## Before the first migration

Review the release notes for the running and target versions. Update one service or one tightly coupled pair at a time; avoid a bulk `docker compose pull` followed by a bulk recreation.

Jellyfin 12 requires a supported starting point of 10.10.7 or 10.11.x; older installations need the documented bridge upgrade first. Resolve usernames differing only by letter case before migration. Remove incompatible plugins, preserve their configuration where needed, and reinstall compatible releases afterward. For Intro Skipper, the verified stable 12.x release is [12.0.4.0](https://github.com/intro-skipper/intro-skipper/releases/tag/12.0/v12.0.4.0); check compatibility again at deployment. Run a full library scan after migration, then test login, library results, subtitles, direct playback, and hardware transcoding. See the [Jellyfin 12 migration notes](https://jellyfin.org/posts/jellyfin-release-12.0/).

For Seerr, confirm that existing `Jellyseerr/Config` files are writable by the configured `PUID:PGID`. The previous official image defaults to UID 1000; setup does not automatically change existing ownership. Keep the existing service name and config directory.

Other compatibility checks before their respective stages:

- [Radarr 6](https://github.com/Radarr/Radarr/releases/tag/v6.0.0.10217) and [Prowlarr 2](https://github.com/Prowlarr/Prowlarr/releases/tag/v2.0.0.5094) remove Basic authentication and 32-bit Linux support. Check the Forms migration, custom Radarr folder formats, and Prowlarr Usenet redirects. Test both browser-facing hosts and internal service URLs instead of disabling host validation.
- [qBittorrent 5.2](https://github.com/qbittorrent/qBittorrent/releases/tag/release-5.2.0) changes session cookies and empty API responses. Test Sonarr/Radarr authentication, queue handling, and imports; LSIO's newer packaging must also work on the NAS.
- [Seerr 3.5](https://github.com/seerr-team/seerr/releases/tag/v3.5.0) moves library sync and toggles to POST/PUT endpoints. Update direct API consumers if present; the web UI uses the new contract.
- [Bazarr 1.6.2](https://github.com/morpheus65535/bazarr/releases/tag/v1.6.2) changes post-processing argument handling. Check commands containing spaces, quotes, or placeholders. Validate FlareSolverr against the indexers that actually use it.

## Create a complete checkpoint

Before each stage, record every service's running image reference, immutable image ID, and available repository digests in a private checkpoint file. Use targeted inspection fields so container environment secrets are not dumped:

```bash
docker compose ps -q | xargs -r docker inspect \
  --format '{{.Name}} {{.Config.Image}} {{.Image}}'
docker compose images -q | sort -u | xargs -r docker image inspect \
  --format '{{.Id}} {{json .RepoDigests}}'
```

Save the output outside Git alongside a copy of the corresponding Compose definition. Keep the old images available until validation completes. Back up `.env` separately with restricted access. Stop all configuration writers before taking the backup.

```bash
docker compose stop
./scripts/stack.sh backup
```

Do not use a live raw SQLite copy as the migration checkpoint. The archive excludes media and downloads. See [`operations.md`](operations.md) for archive contents.

## Deploy one stage

Pull only the selected service, review its actual image metadata/release compatibility, then recreate it:

```bash
docker compose pull <service>
docker compose up -d --no-deps --pull never <service>
docker compose ps
```

Use `--pull never` during recreation so it uses the image just reviewed; a floating tag must not be fetched again between review and startup. Start unchanged existing containers with `docker compose start` so integrations can be tested without recreating them from changed Compose settings. For Gluetun, treat qBittorrent as a coupled stage:

```bash
docker compose pull gluetun qbittorrent
# Review the pulled images before starting either container.
docker compose up -d --force-recreate --pull never gluetun qbittorrent
```

Retain `VPN_INTERFACE=tun0`, then check tunnel listeners, egress, and metadata/download traffic. A healthy qBittorrent WebUI alone does not prove its torrent traffic works.

Run the applicable gates before another pull:

- `./scripts/stack.sh doctor` and `./scripts/stack.sh security-check`; both are read-only unless `--fix-env` is requested.
- Browser login and authenticated internal integrations for the upgraded app.
- Sonarr/Radarr download-client tests, import paths, and hardlinks on an existing imported file; retain the shared `/data` mount.
- Jellyfin wizard/login at `/jellyfin/web/index.html`, empty app Base URL, playback, subtitle and GPU checks. nginx continues stripping the prefix.
- Gluetun’s control API remains bound to loopback in the shared VPN namespace. Confirm the read-only `gluetun/control.toml` mount is present and unauthenticated status requests receive 401 or 403.

Healthchecks report liveness/readiness and startup dependencies gate only declared relationships. They do not restart an unhealthy process or replace these functional checks.

## Rollback after a migration

Stop configuration writers, preserve the failed state for diagnosis and [validate the pre-stage archive](operations.md#backup-basics) with `--dry-run --force`. Review the restore paths before removing `--dry-run`. A real restore with `--force` replaces existing configurations. Restore the checkpoint with matching pre-stage images for every affected app. Never run older images against migrated data.

Restore the matching checkout, private `.env` and any configuration files required by that version. Recreate services, run the same gates, and retain the checkpoint until recovery is verified. A mutable `latest` tag is not a rollback identity.
