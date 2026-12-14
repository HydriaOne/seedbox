# rTorrent (latest upstream release, compiled from source) + ruTorrent
#
# Versions are pinned as build ARGs at the top; bump a line + its checksum to
# upgrade. See the ARG block below.
#
# Layout:
#   /downloads          -> bind your data volume here
#   /var/lib/rutorrent  -> user profiles, session state, uploaded .torrent files
#   /srv/rutorrent      -> ruTorrent web root
#
# All web access is gated by nginx basic auth with bcrypt-hashed passwords.
# The XMLRPC endpoint /RPC2 goes through ruTorrent's rpc2.php command filter,
# so the raw rTorrent command surface (execute.capture etc.) is never exposed.

# ---------------------------------------------------------------------------
# Versions — upgrade = bump one line (and its checksum, for tarball args).
#   RT_VERSION:        github.com/rakshasa/rtorrent release tag (no "v")
#   LT_SHA256:         sha256 of the matching libtorrent release tarball
#   RT_SHA256:         sha256 of the rtorrent release tarball
#   RUTORRENT_VERSION: github.com/Novik/ruTorrent tag (no "v"); its SHA256 below
#   NGINX_VERSION:     nginx.org Debian package version (latest stable)
#   PHP_SERIES:        packages.sury.org PHP series (latest stable major.minor)
# ---------------------------------------------------------------------------
ARG RT_VERSION=0.16.29
ARG RT_SHA256=d49dc8db0907d8856b9e27d0bfc2798d1a07d5df65e1e55c206174e0134462cd
ARG LT_SHA256=768beab0a37cf7a608bea4b5a73d07bc27e4f7e1429c566987680e5a8ca4bf43
ARG RUTORRENT_VERSION=5.3.28
ARG RUTORRENT_SHA256=94cdf527d6702ea361ad398a343a4c97240e3432836a50a94649699323cca7c9
ARG NGINX_VERSION=1.30.9-1~trixie
ARG PHP_SERIES=8.6
ARG DUMPTORRENT_SHA256=25c12cd8906e1d746f03b838ad421266160c5dac37670117b5deddd4236b02bb
ARG GEOIP_VERSION=2026.12.13
ARG GEOIP_SHA256=631ecaf0c82a82efd632fbd80b2893b5972dc96b8ddaae838750b28b693793a1

# ---------------------------------------------------------------------------
# Stage 1: compile libtorrent + rtorrent from the upstream release tarballs
# ---------------------------------------------------------------------------
FROM debian:trixie-slim AS builder

ARG RT_VERSION
ARG RT_SHA256
ARG LT_SHA256
ARG DUMPTORRENT_SHA256

ENV DEBIAN_FRONTEND=noninteractive

RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        autoconf \
        autoconf-archive \
        automake \
        build-essential \
        ca-certificates \
        curl \
        libcurl4-openssl-dev \
        libncurses-dev \
        libssl-dev \
        libtinyxml2-dev \
        libtool \
        pkg-config \
        zlib1g-dev \
    && apt-get clean \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /src

# libtorrent first: rtorrent's configure requires libtorrent >= 0.16.29 via
# pkg-config, so it must be installed before the second build.
RUN curl -fsSL -o lt.tar.gz \
        "https://github.com/rakshasa/libtorrent/archive/refs/tags/v${RT_VERSION}.tar.gz" \
    && echo "${LT_SHA256}  lt.tar.gz" | sha256sum -c - \
    && mkdir -p /src/libtorrent \
    && tar -xzf lt.tar.gz -C /src/libtorrent --strip-components=1 \
    && cd /src/libtorrent \
    && autoreconf -iv \
    && ./configure --prefix=/usr/local --disable-debug \
    && make -j"$(nproc)" \
    && make install \
    && ldconfig

# dumptorrent: the ruTorrent dump plugin needs it to render .torrent metadata;
# no Debian package exists, so compile the tiny C project from the pinned
# upstream commit.
RUN curl -fsSL -o dt.tar.gz \
        "https://github.com/tomcdj71/dumptorrent/archive/master.tar.gz" \
    && echo "${DUMPTORRENT_SHA256}  dt.tar.gz" | sha256sum -c - \
    && mkdir -p /src/dumptorrent \
    && tar -xzf dt.tar.gz -C /src/dumptorrent --strip-components=1 \
    && cd /src/dumptorrent \
    && gcc -O2 -o dumptorrent src/benc.c src/magnet.c src/scrapec.c src/sha1.c src/torrent.c src/main.c \
        -Iinclude \
    && strip --strip-unneeded dumptorrent

