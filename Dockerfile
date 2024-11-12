#FROM ubuntu:latest
FROM ubuntu:22.04

# Copy setup script
COPY setup.sh /setup.sh
COPY docker-entrypoint.sh /docker-entrypoint.sh

# Setup container
RUN cd / && \
    chmod +x setup.sh && \
    chmod +x docker-entrypoint.sh && \
    ./setup.sh && \
    rm -rf /setup.sh

COPY conf/nginx/nginx.conf /etc/nginx/nginx.conf
COPY conf/nginx/sites-enabled/default /etc/nginx/sites-enabled/default
COPY conf/php/custom-php.ini /etc/php/8.3/fpm/conf.d/
COPY conf/supervisor/supervisord.conf /etc/supervisor/conf.d/supervisord.conf

# Start php-nginx
ENTRYPOINT ["/docker-entrypoint.sh"]
