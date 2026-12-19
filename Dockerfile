# The PHP line to build: one of the stages below. BuildKit builds only that stage.
# An unknown value does not silently fall back: the version floor further down
# refuses any line it has no floor for, and asserts the PHP it finds is that line.
ARG PHP_LINE=8.5

# The PHP lines this image is published for, one stage each, each pinned by the
# digest of the official image's multi-arch index. The stage NAME is the line:
# CI's matrix, the image tags and the version floor below are all keyed to it,
# never to the tag, so a base-image update can only ever move a line's digest.
# Dependabot proposes those digest bumps (.github/dependabot.yml ignores minor and
# major tag jumps), and .github/scripts/php-lines.sh fails the build if a stage's
# tag and name ever disagree.
#
# -trixie is spelled out rather than left to the bare `8.5-fpm` alias, so a Debian
# major upgrade arrives as a deliberate edit, not inside a routine digest bump.
FROM php:8.5-fpm-trixie@sha256:d516594f6b3345b2f3e41c3fe93e3c213e9bcc4fd07cac1578bd0531a4599537 AS php-8.5
FROM php:8.4-fpm-trixie@sha256:4033c90ce924bf879348d7695899590c011c71a437996da30508816f1cfa561c AS php-8.4
FROM php:8.3-fpm-trixie@sha256:7c9308eb0705a2b8ccabe4a58c9453ad335750dc0c3eb4fa508273cb5f95ead0 AS php-8.3

FROM php-${PHP_LINE}
ARG PHP_LINE

# PHP_VERSION is this image's contract with its consumers and its own config:
# major.minor (`8.5`). The official base sets it to the full patch version; that
# value is still in `php -v` and in CI's release record.
ENV DEBIAN_FRONTEND=noninteractive \
    PHP_VERSION=${PHP_LINE}

# The official image stops containers with SIGQUIT, which is right for a bare
# php-fpm at PID 1 and wrong for this one. PID 1 here is supervisord (which treats
# any of TERM/QUIT/INT as shutdown) or a passed command such as `php artisan
# horizon`, and Horizon traps TERM to drain but has no QUIT handler: under SIGQUIT
# it would keep taking jobs until the runtime's SIGKILL. Every child image inherits
# this line.
STOPSIGNAL SIGTERM

# The default /bin/sh is dash, which has no `pipefail`.
SHELL ["/bin/bash", "-o", "pipefail", "-c"]

