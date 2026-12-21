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

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)

SOFTWARE_NAME=${SOFTWARE_NAME:-v4l-utils}
V4L_UTILS_VERSION=${V4L_UTILS_VERSION:-1.28.1}
ARGP_STANDALONE_VERSION=${ARGP_STANDALONE_VERSION:-1.5.0}
TARGET_TRIPLET=${TARGET_TRIPLET:?TARGET_TRIPLET is required}
TARGET_ARCH=${TARGET_ARCH:-$TARGET_TRIPLET}
LINKAGE=${LINKAGE:-static}
JOBS=${JOBS:-$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 2)}

case "$LINKAGE" in
  static|dynamic) ;;
  *) die "LINKAGE must be static or dynamic, got: $LINKAGE" ;;
esac

ARCHIVE_DIR=${ARCHIVE_DIR:-"$REPO_ROOT/archive"}
BUILD_ROOT=${BUILD_ROOT:-"$REPO_ROOT/build/$SOFTWARE_NAME-$V4L_UTILS_VERSION-$TARGET_TRIPLET-$LINKAGE"}
SRC_ROOT="$BUILD_ROOT/src"
INSTALL_PREFIX="$BUILD_ROOT/install"
DEPS_PREFIX="$BUILD_ROOT/deps"

V4L_UTILS_ARCHIVE="$ARCHIVE_DIR/v4l-utils-$V4L_UTILS_VERSION.tar.xz"
ARGP_ARCHIVE="$ARCHIVE_DIR/argp-standalone-$ARGP_STANDALONE_VERSION.tar.gz"

[[ -f "$V4L_UTILS_ARCHIVE" ]] || die "missing v4l-utils archive: $V4L_UTILS_ARCHIVE"
[[ -f "$ARGP_ARCHIVE" ]] || die "missing argp-standalone archive: $ARGP_ARCHIVE"

if command -v sha256sum >/dev/null 2>&1 && [[ -f "$ARCHIVE_DIR/SHA256SUMS" ]]; then
  (cd "$REPO_ROOT" && sha256sum --ignore-missing -c archive/SHA256SUMS)
fi

rm -rf "$BUILD_ROOT"
mkdir -p "$SRC_ROOT" "$INSTALL_PREFIX" "$DEPS_PREFIX"

tar -xf "$V4L_UTILS_ARCHIVE" -C "$SRC_ROOT"
V4L_UTILS_SRC="$SRC_ROOT/v4l-utils-$V4L_UTILS_VERSION"
[[ -d "$V4L_UTILS_SRC" ]] || die "extracted v4l-utils source not found: $V4L_UTILS_SRC"

tar -xf "$ARGP_ARCHIVE" -C "$SRC_ROOT"
ARGP_SRC="$SRC_ROOT/argp-standalone-$ARGP_STANDALONE_VERSION"
[[ -d "$ARGP_SRC" ]] || die "extracted argp-standalone source not found: $ARGP_SRC"

CC=$(resolve_tool "${MUSL_CC:-$TARGET_TRIPLET-gcc}")
CXX=$(resolve_tool "${MUSL_CXX:-$TARGET_TRIPLET-g++}")
AR=$(resolve_tool "${MUSL_AR:-$TARGET_TRIPLET-ar}")
RANLIB=$(resolve_tool "${MUSL_RANLIB:-$TARGET_TRIPLET-ranlib}")
STRIP=$(resolve_tool "${MUSL_STRIP:-$TARGET_TRIPLET-strip}")
MESON=$(resolve_tool "${MESON:-meson}")
NINJA=$(resolve_tool "${NINJA:-ninja}")

export CC CXX AR RANLIB
BUILD_TRIPLET=${BUILD_TRIPLET:-$(uname -m)-linux-gnu}
COMMON_CFLAGS=${COMMON_CFLAGS:--Os -pipe}
V4L_CFLAGS=${V4L_CFLAGS:-$COMMON_CFLAGS}
V4L_LDFLAGS=${V4L_LDFLAGS:-}

# v4l-utils builds with meson. Only the command line tools are wanted: the
# Qt front ends (qv4l2, qvidcap), the tracer and the DVB library pull in Qt,
# json-c and libudev, none of which exist in this sysroot.
#
# The library is built static so the tools do not need to find a libv4l2 at
# run time; that also keeps the package self-contained.
MESON_LINKAGE_FLAGS=()
if [[ "$LINKAGE" == static ]]; then
  MESON_LINKAGE_FLAGS+=(-Ddefault_library=static)
  V4L_LDFLAGS="$V4L_LDFLAGS -static"
