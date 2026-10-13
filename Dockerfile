FROM ubuntu:24.04

ENV DEBIAN_FRONTEND=noninteractive \
    PHP_VERSION=8.5

# The default /bin/sh is dash, which has no `pipefail`. Without it a failed `curl`
# in the keyring pipeline below is masked by the exit status of `gpg`, and surfaces
# two lines later as a confusing grep failure instead of at the fetch.
SHELL ["/bin/bash", "-o", "pipefail", "-c"]

# Signing key for ppa:ondrej/php, pinned by full fingerprint and asserted below.
# PHP 8.5 is not in the Ubuntu 24.04 archive, so this PPA is a required trust
# anchor for the whole image. Pinning means a substituted or rotated key fails
# the build loudly instead of silently installing someone else's PHP.
# Source: https://api.launchpad.net/1.0/~ondrej/+archive/ubuntu/php -> signing_key_fingerprint
#
# Deliberately NOT an ARG: `--build-arg` would substitute both the key that gets
# fetched AND the value it is checked against, so the assertion would pass for any
# attacker-chosen key. A pin that the caller can redefine is not a pin, so it lives
# as a plain shell variable inside the RUN below.
#
# Two assertions, not one. Matching the fingerprint only proves the pinned key is
# PRESENT — the keyring could also carry a second primary key, which apt would then
# trust just as much. The `pub` count pins exclusivity.

