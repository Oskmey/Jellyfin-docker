# Troubleshooting

If Docker is not on `PATH`, replace `docker compose` below with your host's compose binary.

## docker compose config fails with missing variable

Cause:
- required env values are not set in `.env`

Fix:
```bash
./scripts/stack.sh setup
./scripts/stack.sh doctor
```

## Services start but route returns 502

Cause:
- upstream service is not healthy or still starting

Fix:
```bash
docker compose ps
docker compose logs -f <service>
```

Notes:
- Immediately after startup, wait for healthchecks to settle before assuming a persistent proxy issue.
- `docker compose ps` should show `healthy` for the affected upstream. nginx starts independently and returns a generic 503 while an upstream is unavailable; its own `/health` does not test upstream readiness.

## Homarr loads but a widget is unavailable

Cause:
- the application integration URL or API key is wrong
- the upstream is still starting
- the Glances or Gluetun integration is using a browser URL instead of its internal Docker URL

Fix:
```bash
docker compose ps
docker compose logs --tail 100 homarr glances gluetun
```

Compare the integration URL with [`homarr.md`](homarr.md). Do not publish an internal telemetry port to work around an integration error.

If a public widget reveals an internal URL, username, request detail, download name, VPN address, filesystem, or raw error, remove it from **Home Cinema** immediately and keep it only on the private board after verifying its fields.

## qBittorrent cannot connect or has no VPN tunnel

Cause:
- invalid WireGuard values
- VPN endpoint blocked

Fix:
- verify the Mullvad client private key and IPv4 address in `.env`; the provider's server catalogue supplies the endpoint and public key
- keep the configured VPN interface `tun0` aligned with qBittorrent's binding
- run the security verification script:
```bash
./scripts/stack.sh security-check
```
- if the script warns about `.env` formatting or permissions and you want it repaired automatically:
```bash
./scripts/stack.sh security-check --fix-env
```
- check Gluetun logs:
```bash
docker compose logs -f gluetun
```

## qBittorrent is stuck at Downloading metadata

First determine the scope:
- if only one magnet is affected, its swarm or tracker list may be unavailable
- if every magnet is affected, check the VPN listener and DHT before changing trackers or download paths

Run the read-only runtime checks:
```bash
./scripts/stack.sh security-check
```

If the script reports that qBittorrent is not listening on `tun0`, or that DHT remains at zero nodes:

1. Back up the application configs:
   ```bash
   ./scripts/stack.sh backup
   ```
2. In qBittorrent, open Settings -> Advanced.
3. Set **Network Interface** to `tun0`.
4. Set **Optional IP address to bind to** to `All IPv4 addresses`.
5. Keep DHT and PeX enabled, then apply the settings.
6. Restart only qBittorrent:
   ```bash
   docker compose restart qbittorrent
   ```
7. Run `./scripts/stack.sh security-check` again. It should report TCP and UDP listeners on the current `tun0` address and a nonzero DHT node count.

Gluetun can rebuild its VPN connection after a failed healthcheck while the qBittorrent container keeps running. If qBittorrent does not rebind to the recreated tunnel, its WebUI can remain healthy even though magnet discovery is broken. Tracker messages such as `Operation not permitted` and timeouts can be consequences of the unavailable VPN path.