else
  MESON_LINKAGE_FLAGS+=(-Ddefault_library=shared)
  # musl's dynamic loader only accepts ET_DYN executables, so dynamic builds
  # must stay PIE. Keep RELRO but skip BIND_NOW: full RELRO relies on the
  # loader tightening RELRO pages, which musl's _dlstart does not do.
  #
  # -pie goes through b_pie rather than LDFLAGS: the build also produces
  # shared libraries, and passing -pie to those makes ld look for main():
  #
  #   -shared ... -pie ... Scrt1.o: undefined reference to `main'
  #
  # b_pie only affects executables, and it also sets the matching compile
  # flag, so no -fPIE is needed here.
  V4L_LDFLAGS="$V4L_LDFLAGS -Wl,-z,relro"
  MESON_LINKAGE_FLAGS+=(-Db_pie=true)
fi

echo "software=$SOFTWARE_NAME"
echo "version=$V4L_UTILS_VERSION"
echo "target=$TARGET_TRIPLET"
echo "arch=$TARGET_ARCH"
echo "linkage=$LINKAGE"
echo "build=$BUILD_TRIPLET"
echo "cc=$CC"
echo "jobs=$JOBS"

BUILD_DIR="$BUILD_ROOT/build"

# meson wants the target CPU family, not the host one.
case "$TARGET_TRIPLET" in
  x86_64-*) meson_cpu_family=x86_64 ;;
  aarch64-*) meson_cpu_family=aarch64 ;;
  arm-*) meson_cpu_family=arm ;;
  riscv64-*) meson_cpu_family=riscv64 ;;
  *) meson_cpu_family=$(uname -m) ;;
esac
case "$TARGET_TRIPLET" in
  x86_64-*) meson_endian=little ;;
  arm-*) meson_endian=little ;;
  *) meson_endian=little ;;
esac

# musl has no argp: it is a GNU extension that glibc provides. v4l-utils
# checks for argp_parse and falls back to linking -largp, which then fails
# because the library is not there either:
#
#   meson.build:168:4: ERROR: C shared or static library 'argp' not found
#
# Build argp-standalone first and point the v4l-utils build at it. It is a
# plain static library with one header, so the dep prefix is enough.
ARGP_BUILD_DIR="$BUILD_ROOT/build-argp"
ARGP_CROSS_FILE="$BUILD_ROOT/cross-file-argp.txt"
cat > "$ARGP_CROSS_FILE" <<CROSS
[binaries]
c = '$CC'
ar = '$AR'
ranlib = '$RANLIB'
strip = '$STRIP'

[host_machine]
system = 'linux'
cpu_family = '$meson_cpu_family'
cpu = '$meson_cpu_family'
endian = '$meson_endian'
CROSS

echo "building argp-standalone $ARGP_STANDALONE_VERSION"
(
  cd "$ARGP_SRC"
  CFLAGS="$COMMON_CFLAGS" \
    "$MESON" setup "$ARGP_BUILD_DIR" \
      --prefix=/usr \
      --buildtype=release \
      --cross-file "$ARGP_CROSS_FILE" \
      -Ddefault_library=static
  "$NINJA" -C "$ARGP_BUILD_DIR" -j "$JOBS"
  DESTDIR="$DEPS_PREFIX" "$MESON" install -C "$ARGP_BUILD_DIR" --no-rebuild
)

[[ -f "$DEPS_PREFIX/usr/lib/libargp.a" ]] \
  || die "argp-standalone was not installed: $DEPS_PREFIX/usr/lib/libargp.a"
[[ -f "$DEPS_PREFIX/usr/include/argp.h" ]] \
  || die "argp.h was not installed: $DEPS_PREFIX/usr/include/argp.h"

# The dep prefix has to be visible to the compiler for find_library('argp')
# and for the header search.
V4L_CFLAGS="$V4L_CFLAGS -I$DEPS_PREFIX/usr/include"
V4L_LDFLAGS="$V4L_LDFLAGS -L$DEPS_PREFIX/usr/lib"

# pkg-config must only look inside the target sysroot. Without this meson
# finds the host's x11 and enables contrib/test/pixfmt-test, which then fails
# to compile because the musl sysroot has no X11 headers:
#
#   Run-time dependency x11 found: YES 1.7.5
#   pixfmt-test.c:46:10: fatal error: X11/Xlib.h: No such file or directory
#
# PKG_CONFIG_LIBDIR replaces the default search path instead of adding to it.
PKGCONFIG_WRAPPER="$BUILD_ROOT/pkg-config-sysroot.sh"
SYSROOT_FOR_PKGCONFIG=${MUSL_SYSROOT:-}
if [[ -z "$SYSROOT_FOR_PKGCONFIG" ]]; then
  SYSROOT_FOR_PKGCONFIG=$("$CC" -print-sysroot 2>/dev/null || true)
