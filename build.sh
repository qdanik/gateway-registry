#!/bin/sh
set -e

PROJECT_NAME="gateway_registry"
SCRIPT_DIR="$( cd "$( dirname "$0" )" > /dev/null 2>&1 && pwd )"

echo "🔨 Building $PROJECT_NAME contract..."

# Clean previous build artifacts
rm -rf "$SCRIPT_DIR/artifacts" && mkdir -p "$SCRIPT_DIR/artifacts"

# Build optimized WASM using cosmwasm rust-optimizer
docker run --rm \
    -v "$SCRIPT_DIR":/code \
    --mount type=volume,source="${PROJECT_NAME}_cache",target=/code/target \
    --mount type=volume,source=registry_cache,target=/usr/local/cargo/registry \
    cosmwasm/optimizer:0.16.1

echo "✅ Build complete: artifacts/${PROJECT_NAME}.wasm" 