#!/usr/bin/env bash
set -e

# Define variables
IMAGE_NAME="jaylordibe/laravel-php"
IMAGE_TAG="latest"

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

# Detect platform dynamically
PLATFORM=""
ARCH=$(uname -m)

if [[ "$(uname)" == "Darwin" ]]; then
    # Mac OS X platform
    if [[ "${ARCH}" == "arm64" ]]; then
        PLATFORM="linux/arm64"
    else
        PLATFORM="linux/amd64"
    fi
elif [[ "$(uname)" == "Linux" ]]; then
    # GNU/Linux platform
    if [[ "${ARCH}" == "x86_64" ]]; then
        PLATFORM="linux/amd64"
    elif [[ "${ARCH}" == "aarch64" ]]; then
        PLATFORM="linux/arm64"
    else
        echo "Unsupported architecture: ${ARCH}"
        exit 1
    fi
else
    echo "Unsupported operating system: $(uname)"
    exit 1
fi

echo "Using platform: ${PLATFORM}..."

# Build and push the image
#docker buildx build \
#    --platform "${PLATFORM}" \
#    -t "${IMAGE_NAME}:${IMAGE_TAG}" \
#    --push .
docker buildx build \
    --platform linux/amd64,linux/arm64 \
    -t "${IMAGE_NAME}:${IMAGE_TAG}" \
    --push .

echo "Build and push completed successfully."

# Push the source code to the repository
git add .
git commit -m "Updated docker image" || true
git push