# `apt-get upgrade` is not optional here. `FROM ubuntu:24.04` is a snapshot, and
# consumers of this image inherit whatever it shipped: every Ubuntu security
# update published after a build stays missing until the NEXT build, and shows up
# as HIGH CVEs (openssl, nginx) in every downstream project's image scan. The
# upgrade makes a rebuild actually mean "current", which in turn makes REBUILD
# CADENCE the control, not this line — see .github/workflows/scheduled-rebuild.yml on
# `main`.
#
# Always-Include-Phased-Updates: Ubuntu rolls updates out to a fraction of
# machines at a time, keyed on the machine ID. Without this flag, whether a given
# fix lands depends on WHICH BUILDER ran the build, so two builds of the same
# Dockerfile can legitimately produce different scan results.
#
# The PPA is added with plain curl+gpg rather than `add-apt-repository`, because
# `software-properties-common` Depends (hard, not Recommends — `--no-install-recommends`
# does not exclude it) on packagekit: a root-privileged package-management daemon
# with its own CVE stream, which a runtime web image has no use for. Installing it
# to run one command and purging afterwards also works, but is strictly worse than
# never installing it: the purge leaves python3-gi, python3-dbus, python-apt-common
# and python3-software-properties behind, and `--auto-remove` is free to take
# something else with it on a future base-image change.
# (python3 itself stays regardless — supervisor is a Python program and Depends on it.)
#
# libxrender1/libfontconfig1/libxext6 are the wkhtmltopdf + wkhtmltoimage runtime
# libraries (barryvdh/laravel-snappy). They are declared explicitly rather than
# inherited from php-imagick's dependency chain: PDF generation silently breaking
# because an unrelated package dropped a dependency is not a failure mode worth
# keeping.
RUN set -eux; \
    ONDREJ_PHP_FINGERPRINT=B8DC7E53946656EFBCE4C1DD71DAEAAB4AD4CAB6; \
    apt-get update; \
    apt-get -o APT::Get::Always-Include-Phased-Updates=true upgrade -y; \
    apt-get install -y --no-install-recommends ca-certificates curl gpg; \
    \
    curl -fsSL "https://keyserver.ubuntu.com/pks/lookup?op=get&search=0x${ONDREJ_PHP_FINGERPRINT}" \
        | gpg --dearmor -o /usr/share/keyrings/ondrej-php.gpg; \
    gpg --show-keys --with-colons --fingerprint /usr/share/keyrings/ondrej-php.gpg \
        | grep -qx "fpr:::::::::${ONDREJ_PHP_FINGERPRINT}:"; \
    test "$(gpg --show-keys --with-colons /usr/share/keyrings/ondrej-php.gpg \
        | grep -c '^pub:')" = "1"; \
    . /etc/os-release; \
    echo "deb [signed-by=/usr/share/keyrings/ondrej-php.gpg] https://ppa.launchpadcontent.net/ondrej/php/ubuntu ${VERSION_CODENAME} main" \
        > /etc/apt/sources.list.d/ondrej-php.list; \
    \
    apt-get update; \
    apt-get install -y --no-install-recommends \
    zip unzip openssl \
    nginx supervisor \
    libxrender1 libfontconfig1 libxext6 \
    php${PHP_VERSION} php${PHP_VERSION}-fpm php${PHP_VERSION}-cli php${PHP_VERSION}-common \
    php${PHP_VERSION}-mysql php${PHP_VERSION}-pgsql php${PHP_VERSION}-redis \
    php${PHP_VERSION}-mbstring php${PHP_VERSION}-xml php${PHP_VERSION}-curl php${PHP_VERSION}-zip \
    php${PHP_VERSION}-intl php${PHP_VERSION}-bcmath php${PHP_VERSION}-gd php${PHP_VERSION}-gmp \
    php${PHP_VERSION}-imagick php${PHP_VERSION}-exif \
    ; \
    \
    mkdir -p /var/run/php /var/log/supervisor; \
    \
    sed -i 's|</policymap>|  <policy domain="coder" rights="none" pattern="{PS,PS2,PS3,EPS,PDF,XPS,MSL,MVG,TEXT,SHOW,WIN,PLT}" />\n</policymap>|' /etc/ImageMagick-6/policy.xml; \
    grep -q '^  <policy domain="coder" rights="none" pattern="{PS,PS2' /etc/ImageMagick-6/policy.xml; \
    \
    rm -rf /var/lib/apt/lists/*

# The `imagemagick` CLI metapackage is deliberately NOT installed — its binaries
# (convert/magick) are only reachable through exec()/shell_exec(), which nothing
# here does, and it carries a steady CVE stream. The php-imagick EXTENSION is kept:
# it is the API applications actually code against, so dropping it would be a real
# compatibility break for consumers of this base image.
#
# Because the extension stays, the shared ImageMagick policy still applies to it.
# Ubuntu 24.04 ships a policy that blocks the URL/HTTP/HTTPS delegates and indirect
# `@` reads, but leaves the PS/EPS/PDF/XPS/MSL/MVG coders enabled — the ImageTragick
# family. Ghostscript is not installed, so the PostScript coders have no delegate to
# reach, but MSL/MVG are handled in-process and need no delegate at all. Injected
# into the packaged file rather than replacing it, so the distro's resource limits
# survive an ImageMagick upgrade.
#
# SVG is deliberately LEFT ENABLED. It is genuine attack surface, but unlike the
# coders below it has a plausible legitimate use, and silently breaking an app that
# rasterises SVG is a worse trade than the residual risk. Block it here if no
# consumer of this image needs it.
# Composer
RUN EXPECTED_CHECKSUM="$(curl -fsSL https://composer.github.io/installer.sig)" \
    && php -r "copy('https://getcomposer.org/installer', 'composer-setup.php');" \
    && ACTUAL_CHECKSUM="$(php -r "echo hash_file('sha384', 'composer-setup.php');")" \
    && [ "$EXPECTED_CHECKSUM" = "$ACTUAL_CHECKSUM" ] \
    && php composer-setup.php --install-dir=/usr/local/bin --filename=composer \
    && rm composer-setup.php

COPY conf/nginx/nginx.conf /etc/nginx/nginx.conf
COPY conf/nginx/default.conf /etc/nginx/conf.d/default.conf
COPY conf/php/custom-php.ini /etc/php/${PHP_VERSION}/fpm/conf.d/
COPY conf/php/www.conf /etc/php/${PHP_VERSION}/fpm/pool.d/www.conf
COPY conf/supervisor/supervisord.conf /etc/supervisor/conf.d/supervisord.conf

COPY start-horizon-if-present.sh /usr/local/bin/start-horizon-if-present.sh
COPY healthcheck.sh /usr/local/bin/healthcheck.sh
COPY as-app /usr/local/bin/as-app
COPY entrypoint.sh /entrypoint.sh

# ENV PHP_VERSION above is the ONLY place the version is written. The three config
# files carry an @PHP_VERSION@ placeholder instead of a literal, because the fpm
# socket path and the fpm binary name previously repeated "8.5" five times across
# three files with nothing enforcing the sync — and a branch cut to a new version
# that missed one produced an image where `/` served but the healthcheck 502'd,
# which `nginx -t` happily accepts. The grep is the enforcement: an unsubstituted
# placeholder fails the build rather than shipping.
RUN set -eux; \
    chmod +x /usr/local/bin/start-horizon-if-present.sh /usr/local/bin/healthcheck.sh \
        /usr/local/bin/as-app /entrypoint.sh; \
    sed -i "s/@PHP_VERSION@/${PHP_VERSION}/g" \
        /etc/nginx/conf.d/default.conf \
        /etc/php/${PHP_VERSION}/fpm/pool.d/www.conf \
        /etc/supervisor/conf.d/supervisord.conf; \
    ! grep -rq '@PHP_VERSION@' \
        /etc/nginx/conf.d/default.conf \
        /etc/php/${PHP_VERSION}/fpm/pool.d/www.conf \
        /etc/supervisor/conf.d/supervisord.conf

# The privilege model (root masters, www-data workers, and why DS-0002 is accepted)
# is recorded in .trivyignore, which downstream repos are pointed at.

# Liveness for orchestrators. It follows what the container runs — the web stack is
# probed through php-fpm's ping, any other command is its own PID 1. The reasoning
# is in healthcheck.sh.
HEALTHCHECK --interval=30s --timeout=5s --start-period=30s --retries=3 \
    CMD ["/usr/local/bin/healthcheck.sh"]

LABEL org.opencontainers.image.title="laravel-php" \
      org.opencontainers.image.description="Ubuntu 24.04 + nginx + PHP ${PHP_VERSION}-FPM + Horizon for Laravel APIs; web/app services run as www-data." \
      org.opencontainers.image.source="https://github.com/jaylordibe/docker-laravel-php"

# Whether the web stack's supervisord also runs Horizon. On by default so a single
# container is a complete application; a deployment that runs Horizon as its own
# service sets it to false on the web service. This line is the only default —
# supervisord.conf reads it and entrypoint.sh only validates it.
ENV HORIZON_ENABLED=true

# entrypoint.sh prepares the container, then runs the command: the web stack by
# default, or whatever command a service passes, as www-data. See its header.
ENTRYPOINT ["/entrypoint.sh"]
CMD ["/usr/bin/supervisord", "-c", "/etc/supervisor/conf.d/supervisord.conf"]
