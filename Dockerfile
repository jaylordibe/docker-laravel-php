# Use the official Ubuntu latest base image
FROM ubuntu:latest

# Set environment variables
ENV DEBIAN_FRONTEND=noninteractive \
    PHP_VERSION=8.3

# Update package index and install common software
RUN apt-get update && \
    apt-get install -y --fix-missing \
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
        git && \
    apt-get clean && \
    rm -rf /var/lib/apt/lists/*

# Install nginx
RUN apt-get update && apt-get install -y nginx \
    && openssl dhparam -out /etc/nginx/dhparam.pem 2048 \
    && rm -rf /var/lib/apt/lists/*

# Install PHP and required extensions
RUN add-apt-repository ppa:ondrej/php && apt-get update && apt-get install -y --fix-missing \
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
    php${PHP_VERSION}-sqlite \
    php${PHP_VERSION}-dev \
    php${PHP_VERSION}-fpm \
    && mkdir -p /var/run/php \
    && rm -rf /var/lib/apt/lists/*

# Install Redis
RUN apt-get update && apt-get install -y \
    php-pear \
    redis-server \
    php${PHP_VERSION}-redis \
    && rm -rf /var/lib/apt/lists/*

# Install Composer
RUN EXPECTED_CHECKSUM="$(wget -q -O - https://composer.github.io/installer.sig)" \
    && php -r "copy('https://getcomposer.org/installer', 'composer-setup.php');" \
    && ACTUAL_CHECKSUM="$(php -r "echo hash_file('sha384', 'composer-setup.php');")" \
    && [ "$EXPECTED_CHECKSUM" = "$ACTUAL_CHECKSUM" ] \
    && php composer-setup.php --install-dir=/usr/local/bin --filename=composer \
    && rm composer-setup.php

# Install Node.js and Yarn
RUN curl -fsSL https://deb.nodesource.com/setup_20.x | bash - \
    && apt-get install -y nodejs \
    && npm install -g npm \
    && npm install -g yarn \
    && rm -rf /var/lib/apt/lists/*

# Install Supervisor
RUN apt-get update && apt-get install -y supervisor \
    && mkdir -p /var/log/supervisor \
    && rm -rf /var/lib/apt/lists/*

# Copy configuration files
COPY conf/nginx/nginx.conf /etc/nginx/nginx.conf
COPY conf/nginx/sites-enabled/default /etc/nginx/sites-enabled/default
COPY conf/php/custom-php.ini /etc/php/${PHP_VERSION}/fpm/conf.d/
COPY conf/supervisor/supervisord.conf /etc/supervisor/conf.d/supervisord.conf

# Copy the wait script into the image
COPY wait-for-dependencies.sh /usr/local/bin/wait-for-dependencies.sh
RUN chmod +x /usr/local/bin/wait-for-dependencies.sh

# Clean up temporary files
RUN rm -rf /var/tmp/* /tmp/*

# Copy entrypoint script
COPY entrypoint.sh /entrypoint.sh
RUN chmod +x /entrypoint.sh

# Set entrypoint
ENTRYPOINT ["/entrypoint.sh"]
