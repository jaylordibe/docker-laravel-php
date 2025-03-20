# Use the official Ubuntu LTS base image
FROM ubuntu:24.04

# Set environment variables
ENV DEBIAN_FRONTEND=noninteractive \
    PHP_VERSION=8.0

# Update package index and install common software
RUN apt update && apt install -y --fix-missing \
    build-essential \
    lsb-release \
    ca-certificates \
    apt-transport-https \
    software-properties-common \
    libxrender1 \
    wget \
    curl \
    zip \
    unzip \
    nano

# Install nginx
RUN apt update && apt install -y nginx && openssl dhparam -out /etc/nginx/dhparam.pem 2048

# Install PHP and required extensions
RUN add-apt-repository ppa:ondrej/php && apt update && apt install -y --fix-missing \
    php${PHP_VERSION} \
    php${PHP_VERSION}-cli \
    php${PHP_VERSION}-common \
    php${PHP_VERSION}-opcache \
    php${PHP_VERSION}-mysql \
    php${PHP_VERSION}-pgsql \
    php${PHP_VERSION}-curl \
    php${PHP_VERSION}-cgi \
    php${PHP_VERSION}-mbstring \
    php${PHP_VERSION}-intl \
    php${PHP_VERSION}-bcmath \
    php${PHP_VERSION}-bz2 \
    php${PHP_VERSION}-readline \
    php${PHP_VERSION}-zip \
    php${PHP_VERSION}-xml \
    php${PHP_VERSION}-gd \
    php${PHP_VERSION}-gmp \
    php${PHP_VERSION}-imagick \
    php${PHP_VERSION}-dev \
    php${PHP_VERSION}-fpm \
    && mkdir -p /var/run/php

# Install Redis
RUN apt update && apt install -y \
    php-pear \
    redis-server \
    php${PHP_VERSION}-redis

# Install Composer
RUN EXPECTED_CHECKSUM="$(wget -q -O - https://composer.github.io/installer.sig)" \
    && php -r "copy('https://getcomposer.org/installer', 'composer-setup.php');" \
    && ACTUAL_CHECKSUM="$(php -r "echo hash_file('sha384', 'composer-setup.php');")" \
    && [ "$EXPECTED_CHECKSUM" = "$ACTUAL_CHECKSUM" ] \
    && php composer-setup.php --install-dir=/usr/local/bin --filename=composer \
    && rm composer-setup.php

# Install Node.js and Yarn
RUN curl -fsSL https://deb.nodesource.com/setup_22.x | bash - \
    && apt install -y nodejs \
    && corepack enable yarn

# Install Supervisor
RUN apt update && apt install -y supervisor && mkdir -p /var/log/supervisor && mkdir -p /var/run/supervisor && chmod 755 /var/run/supervisor

# Copy configuration files
COPY conf/nginx/nginx.conf /etc/nginx/nginx.conf
COPY conf/nginx/default.conf /etc/nginx/conf.d/default.conf
COPY conf/php/custom-php.ini /etc/php/${PHP_VERSION}/fpm/conf.d/
COPY conf/supervisor/supervisord.conf /etc/supervisor/conf.d/supervisord.conf

# Copy the wait script into the image
COPY start-horizon-if-present.sh /usr/local/bin/start-horizon-if-present.sh
RUN chmod +x /usr/local/bin/start-horizon-if-present.sh

# Clean up temporary files
RUN rm -rf /var/tmp/* /tmp/* && rm -rf /var/lib/apt/lists/* && apt clean

# Copy entrypoint script
COPY entrypoint.sh /entrypoint.sh
RUN chmod +x /entrypoint.sh

# Set entrypoint
ENTRYPOINT ["/entrypoint.sh"]
