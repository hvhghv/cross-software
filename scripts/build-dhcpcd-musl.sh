#!/usr/bin/env bash
set -euo pipefail

die() {
  echo "error: $*" >&2
  exit 1
}

resolve_tool() {
  local tool=$1
  if [[ "$tool" == */* ]]; then
    [[ -x "$tool" ]] || die "tool is not executable: $tool"
    printf '%s\n' "$tool"
    return
  fi

  command -v "$tool" || die "tool not found in PATH: $tool"
}

write_output() {
  local key=$1
  local value=$2
  if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
    printf '%s=%s\n' "$key" "$value" >> "$GITHUB_OUTPUT"
  fi
}

validate_target() {
  case "$1" in
    x86_64-linux-musl|arm-linux-musleabi|aarch64-linux-musl|riscv64-linux-musl)
      ;;
    *)
      die "unsupported musl target: $1"
      ;;
  esac
}

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd "$SCRIPT_DIR/.." && pwd)

TARGET=${TARGET:-x86_64-linux-musl}
LINK_TYPE=${LINK_TYPE:-static}
DHCPCD_VERSION=${DHCPCD_VERSION:-10.5.0}

validate_target "$TARGET"

case "$LINK_TYPE" in
  static|dynamic)
    ;;
  *)
    die "LINK_TYPE must be 'static' or 'dynamic', got: $LINK_TYPE"
    ;;
esac

TOOLCHAIN_ROOT="${TOOLCHAIN_ROOT:-/opt/musl-toolchain}"
[[ -d "$TOOLCHAIN_ROOT" ]] || die "toolchain not found at: $TOOLCHAIN_ROOT"

export PATH="$TOOLCHAIN_ROOT/bin:$PATH"
export CC="${TARGET}-gcc"
export AR="${TARGET}-ar"
export RANLIB="${TARGET}-ranlib"
export STRIP="${TARGET}-strip"

CC=$(resolve_tool "$CC")
AR=$(resolve_tool "$AR")
RANLIB=$(resolve_tool "$RANLIB")
STRIP=$(resolve_tool "$STRIP")

BUILD_BASE="$REPO_ROOT/build/dhcpcd-${DHCPCD_VERSION}-${TARGET}-musl-${LINK_TYPE}"
SRC_DIR="$BUILD_BASE/src/dhcpcd-${DHCPCD_VERSION}"
INSTALL_DIR="$BUILD_BASE/install"

mkdir -p "$BUILD_BASE" "$INSTALL_DIR"
mkdir -p "$BUILD_BASE/src"

cd "$BUILD_BASE"

DHCPCD_ARCHIVE="$REPO_ROOT/archive/dhcpcd-${DHCPCD_VERSION}.tar.xz"
[[ -f "$DHCPCD_ARCHIVE" ]] || die "source archive not found: $DHCPCD_ARCHIVE"

if [[ ! -d "$SRC_DIR" ]]; then
  echo "Extracting dhcpcd ${DHCPCD_VERSION}..."
  tar xf "$DHCPCD_ARCHIVE" -C "$BUILD_BASE/src"
fi

cd "$SRC_DIR"

# Apply patches if they exist
PATCH_DIR="$REPO_ROOT/patches/dhcpcd-${DHCPCD_VERSION}"
if [[ -d "$PATCH_DIR" ]]; then
  echo "Applying patches from $PATCH_DIR..."
  for patch in "$PATCH_DIR"/*.patch; do
    if [[ -f "$patch" ]]; then
      echo "  Applying $(basename "$patch")..."
      patch -p1 < "$patch" || die "failed to apply patch: $patch"
    fi
  done
fi

echo "Configuring dhcpcd ${DHCPCD_VERSION} for ${TARGET} (${LINK_TYPE})..."

# Configure dhcpcd with minimal dependencies
# Disable features that may cause issues with musl
export AR="$AR"
export RANLIB="$RANLIB"
export STRIP="$STRIP"

./configure \
  --prefix="/usr" \
  --sysconfdir="/etc" \
  --libexecdir="/usr/libexec" \
  --enable-embedded \
  --disable-privsep \
  --disable-seccomp \
  --without-openssl \
  --without-libpcap \
  --without-udev \
  CC="$CC"

# Set compiler flags
if [[ "$LINK_TYPE" == "static" ]]; then
  export CFLAGS="-static -Os -ffunction-sections -fdata-sections"
  export LDFLAGS="-static -Wl,--gc-sections"
else
  export CFLAGS="-Os -ffunction-sections -fdata-sections"
  export LDFLAGS="-Wl,--gc-sections"
fi

echo "Building dhcpcd..."
make clean || true
make -j"$(nproc)" CC="$CC" AR="$AR" RANLIB="$RANLIB" CFLAGS="$CFLAGS" LDFLAGS="$LDFLAGS"

echo "Installing dhcpcd..."
make install DESTDIR="$INSTALL_DIR"

# Strip binaries
echo "Stripping binaries..."
find "$INSTALL_DIR" -type f -name "dhcpcd" -exec "$STRIP" {} \; 2>/dev/null || true
find "$INSTALL_DIR" -type f -name "*.so" -exec "$STRIP" {} \; 2>/dev/null || true

echo "Build completed successfully!"
echo "Install directory: $INSTALL_DIR"

write_output "install_dir" "$INSTALL_DIR"
write_output "build_base" "$BUILD_BASE"
