#!/usr/bin/env bash
# Build xrizer 32-bit + 64-bit (release, static-openxr).
# See gtr2-ovr-xrizer.md for context.

set -euo pipefail
cd "$(dirname "$0")"

echo "==> 64-bit build"
cargo build --release --features static-openxr

echo "==> 32-bit build"
PKG_CONFIG_ALLOW_CROSS=1 \
cargo build --release --features static-openxr \
    --target i686-unknown-linux-gnu

# Cross symlink so the 64-bit vrclient shim resolves when
# VR_OVERRIDE points at the 32-bit tree (Proton probes both).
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
