FROM ubuntu:24.04

ENV DEBIAN_FRONTEND=noninteractive \
    PHP_VERSION=8.5

RUN apt-get update && apt-get install -y --no-install-recommends \
    ca-certificates curl gnupg lsb-release software-properties-common \
    zip unzip \
    nginx supervisor \
    && add-apt-repository ppa:ondrej/php \
    && apt-get update && apt-get install -y --no-install-recommends \
    php${PHP_VERSION} php${PHP_VERSION}-fpm php${PHP_VERSION}-cli php${PHP_VERSION}-common \
    php${PHP_VERSION}-mbstring php${PHP_VERSION}-xml php${PHP_VERSION}-curl php${PHP_VERSION}-zip \
    php${PHP_VERSION}-intl php${PHP_VERSION}-bcmath php${PHP_VERSION}-gd php${PHP_VERSION}-gmp \
    php${PHP_VERSION}-imagick php${PHP_VERSION}-exif \
    php${PHP_VERSION}-mysql php${PHP_VERSION}-pgsql php${PHP_VERSION}-redis \
    && mkdir -p /var/run/php /var/log/supervisor /var/run/supervisor \
    && rm -rf /var/lib/apt/lists/*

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
COPY conf/supervisor/supervisord.conf /etc/supervisor/conf.d/supervisord.conf

# Copy the wait script into the image
COPY start-horizon-if-present.sh /usr/local/bin/start-horizon-if-present.sh
RUN chmod +x /usr/local/bin/start-horizon-if-present.sh

COPY entrypoint.sh /entrypoint.sh
RUN chmod +x /entrypoint.sh

ENTRYPOINT ["/entrypoint.sh"]
