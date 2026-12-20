#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT_DIR"

NAME="macos-thermal-governor"
IDENTIFIER="com.local.macos-thermal-governor"
VERSION="${1:-${VERSION:-0.3.0}}"
if [[ ! "$VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "Error: Invalid version '$VERSION' (expected semver like 0.3.0)" >&2
    exit 1
fi

BUILD_DIR="$ROOT_DIR/pkg_build"
PAYLOAD="$BUILD_DIR/payload"
OUT_PKG="$BUILD_DIR/${NAME}-${VERSION}.pkg"

echo "==> Running tests & building ${NAME} v${VERSION}..."
swift test
swift build -c release

BIN_DIR="$(swift build -c release --show-bin-path)"
BIN_PATH="${BIN_DIR}/${NAME}"
if [[ ! -x "$BIN_PATH" ]]; then
    echo "Error: Release binary not found at ${BIN_PATH}" >&2
    exit 1
fi

echo "==> Smoke-checking release binary..."
"$BIN_PATH" --help >/dev/null

echo "==> Staging payload..."
rm -rf "$BUILD_DIR"
mkdir -p "$PAYLOAD/usr/local/bin" "$PAYLOAD/Library/LaunchDaemons"

install -m 755 "$BIN_PATH" "$PAYLOAD/usr/local/bin/${NAME}"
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