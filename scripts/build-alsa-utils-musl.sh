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

SOFTWARE_NAME=${SOFTWARE_NAME:-alsa-utils}
ALSA_UTILS_VERSION=${ALSA_UTILS_VERSION:-1.2.13}
ALSA_LIB_VERSION=${ALSA_LIB_VERSION:-1.2.13}
TARGET_TRIPLET=${TARGET_TRIPLET:?TARGET_TRIPLET is required}
TARGET_ARCH=${TARGET_ARCH:-$TARGET_TRIPLET}
LINKAGE=${LINKAGE:-static}
JOBS=${JOBS:-$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 2)}

case "$LINKAGE" in
  static|dynamic) ;;
  *) die "LINKAGE must be static or dynamic, got: $LINKAGE" ;;
esac

ARCHIVE_DIR=${ARCHIVE_DIR:-"$REPO_ROOT/archive"}
BUILD_ROOT=${BUILD_ROOT:-"$REPO_ROOT/build/$SOFTWARE_NAME-$ALSA_UTILS_VERSION-$TARGET_TRIPLET-$LINKAGE"}
SRC_ROOT="$BUILD_ROOT/src"
INSTALL_PREFIX="$BUILD_ROOT/install"
DEPS_PREFIX="$BUILD_ROOT/deps"

ALSA_UTILS_ARCHIVE="$ARCHIVE_DIR/alsa-utils-$ALSA_UTILS_VERSION.tar.bz2"
ALSA_LIB_ARCHIVE="$ARCHIVE_DIR/alsa-lib-$ALSA_LIB_VERSION.tar.bz2"

[[ -f "$ALSA_UTILS_ARCHIVE" ]] || die "missing alsa-utils archive: $ALSA_UTILS_ARCHIVE"
[[ -f "$ALSA_LIB_ARCHIVE" ]] || die "missing alsa-lib archive: $ALSA_LIB_ARCHIVE"

if command -v sha256sum >/dev/null 2>&1 && [[ -f "$ARCHIVE_DIR/SHA256SUMS" ]]; then
  (cd "$REPO_ROOT" && sha256sum --ignore-missing -c archive/SHA256SUMS)
fi

rm -rf "$BUILD_ROOT"
mkdir -p "$SRC_ROOT" "$INSTALL_PREFIX" "$DEPS_PREFIX"

tar -xf "$ALSA_UTILS_ARCHIVE" -C "$SRC_ROOT"
ALSA_UTILS_SRC="$SRC_ROOT/alsa-utils-$ALSA_UTILS_VERSION"
[[ -d "$ALSA_UTILS_SRC" ]] || die "extracted alsa-utils source not found: $ALSA_UTILS_SRC"

tar -xf "$ALSA_LIB_ARCHIVE" -C "$SRC_ROOT"
ALSA_LIB_SRC="$SRC_ROOT/alsa-lib-$ALSA_LIB_VERSION"
[[ -d "$ALSA_LIB_SRC" ]] || die "extracted alsa-lib source not found: $ALSA_LIB_SRC"

CC=$(resolve_tool "${MUSL_CC:-$TARGET_TRIPLET-gcc}")
AR=$(resolve_tool "${MUSL_AR:-$TARGET_TRIPLET-ar}")
RANLIB=$(resolve_tool "${MUSL_RANLIB:-$TARGET_TRIPLET-ranlib}")
STRIP=$(resolve_tool "${MUSL_STRIP:-$TARGET_TRIPLET-strip}")
PKG_CONFIG=$(resolve_tool "${PKG_CONFIG:-pkg-config}")

export CC AR RANLIB
BUILD_TRIPLET=${BUILD_TRIPLET:-$(uname -m)-linux-gnu}
COMMON_CFLAGS=${COMMON_CFLAGS:--Os -pipe}
ALSA_UTILS_CFLAGS=${ALSA_UTILS_CFLAGS:-$COMMON_CFLAGS}
ALSA_UTILS_LDFLAGS=${ALSA_UTILS_LDFLAGS:-}

# alsa-utils needs alsa-lib. It is built first into a dependency prefix and
# found through pkg-config, the same way the other packages handle theirs.
#
# The library is installed static when the caller asked for a static build, so
# the tools do not need to locate libasound at run time.
ALSA_LIB_CONFIGURE_FLAGS=()
ALSA_UTILS_CCLD="$CC"
if [[ "$LINKAGE" == static ]]; then
  ALSA_LIB_CONFIGURE_FLAGS+=(--enable-static --disable-shared)
  ALSA_UTILS_LDFLAGS="$ALSA_UTILS_LDFLAGS -static"
  # libtool consumes -static from LDFLAGS in --mode=link and drops it from the
  # real compiler invocation, so the tools come out dynamically linked:
  #
  #   error: static build still has an interpreter: /lib/ld-musl-arm.so.1
  #
  # Wrapping the compiler driver instead is unambiguous: CCLD is what libtool
  # invokes as the linker, so a wrapper that appends -static always wins.
  ALSA_UTILS_CC_WRAPPER="$BUILD_ROOT/static-cc.sh"
  cat > "$ALSA_UTILS_CC_WRAPPER" <<WRAPPER