RUN curl -fsSL -o rt.tar.gz \
        "https://github.com/rakshasa/rtorrent/archive/refs/tags/v${RT_VERSION}.tar.gz" \
    && echo "${RT_SHA256}  rt.tar.gz" | sha256sum -c - \
    && mkdir -p /src/rtorrent \
    && tar -xzf rt.tar.gz -C /src/rtorrent --strip-components=1 \
    && cd /src/rtorrent \
    && autoreconf -iv \
    && PKG_CONFIG_PATH=/usr/local/lib/pkgconfig \
       ./configure --prefix=/usr/local --with-xmlrpc-tinyxml2 --disable-debug \
    && make -j"$(nproc)" \
    && make install \
    && strip --strip-unneeded /usr/local/bin/rtorrent \
        /usr/local/lib/libtorrent.so.57.1.0

# ---------------------------------------------------------------------------
# Stage 2: runtime
# ---------------------------------------------------------------------------
FROM debian:trixie-slim

ARG RUTORRENT_VERSION
ARG RUTORRENT_SHA256
ARG NGINX_VERSION
ARG PHP_SERIES
ARG GEOIP_VERSION
ARG GEOIP_SHA256

ENV DEBIAN_FRONTEND=noninteractive \
    LANG=C.UTF-8 \
    LC_ALL=C.UTF-8 \
    TZ=UTC

