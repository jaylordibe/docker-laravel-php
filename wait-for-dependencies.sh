#!/usr/bin/env bash
set -e

while [ ! -f /var/www/html/vendor/autoload.php ]; do
    echo "Waiting for Laravel dependencies to be ready..."
    sleep 1
done

exec "$@"