#!/bin/sh
exec "$CC" -static "\$@"
WRAPPER
  chmod 0755 "$ALSA_UTILS_CC_WRAPPER"
  ALSA_UTILS_CCLD="$ALSA_UTILS_CC_WRAPPER"
else
  ALSA_LIB_CONFIGURE_FLAGS+=(--disable-static --enable-shared)
  # musl's dynamic loader only accepts ET_DYN executables, so dynamic builds
  # must stay PIE. Keep RELRO but skip BIND_NOW: full RELRO relies on the
  # loader tightening RELRO pages, which musl's _dlstart does not do.
  ALSA_UTILS_CFLAGS="$ALSA_UTILS_CFLAGS -fPIE"
  ALSA_UTILS_LDFLAGS="$ALSA_UTILS_LDFLAGS -pie -Wl,-z,relro"
fi

echo "software=$SOFTWARE_NAME"
echo "version=$ALSA_UTILS_VERSION"
echo "target=$TARGET_TRIPLET"
echo "arch=$TARGET_ARCH"
echo "linkage=$LINKAGE"
echo "build=$BUILD_TRIPLET"
echo "cc=$CC"
echo "jobs=$JOBS"

# pkg-config must only look inside the target sysroot and the dependency
# prefix, otherwise it finds the host's alsa-lib and the build links against
# the wrong library.
PKGCONFIG_WRAPPER="$BUILD_ROOT/pkg-config-sysroot.sh"
SYSROOT_FOR_PKGCONFIG=${MUSL_SYSROOT:-}
if [[ -z "$SYSROOT_FOR_PKGCONFIG" ]]; then
  SYSROOT_FOR_PKGCONFIG=$("$CC" -print-sysroot 2>/dev/null || true)
fi
cat > "$PKGCONFIG_WRAPPER" <<WRAPPER
#!/bin/sh
PKG_CONFIG_LIBDIR="$SYSROOT_FOR_PKGCONFIG/usr/lib/pkgconfig:$SYSROOT_FOR_PKGCONFIG/usr/share/pkgconfig:$DEPS_PREFIX/usr/lib/pkgconfig"
PKG_CONFIG_PATH="$DEPS_PREFIX/usr/lib/pkgconfig"
export PKG_CONFIG_LIBDIR PKG_CONFIG_PATH
exec pkg-config "\$@"
WRAPPER
chmod 0755 "$PKGCONFIG_WRAPPER"

echo "building alsa-lib $ALSA_LIB_VERSION"
ALSA_LIB_BUILD_DIR="$BUILD_ROOT/build-alsa-lib"
mkdir -p "$ALSA_LIB_BUILD_DIR"
(
  cd "$ALSA_LIB_BUILD_DIR"
  CFLAGS="$COMMON_CFLAGS" \
    "$ALSA_LIB_SRC/configure" \
      --build="$BUILD_TRIPLET" \
      --host="$TARGET_TRIPLET" \
      --prefix="$DEPS_PREFIX/usr" \
      --libdir="$DEPS_PREFIX/usr/lib" \
      --disable-nls \
      --disable-python \
      --disable-aload \
      --disable-resmgr \
      --disable-debug \
      --disable-dependency-tracking \
      --disable-maintainer-mode \
      "${ALSA_LIB_CONFIGURE_FLAGS[@]}"
  make -j "$JOBS"
  make install
)

[[ -f "$DEPS_PREFIX/usr/lib/pkgconfig/alsa.pc" ]] \
  || die "alsa-lib was not installed: $DEPS_PREFIX/usr/lib/pkgconfig/alsa.pc"

# alsa-utils' configure looks for alsa-lib through pkg-config, so point it at
# the wrapper and let it see the dependency prefix.
export PKG_CONFIG="$PKGCONFIG_WRAPPER"
export PKG_CONFIG_LIBDIR="$DEPS_PREFIX/usr/lib/pkgconfig"
export PKG_CONFIG_PATH="$DEPS_PREFIX/usr/lib/pkgconfig"

