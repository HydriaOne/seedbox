# seedbox — rTorrent (latest upstream) + ruTorrent

Public-facing rTorrent, compiled from the **latest upstream release** at build
time, served by ruTorrent through nginx with bcrypt basic auth.

| Component | Version | Source |
|---|---|---|
| rTorrent | 0.16.29 | compiled from `github.com/rakshasa/rtorrent` release tarball (sha256 pinned) |
| libTorrent | 0.16.29 | compiled from `github.com/rakshasa/libtorrent` release tarball (sha256 pinned) |
| nginx | 1.30.9 | `nginx.org` Debian trixie packages (pinned exact) |
| PHP | 8.6.x | `packages.sury.org` series pinned, patch updates flow |
| ruTorrent | 5.3.28 | pinned tag, sha256-verified tarball |

## Upgrading any component

Every version lives in one `ARG` block at the top of the `Dockerfile`:

| ARG | What |
|---|---|
| `RT_VERSION` | rTorrent/libtorrent release tag, without `v` |
| `RT_SHA256` / `LT_SHA256` | sha256 of the matching GitHub release tarballs |
| `RUTORRENT_VERSION` / `RUTORRENT_SHA256` | ruTorrent tag + tarball sha256 |
| `NGINX_VERSION` | exact nginx.org Debian package (e.g. `1.30.9-1~trixie`) |
| `PHP_SERIES` | sury PHP series (`8.6`); patch releases flow automatically |

To upgrade rTorrent:

```bash
RT=0.16.30  # example next release
curl -fsSL "https://github.com/rakshasa/rtorrent/archive/refs/tags/v${RT}.tar.gz" -o rt.tgz
curl -fsSL "https://github.com/rakshasa/libtorrent/archive/refs/tags/v${RT}.tar.gz" -o lt.tgz
sha256sum rt.tgz lt.tgz   # -> RT_SHA256 / LT_SHA256
docker build --build-arg RT_VERSION=${RT} --build-arg RT_SHA256=... --build-arg LT_SHA256=... .
```

Or edit the defaults at the top of the `Dockerfile` and rebuild. Overriding
via `--build-arg` works for every ARG without touching the file.

## Image size

Multi-stage build: the compiler toolchain lives only in stage 1; the runtime
image gets stripped binaries (~61 MB + 45 MB → ~2.4 MB + 1.8 MB), a symlinked
libtorrent (one file, not two copies), and a debloated runtime (systemd,
gnupg, findutils, libicu/intl, docs, locales removed). Final image:
**~435 MB uncompressed / ~108 MB compressed** — includes the plugin binaries
(mediainfo, sox, unrar/unzip, dumptorrent, procps, python3) and the pinned
GeoLite2-City database (~50 MB). Screenshots/ffmpeg stays out (~410 MB of
codec/GPU libs).

## Build

```bash
docker build -t hydria/seedbox:latest .
docker push hydria/seedbox:latest
```

## Run

```bash
docker run -dt --name seedbox --restart=always \
  --expose=80 \
  -e AUTH_USER=admin -e AUTH_PASS='strong-password-here' \
  -p 49160:49160 -p 49161:49161 \
  -v /home/rtorrent:/downloads \
  hydria/seedbox:latest
```

For public exposure, put an HTTPS reverse proxy in front (e.g.
nginx-proxy + acme-companion): set `VIRTUAL_HOST`, `LETSENCRYPT_HOST` and
`LETSENCRYPT_EMAIL` on the container for your own domain.

On SELinux hosts (Fedora/RHEL) add `:z` to the bind mount
(`-v /home/rtorrent:/downloads:z`), or the container cannot write to it.

## Environment

| Variable | Default | Purpose |
|---|---|---|
| `AUTH_USER` | — | **Required.** Basic-auth username |
| `AUTH_PASS` | — | **Required.** Basic-auth password |
| `AUTH_BCRYPT_COST` | `10` | bcrypt cost (4–17) for the generated auth file |
| `DATA_DIR` | `/downloads` | Download directory (the volume you bind) |
| `PROFILE_DIR` | `/var/lib/rutorrent` | Profiles, session state, uploaded `.torrent` files |
| `RT_SCGI_PORT` | `5000` | rTorrent SCGI endpoint (localhost only) |
| `RT_TOP_DIR` | `$DATA_DIR` | ruTorrent `topDirectory`; keep it under `$DATA_DIR` |
| `RT_WATCH_DIR` | `$DATA_DIR/watch` | Drop `.torrent` files here to auto-load |
| `TZ` | `UTC` | Timezone |