Use the current magnet from the [official Arch Linux download page](https://archlinux.org/download/) as a legal, well-seeded control. Let it retrieve metadata, then pause and remove it before downloading the ISO.

- if the Arch magnet retrieves metadata, the original magnet has a dead or unavailable swarm; do not reset qBittorrent
- if the Arch magnet also fails while the script confirms a valid `tun0` listener and DHT remains at zero, collect qBittorrent and Gluetun logs before changing images or deleting configuration

References:

- [qBittorrent VPN binding guidance](https://github.com/qbittorrent/qBittorrent/wiki/How-to-bind-your-vpn-to-prevent-ip-leaks)
- [qBittorrent IPv4-only VPN binding issue](https://github.com/qbittorrent/qBittorrent/issues/24854)
- [Gluetun healthcheck and internal VPN recovery](https://github.com/qdm12/gluetun-wiki/blob/main/faq/healthcheck.md)

## qBittorrent WebUI login is unknown

Cause:
- recent qBittorrent versions generate a temporary first-run password
- an existing config has a changed or forgotten WebUI password

Fix:
- check qBittorrent logs for the temporary password on first start:
```bash
docker compose logs qbittorrent
```
- after login, change the WebUI password immediately
- keep the WebUI reachable only through the LAN nginx route

## Permission denied on media paths

Cause:
- `PUID`/`PGID` mismatch with host filesystem ownership

Fix:
- set `PUID` and `PGID` in `.env` to your Linux user/group IDs
- ensure `COMMON_PATH` is writable by that user

## Jellyfin hardware acceleration is unavailable

Cause:
- TerraMaster is not exposing the Intel render device
- `JELLYFIN_RENDER_GID` does not match the host render group
- Jellyfin playback settings are not using QSV or VA-API

Fix:
```bash
ls -l /dev/dri
getent group render
stat -c '%g' /dev/dri/renderD128
./scripts/stack.sh doctor
```

Set `JELLYFIN_RENDER_GID` in `.env` to the numeric group shown for `/dev/dri/renderD128`, especially if the named render group differs, then recreate Jellyfin:
```bash
docker compose up -d jellyfin
```

Avoid kernel or driver changes as a first step on TOS 6/7. Confirm the device, group, and Jellyfin settings first.

For poor 4K playback, confirm hardware acceleration is enabled inside Jellyfin itself:
- Jellyfin Dashboard -> Playback -> Transcoding -> Hardware acceleration: `Intel Quick Sync`
- QSV/VA-API device: `/dev/dri/renderD128`
- enable hardware decoding for common 4K codecs such as HEVC and VP9
- enable hardware tone mapping when HDR content must play on SDR clients

If transcoding starts, verify it is using the iGPU:
```bash
docker compose logs --tail 80 jellyfin
docker compose exec jellyfin sh -lc 'ls -l /dev/dri && /usr/lib/jellyfin-ffmpeg/ffmpeg -hide_banner -hwaccels'
```

## Jellyfin posters or metadata images fail

Cause:
- Jellyfin metadata files are not owned by the same `PUID`/`PGID` used by the container

Fix:
```bash
set -a
. ./.env
set +a
chown -R "${PUID}:${PGID}" "${COMMON_PATH}/Jellyfin/Config/metadata"
docker compose restart jellyfin
```

## Jellyfin does not see media

Cause:
- wrong library paths
- files landed in unexpected directories

Fix:
- Jellyfin library paths must be `/data/tvshows` and `/data/movies`
- verify download and import paths in Sonarr/Radarr
- trigger a manual library scan in Jellyfin

## Jellyfin subpath or first-run wizard fails

With this repository's stripping proxy, Jellyfin's Networking Base URL must be empty. Open `/jellyfin/web/index.html` for the wizard; internal integrations use `http://jellyfin:8096`. A stored `/jellyfin` Base URL requires coordinated proxy, healthcheck, and integration changes. Do not change only one side during troubleshooting.

## Seerr cannot write its configuration

Seerr runs as the configured `PUID:PGID`. Check the existing `Jellyseerr/Config` directory and files against that identity before upgrading; old official images defaulted to UID 1000. Setup reuses existing folders and does not automatically migrate ownership. Back up while stopped before any targeted permission repair.

## nginx config issues

Check syntax:
```bash
docker compose exec nginx-proxy nginx -t
```

Check health endpoint:
```bash
curl -fsS "http://localhost:${NGINX_PORT:-8090}/health"
```

Verify proxy routes locally:
```bash
./scripts/stack.sh security-check
```

nginx refuses some requests on purpose:
- `403 Forbidden`: the client address is not private or loopback. Connect from the LAN, not through a public port-forward or a VPN outside the allowed ranges.
- `421 Misdirected Request`: the host name in the URL is not local. Use the NAS IP or a `.local`/`.lan` name, or add the name to the `lan_host` map in `nginx/conf.d/default.conf` (see [`setup.md`](setup.md#lan-binding)). Then run `docker compose exec nginx-proxy nginx -s reload`.