# alsa-utils does not use pkg-config. Its configure takes the library
# location through --with-alsa-inc-prefix and --with-alsa-prefix, and
# otherwise leaves ALSA_CFLAGS empty:
#
#   checking for ALSA CFLAGS...
#   alsactl.h:2:10: fatal error: alsa/asoundlib.h: No such file or directory
#
# Point both at the dependency prefix.
echo "building alsa-utils $ALSA_UTILS_VERSION"
ALSA_UTILS_BUILD_DIR="$BUILD_ROOT/build-alsa-utils"
mkdir -p "$ALSA_UTILS_BUILD_DIR"
(
  cd "$ALSA_UTILS_BUILD_DIR"
  # The udev rules would otherwise go to the host's /lib/udev/rules.d, which
  # the build cannot write to:
  #
  #   install: cannot create regular file
  #     '/lib/udev/rules.d/90-alsa-restore.rules': Permission denied
  #
  # Keep them inside the install prefix instead.
  CFLAGS="$ALSA_UTILS_CFLAGS" \
  LDFLAGS="$ALSA_UTILS_LDFLAGS" \
    "$ALSA_UTILS_SRC/configure" \
      --build="$BUILD_TRIPLET" \
      --host="$TARGET_TRIPLET" \
      --prefix="$INSTALL_PREFIX" \
      --with-alsa-inc-prefix="$DEPS_PREFIX/usr/include" \
      --with-alsa-prefix="$DEPS_PREFIX/usr/lib" \
      --with-udev-rules-dir="$INSTALL_PREFIX/lib/udev/rules.d" \
      --disable-nls \
      --disable-dependency-tracking \
      --disable-maintainer-mode \
      --disable-xmlto \
      --disable-rst2man \
      --disable-alsaconf \
      --disable-alsaloop \
      --disable-bat \
      --disable-nhlt \
      --disable-alsamixer \
      --disable-alsatest \
      "${ALSA_LIB_CONFIGURE_FLAGS[@]}"
  # alsa-utils 1.2.13 checks for libatopology with AC_CHECK_LIB but never
  # sets ALSA_TOPOLOGY_LIBS, while topology/Makefile.am links alsatplg
  # against $(ALSA_TOPOLOGY_LIBS) and nothing else. The result is an empty
  # link line:
  #
  #   topology.c: undefined reference to `snd_tplg_version'
  #
  # Supply the flag, with the library path, from the command line.
  make -j "$JOBS" "ALSA_TOPOLOGY_LIBS=-L$DEPS_PREFIX/usr/lib -latopology" \
    CCLD="$ALSA_UTILS_CCLD"
  # The install hook creates the state directory with an absolute path that
  # --prefix does not affect, so it tries to write to the host:
  #
  #   mkdir -p -m 0755 /var/lib/alsa
  #   mkdir: cannot create directory '/var/lib/alsa': Permission denied
  #
  # Redirect it into the install prefix.
  make install "ASOUND_STATE_DIR=$INSTALL_PREFIX/var/lib/alsa"
)

ALSA_CTL="$INSTALL_PREFIX/sbin/alsactl"
AMIXER="$INSTALL_PREFIX/bin/amixer"
[[ -x "$ALSA_CTL" ]] || die "alsactl was not installed"
[[ -x "$AMIXER" ]] || die "amixer was not installed"

# Guard the linkage the caller asked for.
if command -v readelf >/dev/null 2>&1; then
  for binary in "$ALSA_CTL" "$AMIXER"; do
    elf_type=$(readelf -h "$binary" | sed -n 's/.*Type: *\([A-Za-z_]*\).*/\1/p')
    interp=$(readelf -l "$binary" 2>/dev/null \
      | sed -n 's|.*program interpreter: \([^]]*\)\].*|\1|p' | head -n 1)
    if [[ "$LINKAGE" == static ]]; then
      [[ -z "$interp" ]] \
        || die "static build still has an interpreter: $interp"
    else
      [[ "$elf_type" == DYN ]] \
        || die "expected PIE ET_DYN for $binary, got: $elf_type"
      if readelf -d "$binary" | grep -q 'BIND_NOW'; then
        die "unexpected BIND_NOW (DF_BIND_NOW/DF_1_NOW) in $binary"
      fi
    fi
  done
  echo "verified $LINKAGE linkage"
fi

if [[ "${STRIP_BINARIES:-1}" == "1" ]]; then
  find "$INSTALL_PREFIX/bin" "$INSTALL_PREFIX/sbin" -maxdepth 1 -type f -perm -u+x \
    -exec "$STRIP" {} + 2>/dev/null || true
fi

cat > "$INSTALL_PREFIX/BUILD_INFO.txt" <<EOF
software=$SOFTWARE_NAME
version=$ALSA_UTILS_VERSION
alsa_lib_version=$ALSA_LIB_VERSION
target=$TARGET_TRIPLET
arch=$TARGET_ARCH
linkage=$LINKAGE
build=$BUILD_TRIPLET
binaries=alsactl amixer aplay arecord
cflags=$ALSA_UTILS_CFLAGS
ldflags=$ALSA_UTILS_LDFLAGS
EOF

write_output install_prefix "$INSTALL_PREFIX"
write_output alsactl_bin "$ALSA_CTL"

echo "installed to $INSTALL_PREFIX"