## Authentication (best available for this stack)

- **bcrypt, cost 10** (`htpasswd -B`), not apr1/MD5 crypt. Each verification
  costs ~50–200 ms of CPU, capping online guessing regardless of rate limits.
  Cost 12 is ~4× slower and, since nginx re-verifies every request, starves
  the UI's polling on a slow VPS (measured 0.7 s/request on 4-vCPU hardware);
  set `AUTH_BCRYPT_COST=12` to trade latency for hashing strength.
- **Per-IP rate and connection limits** (30 req/s, burst 80, 64 concurrent
  connections per IP, `429` on excess) so a burst from one source cannot
  saturate workers.
- Traffic is expected to reach the container over TLS from a reverse proxy;
  the container always requires basic auth, but terminate TLS in front for
  any public deployment.
- The auth file is generated at every start (`/etc/nginx/auth`, `0640
  root:www-data`) and never baked into an image layer.

## Security model

- `/RPC2` never talks to rTorrent's SCGI socket directly. It is proxied
  through ruTorrent's `rpc2.php` with `RUTORRENT_XMLRPC_ENDPOINT=on`, which
  filters the method surface (no `execute.capture`, no arbitrary local paths).
  Direct requests to `/rpc2.php` return 404, so there is exactly one door.
- `share/`, `conf/`, `tests/` are denied at nginx level (ruTorrent's own
  guidance): profile data and tracker credentials are never served.
- SCGI listens on `127.0.0.1` only.
- `conf/config.php` is regenerated from env at every start.
- rTorrent's session lock is cleared on boot, so a hard kill (`docker stop -t
  0`, host crash) cannot leave the container restart-looping on a stale lock.
  SIGTERM is forwarded to rtorrent (`screen -X quit`) for a clean shutdown.
- php-fpm: `display_errors=Off`, `expose_php=Off`; socket `0660
  www-data:www-data` — nginx workers (user `nobody`) cannot reach it, only
  php-fpm itself mediates.
- Auth file `0640 root:www-data`; nginx config regenerated from env on every
  start; PHP warning noise (`$do_diagnostic`) stays out of logs.
- CSRF: ruTorrent's `enableCSRFCheck` rejects non-GET requests whose
  Origin/Referer does not match the served host; `/RPC2` additionally
  rejects any request carrying an Origin header (scripted clients pass).
- Watchdog: rtorrent's health check runs against `/proc` comm names
  (`rtorrent`, `rtorrent-main`) with a 15 s settle delay, so a healthy
  engine is never restarted against itself.

## Recommended run args (host-side hardening)

The container itself cannot drop what Docker grants it; add these to
`docker run`:

```bash
docker run -dt --name seedbox --restart=always \
  --security-opt no-new-privileges \
  --cap-drop ALL --cap-add SETGID --cap-add SETUID \
  --read-only \
  --tmpfs /tmp:uid=www-data,size=128m \
  --tmpfs /run:uid=www-data,size=32m \
  --tmpfs /var/lib/rutorrent/settings/tmp:uid=www-data,size=256m \
  -v seedbox-profile:/var/lib/rutorrent \
  ... (as below)