# nginx.org (pinned stable) + sury.org (pinned PHP series). nginx is pinned to
# an exact version; PHP to a series (8.6) so patch releases keep flowing.
# non-free is enabled on the Debian archive for the full `unrar` (RAR5) that
# ruTorrent's unpack plugin calls; unrar-free would be the main-only fallback.
RUN sed -i '/^Components: main$/s/main$/main non-free/' /etc/apt/sources.list.d/debian.sources \
    && apt-get update \
    && apt-get install -y --no-install-recommends ca-certificates curl gnupg \
    && install -d /usr/share/keyrings \
    && curl -fsSL https://nginx.org/keys/nginx_signing.key \
        | gpg --dearmor -o /usr/share/keyrings/nginx-archive-keyring.gpg \
    && printf '%s\n' \
        'deb [signed-by=/usr/share/keyrings/nginx-archive-keyring.gpg] http://nginx.org/packages/debian trixie nginx' \
        > /etc/apt/sources.list.d/nginx.list \
    && curl -fsSL https://packages.sury.org/php/apt.gpg \
        -o /usr/share/keyrings/sury-php.gpg \
    && printf '%s\n' \
        'deb [signed-by=/usr/share/keyrings/sury-php.gpg] https://packages.sury.org/php/ trixie main' \
        > /etc/apt/sources.list.d/sury-php.list \
    && apt-get update \
    && apt-get install -y --no-install-recommends \
        "nginx=${NGINX_VERSION}" \
        "php${PHP_SERIES}-cli" \
        "php${PHP_SERIES}-curl" \
        "php${PHP_SERIES}-fpm" \
        "php${PHP_SERIES}-mbstring" \
        "php${PHP_SERIES}-sqlite3" \
        "php${PHP_SERIES}-xml" \
        "php${PHP_SERIES}-zip" \
        apache2-utils \
        libcurl4t64 \
        libmediainfo0v5 \
        libncursesw6 \
        libsox-fmt-base \
        libsox3 \
        libssl3t64 \
        mediainfo \
        procps \
        python3-minimal \
        screen \
        sox \
        tzdata \
        unrar \
        unzip \
        wavpack \
    && apt-get clean \
    && rm -rf /var/lib/apt/lists/*

# Trim: docs/locales/logs, systemd stack (php-fpm runs directly), gnupg after
# keyring use, intl's libicu (ruTorrent degrades gracefully without intl),
# findutils (unused at runtime). dpkg --force-depends because apt would pull
# php-fpm back in via its systemd dependency.
RUN dpkg -r --force-depends systemd libsystemd-shared gnupg gnupg-l10n \
        dirmngr gpg-wks-client gpgv sqv pinentry-curses findutils 2>/dev/null \
    || true \
    && rm -rf /usr/share/doc /usr/share/man /usr/share/locale /var/log/* \
        /usr/share/nginx/html /usr/lib/systemd /lib/systemd /usr/bin/systemctl \
    && mkdir -p /var/log/nginx

# Record the PHP series for the entrypoint, which reads it at runtime.
RUN echo "${PHP_SERIES}" > /etc/php-series

# The compiled torrent stack: already stripped in the builder stage (release
# build shrinks ~61MB+45MB to ~2.4MB+1.8MB). Symlink libtorrent.so.N to
# libtorrent.so.N.M so the library is stored once, not twice.
COPY --from=builder /usr/local/bin/rtorrent /usr/local/bin/rtorrent
COPY --from=builder /usr/local/lib/libtorrent.so.57.1.0 /usr/local/lib/libtorrent.so.57.1.0
COPY --from=builder /src/dumptorrent/dumptorrent /usr/local/bin/dumptorrent
# ruTorrent's _cloudflare plugin looks for a bare `python` (python2-era
# naming); it runs python3 code, so symlink python -> python3.
RUN ln -s /usr/bin/python3 /usr/local/bin/python \
    && ln -s libtorrent.so.57.1.0 /usr/local/lib/libtorrent.so.57 \
    && ln -s libtorrent.so.57 /usr/local/lib/libtorrent.so \
    && ldconfig

# ruTorrent: pinned tag, sha256-verified tarball (no git in the runtime image).
# Pre-gzip static assets served by ruTorrent (httpUseGzip) and drop what the
# UI never needs at runtime.
RUN curl -fsSL -o /tmp/rutorrent.tar.gz \
        "https://github.com/Novik/ruTorrent/archive/refs/tags/v${RUTORRENT_VERSION}.tar.gz" \
    && echo "${RUTORRENT_SHA256}  /tmp/rutorrent.tar.gz" | sha256sum -c - \
    && mkdir -p /srv/rutorrent \
    && tar -xzf /tmp/rutorrent.tar.gz -C /srv/rutorrent --strip-components=1 \
    && rm -f /tmp/rutorrent.tar.gz /srv/rutorrent/conf/config.php \
    && rm -rf /srv/rutorrent/.github /srv/rutorrent/tests \
    && rm -f /srv/rutorrent/php/test.sh /srv/rutorrent/php/methods-pre-0.9.0.php \
    && rm -rf /srv/rutorrent/plugins/rutracker_check \
    && printf '\n[rutracker_check]\nenabled = no\n' >> /srv/rutorrent/conf/plugins.ini \
    && rm -rf /srv/rutorrent/.github /srv/rutorrent/eslint.config.mjs \
        /srv/rutorrent/phpstan.neon /srv/rutorrent/htaccess-example \
        /srv/rutorrent/nginx-example.conf /srv/rutorrent/README.md \
    && mkdir -p /srv/rutorrent/share/users \
    && printf '\n[screenshots]\nenabled = no\n' >> /srv/rutorrent/conf/plugins.ini

# GeoIP: the geoip plugin ships its reader (geoip2.phar) but no database.
# Pin the city database so peer flags/geo columns work out of the box.
RUN mkdir -p /usr/share/GeoIP \
    && curl -fsSL -o /usr/share/GeoIP/GeoLite2-City.mmdb \
        "https://github.com/P3TERX/GeoLite.mmdb/releases/download/${GEOIP_VERSION}/GeoLite2-City.mmdb" \
    && echo "${GEOIP_SHA256}  /usr/share/GeoIP/GeoLite2-City.mmdb" | sha256sum -c -

COPY rootfs/ /

RUN mkdir -p /downloads /var/lib/rutorrent \
    && chown -R www-data:www-data /var/lib/rutorrent \
    && chmod +x /entrypoint.sh

EXPOSE 80 49160-49161

STOPSIGNAL SIGTERM

ENTRYPOINT ["/entrypoint.sh"]