# --- PHP extensions -------------------------------------------------------------
# The extension set, identical on every line: what the image has always shipped,
# plus bz2 (8.4 and 8.3 had it). Bundled extensions build from the PHP source inside
# the base image, so the base digest covers them. redis, igbinary and imagick come
# from PECL as exact-version tarballs checked against the sha256 written here — the
# integrity guarantee the PPA's signed packages used to give. Like the version floor,
# the checksums are plain shell variables and not ARGs, so `--build-arg` cannot
# redefine what they are checked against. redis is built with the igbinary
# serializer and lzf/zstd/lz4 compression, as before. igbinary 3.2.17RC1 is the
# first release that builds against PHP 8.5 (PECL publishes it as stable); move to
# 3.2.17 when it is released.
#
# Build tools and -dev headers are removed again in the same layer (upstream's
# savedAptMark pattern): the runtime keeps exactly the shared libraries the built
# extensions link, and no compiler. verify-image.sh asserts both.
RUN set -eux; \
    REDIS_VERSION=6.3.0;    REDIS_SHA256=0d5141f634bd1db6c1ddcda053d25ecf2c4fc1c395430d534fd3f8d51dd7f0b5; \
    IGBINARY_VERSION=3.2.17RC1; IGBINARY_SHA256=91da821443db125282a6aea039f24588dd28ff5d71e8187f6ecc41165bceafbc; \
    IMAGICK_VERSION=3.8.1;  IMAGICK_SHA256=3a3587c0a524c17d0dad9673a160b90cd776e836838474e173b549ed864352ee; \
    \
    savedAptMark="$(apt-mark showmanual)"; \
    apt-get update; \
    apt-get install -y --no-install-recommends \
        $PHPIZE_DEPS \
        libbz2-dev libfreetype-dev libjpeg62-turbo-dev libpng-dev libwebp-dev libavif-dev libxpm-dev \
        libgmp-dev libicu-dev libpq-dev libxslt1-dev libzip-dev libffi-dev \
        libmagickwand-dev libzstd-dev liblz4-dev \
    ; \
    docker-php-ext-configure gd --with-freetype --with-jpeg --with-webp --with-avif --with-xpm; \
    docker-php-ext-install -j"$(nproc)" \
        bcmath bz2 calendar exif ffi ftp gd gettext gmp intl mysqli pcntl \
        pdo_mysql pdo_pgsql pgsql shmop sockets sysvmsg sysvsem sysvshm xsl zip \
    ; \
    \
    mkdir -p /usr/src/pecl; cd /usr/src/pecl; \
    fetch() { \
        curl -fsSL --retry 5 --retry-all-errors --connect-timeout 15 --max-time 300 \
            -o "$1.tgz" "https://pecl.php.net/get/$1-$2.tgz"; \
        echo "$3  $1.tgz" | sha256sum -c -; \
        mkdir "$1"; tar -xzf "$1.tgz" -C "$1" --strip-components=1; \
    }; \
    build() { \
        ( cd "$1"; phpize; ./configure "${@:2}"; make -j"$(nproc)"; make install ); \
    }; \
    fetch igbinary "$IGBINARY_VERSION" "$IGBINARY_SHA256"; \
    build igbinary; \
    docker-php-ext-enable igbinary; \
    fetch redis "$REDIS_VERSION" "$REDIS_SHA256"; \
    build redis --enable-redis-igbinary --enable-redis-lzf --enable-redis-zstd --with-libzstd \
        --enable-redis-lz4 --with-liblz4; \
    fetch imagick "$IMAGICK_VERSION" "$IMAGICK_SHA256"; \
    build imagick; \
    docker-php-ext-enable redis imagick; \
    cd /; rm -rf /usr/src/pecl /tmp/pear; \
    \
    apt-mark auto '.*' > /dev/null; \
    [ -z "$savedAptMark" ] || apt-mark manual $savedAptMark; \
    # The base keeps its compiler toolchain ($PHPIZE_DEPS) marked manual; release it
    # too, so the purge below leaves only what the built PHP and extensions link.
    # libc-dev in that list is a virtual package; libc6-dev is the real one.
    apt-mark auto $PHPIZE_DEPS libc6-dev > /dev/null; \
    find /usr/local -type f -executable -exec ldd '{}' ';' 2>/dev/null \
        | awk '/=>/ { so = $(NF-1); if (index(so, "/usr/local/") == 1) { next }; gsub("^/(usr/)?", "", so); printf "*%s\n", so }' \
        | sort -u \
        | xargs -r dpkg-query --search \
        | awk -F: '!/^diversion / { print $1 }' \
        | sort -u \
        | xargs -r apt-mark manual; \
    apt-get purge -y --auto-remove -o APT::AutoRemove::RecommendsImportant=false; \
    rm -rf /var/lib/apt/lists/*; \
    \
    # Every extension still loads after the purge, in both SAPIs. A shared library
    # the purge removed is only a startup WARNING to PHP, which still exits 0, so
    # the output is searched rather than the exit status trusted.
    out="$({ php -m; php-fpm -m; } 2>&1)"; \
    if grep -qiE 'unable to load|warning' <<<"$out"; then echo "$out" >&2; exit 1; fi

# --- Runtime packages -----------------------------------------------------------
# `apt-get upgrade` is not optional. The base digest is a snapshot, and consumers
# inherit whatever it shipped: a Debian security update published after it stays
# missing until the base is rebuilt upstream AND Dependabot's bump merges. The
# upgrade makes this repository's own weekly rebuild mean "current", which makes
# REBUILD CADENCE the control (build.yml's schedule, CONTRIBUTING "Rebuild
# cadence").
#
# procps: `ps`/`pgrep`, which healthchecks, operators and downstream tests use.
# libxrender1/libfontconfig1/libxext6 are the wkhtmltopdf + wkhtmltoimage runtime
# libraries (barryvdh/laravel-snappy), declared explicitly so PDF generation does
# not depend on another package's dependency chain.
RUN set -eux; \
    apt-get update; \
    apt-get upgrade -y; \
    apt-get install -y --no-install-recommends \
        nginx supervisor procps \
        zip unzip openssl \
        libxrender1 libfontconfig1 libxext6 \
    ; \
    rm -rf /var/lib/apt/lists/*; \
    mkdir -p /run/php /var/log/supervisor; \
    \
    sed -i 's|</policymap>|  <policy domain="coder" rights="none" pattern="{PS,PS2,PS3,EPS,PDF,XPS,MSL,MVG,TEXT,SHOW,WIN,PLT}" />\n</policymap>|' /etc/ImageMagick-7/policy.xml; \
    grep -q '^  <policy domain="coder" rights="none" pattern="{PS,PS2' /etc/ImageMagick-7/policy.xml

# The `imagemagick` CLI metapackage is deliberately NOT installed — its binaries
# (convert/magick) are only reachable through exec()/shell_exec(), which nothing
# here does, and it carries a steady CVE stream. The imagick EXTENSION is kept: it
# is the API applications actually code against.
#
# Because the extension stays, ImageMagick's policy still applies to it. Debian's
# policy blocks the URL/HTTP/HTTPS coders and indirect `@` reads, but leaves the
# PS/EPS/PDF/XPS/MSL/MVG coders enabled — the ImageTragick family. Ghostscript is
# not installed, so the PostScript coders have no delegate to reach, but MSL/MVG are
# handled in-process and need no delegate at all. Injected into the packaged file
# rather than replacing it, so Debian's resource limits survive an upgrade; the grep
# fails the build if the policy file is not where this expects it.
# verify-image.sh asserts the denial at runtime, in both SAPIs.
#
# SVG is deliberately LEFT ENABLED. It is genuine attack surface, but unlike the
# coders above it has a plausible legitimate use, and silently breaking an app that
# rasterises SVG is a worse trade than the residual risk.

# PHP security floor, per line. The base digest fixes the PHP release, so this is
# what stops a stale digest — a Dependabot bump left unmerged while the weekly
# rebuild republishes — from shipping a release with known vulnerabilities that a
# scanner may not yet flag. It asserts, in BOTH SAPIs:
#   - the same major.minor as the line being built,
#   - a stable release (a pre-release carries a suffix such as RC1 or -dev),
#   - at least that line's floor.
# Raise a line's floor when a PHP security release lands. The floors are plain shell
# values and not ARGs, so `--build-arg` cannot lower them; an unknown line has no
# floor and fails. .github/scripts/verify-image.sh reads these lines to assert the
# same floor against the running image.
RUN set -eux; \
    case "$PHP_VERSION" in \
        8.5) PHP_MIN_VERSION=8.5.14 ;; \
        8.4) PHP_MIN_VERSION=8.4.29 ;; \
        8.3) PHP_MIN_VERSION=8.3.38 ;; \
        *) echo "no security floor for PHP line '$PHP_VERSION'" >&2; exit 1 ;; \
    esac; \
    stable="^${PHP_VERSION//./\\.}\\.[0-9]+\$"; \
    cli="$(php -r 'echo PHP_VERSION;')"; \
    fpm="$(php-fpm -v | awk 'NR == 1 { print $2 }')"; \
    for v in "$cli" "$fpm"; do \
        [[ "$v" =~ $stable ]] || { echo "PHP '$v' is not a stable ${PHP_VERSION}.x release" >&2; exit 1; }; \
        dpkg --compare-versions "$v" ge "$PHP_MIN_VERSION" \
            || { echo "PHP $v is below the security floor $PHP_MIN_VERSION" >&2; exit 1; }; \
    done; \
    [ "$cli" = "$fpm" ]

# Composer
RUN EXPECTED_CHECKSUM="$(curl -fsSL https://composer.github.io/installer.sig)" \
    && php -r "copy('https://getcomposer.org/installer', 'composer-setup.php');" \
    && ACTUAL_CHECKSUM="$(php -r "echo hash_file('sha384', 'composer-setup.php');")" \
    && [ "$EXPECTED_CHECKSUM" = "$ACTUAL_CHECKSUM" ] \
    && php composer-setup.php --install-dir=/usr/local/bin --filename=composer \
    && rm composer-setup.php

COPY conf/nginx/nginx.conf /etc/nginx/nginx.conf
COPY conf/nginx/default.conf /etc/nginx/conf.d/default.conf
COPY conf/php/custom-php.ini conf/php/fpm-php.ini conf/php/cli-php.ini /usr/local/etc/php/laravel-php/
COPY conf/php/www.conf /usr/local/etc/php-fpm.d/www.conf
COPY conf/php/fpm-global.conf /usr/local/etc/php-fpm.d/00-global.conf
COPY conf/supervisor/supervisord.conf /etc/supervisor/conf.d/supervisord.conf

COPY start-horizon-if-present.sh /usr/local/bin/start-horizon-if-present.sh
COPY healthcheck.sh /usr/local/bin/healthcheck.sh
COPY as-app /usr/local/bin/as-app
COPY entrypoint.sh /entrypoint.sh

# PHP's configuration, under $PHP_INI_DIR (/usr/local/etc/php) as the official
# image lays it out. The base ships no php.ini at all — PHP's built-in defaults, with
# assertions on, argument values in stack traces and errors on stdout — so the
# production template is installed, once per SAPI. PHP reads php-<sapi>.ini before
# php.ini, which is what keeps the two SAPIs' limits apart:
#   php.ini      php-fpm: production + fpm-php.ini (512M, 30s, upload sizes)
#   php-cli.ini  the CLI: production + cli-php.ini (no memory or time limit, for
#                artisan, migrations and Horizon)
# conf.d/ is read by BOTH and is where SAPI-neutral settings live: custom-php.ini,
# installed as 00-laravel-php.ini so that a consumer's own file sorts after it and
# overrides it, in either SAPI, as well as php.ini and php-cli.ini.
#
# php-fpm.d/ is owned outright. The base's drop-ins are removed, not overridden:
# docker.conf sets `clear_env = no` (every container env var visible to PHP) and
# `listen = 9000` (FastCGI on the container network), and either would win over this
# image's pool by nothing more than a file name sorting first.
#
# ENV PHP_VERSION above is the ONLY place the version is written. The config files
# carry an @PHP_VERSION@ placeholder instead of a literal, so the fpm socket path and
# nginx's fastcgi_pass cannot drift apart. The grep is the enforcement: an
# unsubstituted placeholder fails the build rather than shipping.
#
# nginx's request-body limit is derived the same way, from fpm-php.ini's
# post_max_size: the two must agree (README "Upload limits"), and nginx cannot read
# PHP's configuration at runtime, so the ini file is the one place the size is set.
#
# The /usr/bin and /usr/sbin links keep the paths this image has always had
# (`php`, `php8.5`, `php-fpm8.5`) working for consumers' scripts, crontabs and
# supervisor programs; the binaries themselves are the official image's.
RUN set -eux; \
    chmod +x /usr/local/bin/start-horizon-if-present.sh /usr/local/bin/healthcheck.sh \
        /usr/local/bin/as-app /entrypoint.sh; \
    src=/usr/local/etc/php/laravel-php; \
    cat "$PHP_INI_DIR/php.ini-production" "$src/fpm-php.ini" > "$PHP_INI_DIR/php.ini"; \
    cat "$PHP_INI_DIR/php.ini-production" "$src/cli-php.ini" > "$PHP_INI_DIR/php-cli.ini"; \
    mv "$src/custom-php.ini" "$PHP_INI_DIR/conf.d/00-laravel-php.ini"; \
    post_max_size="$(php -r 'echo parse_ini_file($argv[1])["post_max_size"];' "$src/fpm-php.ini")"; \
    [[ "$post_max_size" =~ ^[0-9]+[KMG]$ ]]; \
    rm -rf "$src"; \
    \
    rm -f /usr/local/etc/php-fpm.d/docker.conf /usr/local/etc/php-fpm.d/zz-docker.conf \
        /usr/local/etc/php-fpm.d/www.conf.default; \
    [ "$(ls /usr/local/etc/php-fpm.d)" = "$(printf '00-global.conf\nwww.conf')" ]; \
    \
    sed -i "s/@PHP_VERSION@/${PHP_VERSION}/g; s/@POST_MAX_SIZE@/${post_max_size}/g" \
        /etc/nginx/conf.d/default.conf \
        /usr/local/etc/php-fpm.d/www.conf \
        /etc/supervisor/conf.d/supervisord.conf; \
    ! grep -rqE '@(PHP_VERSION|POST_MAX_SIZE)@' \
        /etc/nginx/conf.d/default.conf \
        /usr/local/etc/php-fpm.d/www.conf \
        /etc/supervisor/conf.d/supervisord.conf; \
    \
    ln -s /usr/local/bin/php /usr/bin/php; \
    ln -s /usr/local/bin/php "/usr/bin/php${PHP_VERSION}"; \
    ln -s /usr/local/sbin/php-fpm "/usr/sbin/php-fpm${PHP_VERSION}"; \
    \
    # The official image makes the application root world-writable (1777, www-data).
    # Here PHP workers run as www-data and must not be able to create files in it;
    # entrypoint.sh grants them storage/ and bootstrap/cache only.
    chown root:root /var/www/html; \
    chmod 0755 /var/www/html; \
    \
    # default.conf uses variables from conf.d/00-realip.conf, which entrypoint.sh
    # renders from TRUSTED_PROXIES at start. Ship its unset rendering too, from the
    # same function, so nginx's configuration is complete — and `nginx -t` passes —
    # for anything that starts nginx without the entrypoint (a child image's build
    # step, a `command:` override running supervisord directly).
    bash -c '. /entrypoint.sh && TRUSTED_PROXIES= render_realip_config'

# The privilege model (root masters, www-data workers, and why DS-0002 is accepted)
# is recorded in .trivyignore, which downstream repos are pointed at.

# The web stack serves HTTP on 80. The official base declares `EXPOSE 9000` (its
# php-fpm TCP listener), which cannot be removed and on which nothing listens here;
# declaring 80 keeps tools that pick a container's port from its metadata
# (`docker run -P`, nginx-proxy without VIRTUAL_PORT) on the port that answers.
EXPOSE 80

# Docker's health status. It follows what the container runs — the web stack is
# probed through php-fpm's ping on the APPLICATION pool, so it also turns red when
# every worker is busy; any other command is its own PID 1. Docker itself only
# REPORTS this status (a standalone container or a compose service is not restarted
# for being unhealthy). The reasoning, and the separate liveness probe, are in
# healthcheck.sh and README "Health".
HEALTHCHECK --interval=30s --timeout=5s --start-period=30s --retries=3 \
    CMD ["/usr/local/bin/healthcheck.sh"]

LABEL org.opencontainers.image.title="laravel-php" \
      org.opencontainers.image.description="Official PHP ${PHP_VERSION}-FPM (Debian) + nginx + Horizon for Laravel APIs; web/app services run as www-data." \
      org.opencontainers.image.source="https://github.com/jaylordibe/docker-laravel-php" \
      org.opencontainers.image.version="${PHP_VERSION}"

# Provenance, supplied by build.sh and CI. Declared after every RUN and COPY, so a
# value that changes on every build cannot invalidate a filesystem layer. `unknown`
# means the image was built some other way. The exact PHP, extension and package
# versions are not labels; CI's release record captures them from the built image.
# BASE_IMAGE is the line's pinned official image (`php:8.5-fpm-trixie@sha256:…`),
# which CI reads from this file's stages through .github/scripts/php-lines.sh.
ARG VCS_REF=unknown
ARG BUILD_DATE=unknown
ARG BASE_IMAGE=unknown
LABEL org.opencontainers.image.revision="${VCS_REF}" \
      org.opencontainers.image.created="${BUILD_DATE}" \
      org.opencontainers.image.base.name="${BASE_IMAGE}"

# Whether the web stack's supervisord also runs Horizon. On by default so a single
# container is a complete application; a deployment that runs Horizon as its own
# service sets it to false on the web service. This line is the only default —
# supervisord.conf reads it and entrypoint.sh only validates it.
ENV HORIZON_ENABLED=true

# php-fpm pool sizing and slow-request tracing, per deployment. These lines are the
# only defaults: conf/php/www.conf reads them through php-fpm's ${VAR} expansion and
# entrypoint.sh validates them before anything starts. The defaults are the values
# this image has always shipped; size them to YOUR container (README "Sizing").
# PHP_FPM_SLOWLOG_TIMEOUT is in seconds; 0 turns slow-request logging off.
ENV PHP_FPM_PM_MAX_CHILDREN=20 \
    PHP_FPM_PM_START_SERVERS=4 \
    PHP_FPM_PM_MIN_SPARE_SERVERS=2 \
    PHP_FPM_PM_MAX_SPARE_SERVERS=8 \
    PHP_FPM_PM_MAX_REQUESTS=500 \
    PHP_FPM_SLOWLOG_TIMEOUT=5

# Every command — the web stack, `php artisan ...` passed as the container command,
# and `docker exec` — starts in the application root, so relative paths such as
# `artisan` resolve without a child image having to set this.
WORKDIR /var/www/html

# entrypoint.sh prepares the container, then runs the command: the web stack by
# default, or whatever command a service passes, as www-data. See its header.
ENTRYPOINT ["/entrypoint.sh"]
CMD ["/usr/bin/supervisord", "-c", "/etc/supervisor/conf.d/supervisord.conf"]
