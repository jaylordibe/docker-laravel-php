#!/usr/bin/env bash
set -e

# Set timeout to 120 seconds (2 minutes)
TIMEOUT=120
ELAPSED=0

# Wait for vendor/autoload.php to ensure Composer dependencies are installed
while [ ! -f /var/www/html/vendor/autoload.php ]; do
    if [ $ELAPSED -ge $TIMEOUT ]; then
        echo "Timeout reached: Laravel dependencies not ready after $TIMEOUT seconds. Exiting..."
        exit 1
    fi
    echo "Waiting for Laravel dependencies to be ready... ($ELAPSED seconds elapsed)"
    sleep 1
    ((ELAPSED++))
done

echo "Dependencies ready, checking for Horizon..."

# Check if laravel/horizon is in composer.json
if grep -q '"laravel/horizon"' /var/www/html/composer.json; then
    echo "Horizon detected in composer.json, starting Horizon..."
    exec php /var/www/html/artisan horizon
else
    echo "Horizon not found in composer.json, skipping Horizon execution."
    exit 0  # Exit successfully to avoid unnecessary restarts
fi
