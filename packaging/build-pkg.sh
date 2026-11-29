#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"

NAME="macos-thermal-governor"
IDENTIFIER="com.local.macos-thermal-governor"
VERSION="$(sed -n 's/^version = "\(.*\)"/\1/p' Cargo.toml | head -n1)"
BUILD_DIR="$ROOT_DIR/pkg_build"
PAYLOAD="$BUILD_DIR/payload"
OUT_PKG="$BUILD_DIR/${NAME}-${VERSION}.pkg"

echo "==> Running tests & building ${NAME} v${VERSION}..."
cargo test
RUSTFLAGS="-D warnings" cargo build --release

echo "==> Staging payload..."
rm -rf "$BUILD_DIR"
mkdir -p "$PAYLOAD/usr/local/bin" "$PAYLOAD/Library/LaunchDaemons"

install -m 755 "target/release/${NAME}" "$PAYLOAD/usr/local/bin/${NAME}"
install -m 755 "packaging/${NAME}-uninstall" "$PAYLOAD/usr/local/bin/${NAME}-uninstall"
install -m 644 "${IDENTIFIER}.plist" "$PAYLOAD/Library/LaunchDaemons/${IDENTIFIER}.plist"

echo "==> Building ${OUT_PKG}..."
pkgbuild \
    --root "$PAYLOAD" \
    --scripts "$ROOT_DIR/packaging/scripts" \
    --identifier "$IDENTIFIER" \
    --version "$VERSION" \
    --install-location "/" \
    --ownership recommended \
    "$OUT_PKG"

echo "==> Done: ${OUT_PKG}"
shasum -a 256 "$OUT_PKG"