fi
cat > "$PKGCONFIG_WRAPPER" <<WRAPPER
#!/bin/sh
# Restrict pkg-config to the target sysroot and the dependency prefix.
PKG_CONFIG_LIBDIR="$SYSROOT_FOR_PKGCONFIG/usr/lib/pkgconfig:$SYSROOT_FOR_PKGCONFIG/usr/share/pkgconfig:$DEPS_PREFIX/usr/lib/pkgconfig"
PKG_CONFIG_PATH="$DEPS_PREFIX/usr/lib/pkgconfig"
export PKG_CONFIG_LIBDIR PKG_CONFIG_PATH
exec pkg-config "\$@"
WRAPPER
chmod 0755 "$PKGCONFIG_WRAPPER"
echo "pkg-config wrapper:"
cat "$PKGCONFIG_WRAPPER"

CROSS_FILE="$BUILD_ROOT/cross-file.txt"
cat > "$CROSS_FILE" <<CROSS
[binaries]
c = '$CC'
cpp = '$CXX'
ar = '$AR'
ranlib = '$RANLIB'
strip = '$STRIP'
pkgconfig = '$PKGCONFIG_WRAPPER'

[host_machine]
system = 'linux'
cpu_family = '$meson_cpu_family'
cpu = '$meson_cpu_family'
endian = '$meson_endian'
CROSS
echo "cross file:"
cat "$CROSS_FILE"

(
  cd "$V4L_UTILS_SRC"
  CFLAGS="$V4L_CFLAGS" \
  LDFLAGS="$V4L_LDFLAGS" \
    "$MESON" setup "$BUILD_DIR" \
      --prefix=/ \
      --buildtype=release \
      --cross-file "$CROSS_FILE" \
      -Dbpf=disabled \
      -Dgconv=disabled \
      -Djpeg=disabled \
      -Dlibdvbv5=disabled \
      -Dqv4l2=disabled \
      -Dqvidcap=disabled \
      -Dv4l2-tracer=disabled \
      -Dv4l-utils=true \
      -Dv4l-plugins=false \
      -Dv4l-wrappers=false \
      -Dv4l2-compliance-libv4l=false \
      -Dv4l2-ctl-libv4l=false \
      -Dv4l2-ctl-stream-to=false \
      -Ddoxygen-doc=disabled \
      -Ddoxygen-html=false \
      -Ddoxygen-man=false \
      "${MESON_LINKAGE_FLAGS[@]}"

  "$NINJA" -C "$BUILD_DIR" -j "$JOBS"

  # meson's install step tries to elevate with sudo when it thinks the
  # destination needs it, which fails on a runner without passwordless sudo:
  #
  #   Error executing command as another user: Not authorized
  #   FAILED: [code=127] meson-install
  #
  # Installing through DESTDIR instead keeps every write inside the build
  # tree and never asks for privileges. The prefix is / so the DESTDIR is the
  # whole install root.
  DESTDIR="$INSTALL_PREFIX" "$MESON" install -C "$BUILD_DIR" --no-rebuild
)

V4L2_CTL="$INSTALL_PREFIX/bin/v4l2-ctl"
[[ -x "$V4L2_CTL" ]] || die "v4l2-ctl was not installed"

# Guard the linkage the caller asked for.
if command -v readelf >/dev/null 2>&1; then
  elf_type=$(readelf -h "$V4L2_CTL" | sed -n 's/.*Type: *\([A-Za-z_]*\).*/\1/p')
  interp=$(readelf -l "$V4L2_CTL" 2>/dev/null \
    | sed -n 's|.*program interpreter: \([^]]*\)\].*|\1|p' | head -n 1)
  if [[ "$LINKAGE" == static ]]; then
    [[ -z "$interp" ]] \
      || die "static build still has an interpreter: $interp"
    echo "verified static binary has no interpreter"
  else
    [[ "$elf_type" == DYN ]] \
      || die "expected PIE ET_DYN for $V4L2_CTL, got: $elf_type"
    if readelf -d "$V4L2_CTL" | grep -q 'BIND_NOW'; then
      die "unexpected BIND_NOW (DF_BIND_NOW/DF_1_NOW) in $V4L2_CTL"
    fi
    echo "verified dynamic binary is PIE without BIND_NOW"
  fi
fi

if [[ "${STRIP_BINARIES:-1}" == "1" ]]; then
  find "$INSTALL_PREFIX/bin" -maxdepth 1 -type f -perm -u+x \
    -exec "$STRIP" {} + 2>/dev/null || true
fi

cat > "$INSTALL_PREFIX/BUILD_INFO.txt" <<EOF
software=$SOFTWARE_NAME
version=$V4L_UTILS_VERSION
target=$TARGET_TRIPLET
arch=$TARGET_ARCH
linkage=$LINKAGE
build=$BUILD_TRIPLET
binaries=v4l2-ctl
cflags=$V4L_CFLAGS
ldflags=$V4L_LDFLAGS
EOF

write_output install_prefix "$INSTALL_PREFIX"
write_output v4l2_ctl_bin "$V4L2_CTL"

echo "installed to $INSTALL_PREFIX"
