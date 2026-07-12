#!/usr/bin/env bash
# Build xrizer 32-bit + 64-bit (release, static-openxr).
# See gtr2-ovr-xrizer.md for context.
#
# Usage: ./build.sh [-c]
#   -c   Clean before building (cargo clean).

set -euo pipefail
cd "$(dirname "$0")"

CLEAN=0
while getopts "c" opt; do
    case "$opt" in
        c) CLEAN=1 ;;
        *) echo "usage: $0 [-c]" >&2; exit 2 ;;
    esac
done

if [ "$CLEAN" -eq 1 ]; then
    echo "==> cargo clean"
    cargo clean
fi

echo "==> 64-bit build"
cargo build --release --features static-openxr

echo "==> 32-bit build"
PKG_CONFIG_ALLOW_CROSS=1 \
cargo build --release --features static-openxr \
    --target i686-unknown-linux-gnu

# Symlinks so Proton's OpenVR bridge can find the right vrclient.so:
#   bin/vrclient.so         → 32-bit libxrizer.so (for 32-bit games like GTR2)
#   bin/linux64/vrclient.so → 64-bit libxrizer.so (for 64-bit games)
link_32="target/i686-unknown-linux-gnu/release/bin/vrclient.so"
src_32="$(pwd)/target/i686-unknown-linux-gnu/release/libxrizer.so"
if [ ! -L "$link_32" ] || [ "$(readlink -f "$link_32")" != "$src_32" ]; then
    mkdir -p "$(dirname "$link_32")"
    ln -sf "$src_32" "$link_32"
    echo "   linked $link_32 -> $src_32"
fi

link_dst="target/i686-unknown-linux-gnu/release/bin/linux64/vrclient.so"
link_src="$(pwd)/target/release/libxrizer.so"
if [ ! -L "$link_dst" ] || [ "$(readlink -f "$link_dst")" != "$link_src" ]; then
    mkdir -p "$(dirname "$link_dst")"
    ln -sf "$link_src" "$link_dst"
    echo "   linked $link_dst -> $link_src"
fi

echo
echo "Outputs:"
ls -la target/release/libxrizer.so \
       target/i686-unknown-linux-gnu/release/libxrizer.so \
       target/i686-unknown-linux-gnu/release/bin/vrclient.so \
       target/i686-unknown-linux-gnu/release/bin/linux64/vrclient.so 2>/dev/null || true
