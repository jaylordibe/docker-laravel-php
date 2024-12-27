#!/usr/bin/env bash
set -e

# Define variables
IMAGE_NAME="jaylordibe/laravel-php"
IMAGE_TAG="8.3"

# Check if a builder instance named 'multiarch-builder' exists; if not, create and use it
if ! docker buildx inspect multiarch-builder >/dev/null 2>&1; then
    echo "Creating a new builder instance named 'multiarch-builder'..."
    docker buildx create --name multiarch-builder --use
else
    echo "Using existing builder instance 'multiarch-builder'..."
    docker buildx use multiarch-builder
fi

# Ensure the builder is bootstrapped
echo "Bootstrapping the builder instance..."
docker buildx inspect --bootstrap

# Build and push the multi-platform image
echo "Building and pushing the multi-platform image..."
docker buildx build \
    --platform linux/amd64,linux/arm64 \
    -t ${IMAGE_NAME}:${IMAGE_TAG} \
    --push .

echo "Build and push completed successfully."

# Push the source code to the repository
git add .
git commit -m "Updated docker image"
git push