```

- `--cap-drop ALL` + `SETGID/SETUID`: the entrypoint only needs those two to
  drop from root; rtorrent/php-fpm/nginx run unprivileged from there. You
  lose `CHOWN`, so on a fresh `seedbox-profile` volume run once without
  `--cap-drop` (or leave the two caps and skip `--read-only` for the first
  boot) so the entrypoint can set ownership.
- `--read-only`: image tree is immutable at runtime; all writes go to the
  volumes/tmpfs. `/var/lib/rutorrent/settings/tmp` must be a real path
  (ruTorrent's temp dir), so mount it as tmpfs.
- `--security-opt no-new-privileges`: prevents setuid escalation anywhere
  in the container.

## Bundled plugins

ruTorrent ships all upstream plugins; these are the ones that need external
programs — all included in the image so every plugin works out of the box:

| Plugin | Needs | Included |
|---|---|---|
| `_task`, `create`, `dump` | `pgrep` (procps) | ✅ |
| `mediainfo`, `spectrogram` | `mediainfo` / `sox` | ✅ |
| `dump` | `dumptorrent` (compiled from upstream `tomcdj71/dumptorrent`) | ✅ |
| `unpack` | `unzip`, `unrar` (Debian non-free, RAR5) | ✅ manual only — auto-unpack stays off until enabled per-label in the Unpack settings dialog |
| `geoip` | MaxMind `GeoLite2-City.mmdb` (pinned, sha256-verified) | ✅ `/usr/share/GeoIP/GeoLite2-City.mmdb` |
| `_cloudflare` | `python3` (`python` symlinked) | ✅ (needs `pip install cloudscraper` to actually scrape) |
| `screenshots` | `ffmpeg` | ❌ disabled in `conf/plugins.ini` (`enabled = no`) and ffmpeg is not installed (~410 MB of codec/GPU libs); no warning at load |

All other plugins (ratio, scheduler, rss, autotools, tracklabels, …) have no
external-program requirements and work out of the box.

GeoIP data is MaxMind GeoLite2 (CC BY-SA 4.0), pinned from the
`P3TERX/GeoLite.mmdb` mirror (`GEOIP_VERSION` / `GEOIP_SHA256` build args).

Disabled-by-default plugins that need accounts (`_cloudflare`, `telegram`,
`xmpp`, `loginmgr`) stay off until configured in the UI. `_noty2` is the
notification hub used by `unpack`, `scheduler`, `rss` and others.

`_task` runs plugin helper scripts from `$PROFILE_DIR/settings/tasks` as the
rtorrent user through the engine's `execute.nothrow`. The profile directory is
group `torrent`, mode `2775` (setgid), and `$profileMask` is `0775`, so
directories and scripts php-fpm creates there stay executable by the engine —
without adding rtorrent to the `www-data` group.

## rTorrent layout

- `/downloads` — data volume
- `/var/lib/rutorrent/session` — resume data (bind-mount `PROFILE_DIR` if you
  want it to survive image upgrades)
- `/downloads/watch` — every 10 s the engine loads any `.torrent` file there
  that is new or changed (file-status cache; a half-copied file is retried
  once its mtime changes). Every newly added torrent — watch folder, UI
  upload, or RPC load — is started automatically after its first hash check;
  session restores keep their saved start/stop state.
- TCP listen range `49160-49161`; DHT rides on UDP `49161`
  (`dht.override_port`), so the published ports cover peers and DHT

## Verified (in the built image)

| Check | Result |
|---|---|
| `nginx -v` / `php8.6 -v` / `rtorrent -h` | 1.30.9 / 8.6.0 / 0.16.29 |
| `GET /` without auth / with auth | 401 / 200 |
| Auth hash format | `$2y$10$…` (bcrypt, `AUTH_BCRYPT_COST` to change) |
| 300 parallel unauthenticated requests | 81×401, 219×429 |
| `POST /RPC2` with auth → `system.client_version` | `0.16.29` |
| `execute.capture` through `/RPC2` | rejected by rpc2.php filter |
| `/rpc2.php` direct, `/share/`, `/conf/`, `/tests/`, `/.htaccess` | 404 / 403×4 |
| Torrent upload via `php/addtorrent.php` | Success; appears in `download_list`, started |
| `.torrent` dropped into `/downloads/watch` | auto-loaded within 10 s, started |
| UI add-torrent dialog (file upload) | torrent appears and starts |
| `docker restart` | torrents, resume data and auth survive |
| TCP 49160 from host, DHT UDP 49161 in container | listening |
| `php env_check.php` (ruTorrent's own) | all required checks pass, 11 handlers registered |
| UI plugin tasks (`mediainfo`, `dump`) | task runs as rtorrent; metadata and torrent dump returned (status 0) |
| `getplugins.php` external checks | 0 errors; `unpack`/`geoip` loaded; `screenshots` disabled in `plugins.ini` |
| `/usr/bin/unrar`, `/usr/bin/unzip`, `/usr/share/GeoIP/GeoLite2-City.mmdb` | present; `geoip` reports `retrieveCountry=true` |
