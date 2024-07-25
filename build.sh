#!/usr/bin/env bash
set -e

# Build and push to the docker repository
docker buildx create --use
docker buildx build --platform linux/amd64,linux/arm64 -t jaylordibe/laravel-php:latest --push .

# Push to the github repository
git add .
git commit -m "Updated docker image"
git push
