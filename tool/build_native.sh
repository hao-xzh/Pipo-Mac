#!/usr/bin/env bash
set -euo pipefail

root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
target=aarch64-apple-darwin
export CARGO_TARGET_DIR="$root/build/pipo_native/cargo"
export MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-13.0}"
# Keep linker metadata intact in proc macros on newer macOS toolchains.
export CARGO_PROFILE_RELEASE_STRIP=none
SDKROOT="$(xcrun --sdk macosx --show-sdk-path)"
export SDKROOT
clang="$(xcrun --sdk macosx --find clang)"
export LIBCLANG_PATH="${LIBCLANG_PATH:-$(dirname -- "$clang")/../lib}"
export BINDGEN_EXTRA_CLANG_ARGS="-isysroot \"$SDKROOT\"${BINDGEN_EXTRA_CLANG_ARGS:+ $BINDGEN_EXTRA_CLANG_ARGS}"

cargo build --locked --release --target "$target" --manifest-path "$root/native/Cargo.toml"
mkdir -p "$root/build/pipo_native/macosx"
cp "$CARGO_TARGET_DIR/$target/release/libpipo_apple_bridge.a" "$root/build/pipo_native/macosx/"
