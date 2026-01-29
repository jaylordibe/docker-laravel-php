#!/usr/bin/env bash
set -euo pipefail

APP_DIR="/var/www/html"
TIMEOUT=120
ELAPSED=0

# ------------------------------------------------------------
# 1. Ensure Laravel exists
# ------------------------------------------------------------
if [ ! -f "${APP_DIR}/artisan" ]; then
  echo "artisan not found. Skipping Horizon startup."
  exit 0
fi

# ------------------------------------------------------------
# 2. Wait for Composer dependencies
# ------------------------------------------------------------
while [ ! -f "${APP_DIR}/vendor/autoload.php" ]; do
  if [ "${ELAPSED}" -ge "${TIMEOUT}" ]; then
    echo "Timeout: Laravel dependencies not ready after ${TIMEOUT} seconds."
    exit 1
  fi

  sleep 1
  ELAPSED=$((ELAPSED + 1))
done

# ------------------------------------------------------------
# 3. Check if Horizon is actually installed
# ------------------------------------------------------------
if [ ! -d "${APP_DIR}/vendor/laravel/horizon" ]; then
  echo "Laravel Horizon not installed in vendor/. Skipping..."
  exit 0
fi

# ------------------------------------------------------------
# 4. Start Horizon
# ------------------------------------------------------------
echo "Starting Laravel Horizon..."
exec php "${APP_DIR}/artisan" horizon
