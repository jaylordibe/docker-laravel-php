#!/usr/bin/env bash
set -e

# Push to docker repository
docker tag docker-laravel-php-laravel-php jaylordibe/laravel-php:8.3
docker push jaylordibe/laravel-php:8.3

# Push to github repository
git add .
git commit -m "Updated docker image"
git push
