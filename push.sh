#!/usr/bin/env bash
set -e

# Push to docker repository
docker tag docker-laravel-php_laravel-php:latest jaylordibe/laravel-php:latest
docker push jaylordibe/laravel-php:latest

# Push to github repository
git add .
git commit -m "Updated docker image"
git push origin main
