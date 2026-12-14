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

SOFTWARE_NAME=${SOFTWARE_NAME:-haveged}
HAVEGED_VERSION=${HAVEGED_VERSION:-1.9.27}
TARGET_TRIPLET=${TARGET_TRIPLET:?TARGET_TRIPLET is required}
TARGET_ARCH=${TARGET_ARCH:-$TARGET_TRIPLET}
LINKAGE=${LINKAGE:-static}
JOBS=${JOBS:-$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 2)}

case "$LINKAGE" in
  static|dynamic) ;;
  *) die "LINKAGE must be static or dynamic, got: $LINKAGE" ;;
esac

ARCHIVE_DIR=${ARCHIVE_DIR:-"$REPO_ROOT/archive"}
BUILD_ROOT=${BUILD_ROOT:-"$REPO_ROOT/build/$SOFTWARE_NAME-$HAVEGED_VERSION-$TARGET_TRIPLET-$LINKAGE"}
SRC_ROOT="$BUILD_ROOT/src"
INSTALL_PREFIX="$BUILD_ROOT/install"

HAVEGED_ARCHIVE="$ARCHIVE_DIR/haveged-$HAVEGED_VERSION.tar.gz"

[[ -f "$HAVEGED_ARCHIVE" ]] || die "missing haveged archive: $HAVEGED_ARCHIVE"

if command -v sha256sum >/dev/null 2>&1 && [[ -f "$ARCHIVE_DIR/SHA256SUMS" ]]; then
  (cd "$REPO_ROOT" && sha256sum --ignore-missing -c archive/SHA256SUMS)
fi

rm -rf "$BUILD_ROOT"
mkdir -p "$SRC_ROOT" "$INSTALL_PREFIX"

tar -xf "$HAVEGED_ARCHIVE" -C "$SRC_ROOT"
HAVEGED_SRC="$SRC_ROOT/haveged-$HAVEGED_VERSION"
[[ -d "$HAVEGED_SRC" ]] || die "extracted haveged source not found: $HAVEGED_SRC"

CC=$(resolve_tool "${MUSL_CC:-$TARGET_TRIPLET-gcc}")
AR=$(resolve_tool "${MUSL_AR:-$TARGET_TRIPLET-ar}")
RANLIB=$(resolve_tool "${MUSL_RANLIB:-$TARGET_TRIPLET-ranlib}")
STRIP=$(resolve_tool "${MUSL_STRIP:-$TARGET_TRIPLET-strip}")

export CC AR RANLIB
BUILD_TRIPLET=${BUILD_TRIPLET:-$(sh "$HAVEGED_SRC/config/config.guess")}
COMMON_CFLAGS=${COMMON_CFLAGS:--Os -pipe}
HAVEGED_CFLAGS=${HAVEGED_CFLAGS:-$COMMON_CFLAGS}
HAVEGED_LDFLAGS=${HAVEGED_LDFLAGS:-}
CONFIGURE_STATIC_FLAG=()

# haveged only needs the daemon itself. The test/benchmark helpers (nistest,
# enttest, olt) pull in extra code and are useless on a target board, so they
# stay disabled to keep the build small and fast.
#
# haveged links through libtool (libhavege.la). libtool parses the command line
# in --mode=link and treats -static as its own option, dropping it before the
# real gcc invocation, so neither LDFLAGS nor LIBS gets it through:
#
#   libtool --mode=link gcc ... -static -o haveged ... libhavege.la
#   libtool: link: gcc ... -o haveged ... ./.libs/libhavege.a -pthread
#
# Wrapping the compiler driver instead is unambiguous: CCLD is invoked by
# libtool as the linker, so a wrapper that appends -static always wins.
if [[ "$LINKAGE" == static ]]; then
  CONFIGURE_STATIC_FLAG=(--enable-static --disable-shared)
  HAVEGED_CC_WRAPPER="$BUILD_ROOT/static-cc.sh"
  cat > "$HAVEGED_CC_WRAPPER" <<WRAPPER
#!/bin/sh
exec "$CC" -static "\$@"
WRAPPER
  chmod 0755 "$HAVEGED_CC_WRAPPER"
  HAVEGED_CCLD="$HAVEGED_CC_WRAPPER"
else
  CONFIGURE_STATIC_FLAG=(--disable-static --enable-shared)
  HAVEGED_CCLD="$CC"
  # musl's dynamic loader only accepts ET_DYN executables, so dynamic builds
  # must stay PIE. Keep RELRO but skip BIND_NOW: full RELRO relies on the
  # loader tightening RELRO pages, which musl's _dlstart does not do.
  HAVEGED_CFLAGS="$HAVEGED_CFLAGS -fPIE"
  HAVEGED_LDFLAGS="$HAVEGED_LDFLAGS -pie -Wl,-z,relro"
fi

echo "software=$SOFTWARE_NAME"
echo "version=$HAVEGED_VERSION"
echo "target=$TARGET_TRIPLET"
echo "arch=$TARGET_ARCH"
echo "linkage=$LINKAGE"
echo "build=$BUILD_TRIPLET"
echo "cc=$CC"
echo "jobs=$JOBS"

(
  cd "$HAVEGED_SRC"
  CFLAGS="$HAVEGED_CFLAGS" \
  LDFLAGS="$HAVEGED_LDFLAGS" \
  ./configure \
    --build="$BUILD_TRIPLET" \
    --host="$TARGET_TRIPLET" \
    --prefix="$INSTALL_PREFIX" \
    --disable-nistest \
    --disable-enttest \
    --disable-olt \
    --disable-diagnostic \
    "${CONFIGURE_STATIC_FLAG[@]}"

  make -j "$JOBS" CCLD="$HAVEGED_CCLD"
  make install
)

HAVEGED_BIN="$INSTALL_PREFIX/sbin/haveged"
[[ -x "$HAVEGED_BIN" ]] || die "haveged was not installed"

# Guard the linkage the caller asked for. libtool silently keeps the shared
# libhavege when it is available, which produces a dynamically linked binary
# even though -static was requested.
if command -v readelf >/dev/null 2>&1; then
  elf_type=$(readelf -h "$HAVEGED_BIN" | sed -n 's/.*Type: *\([A-Za-z_]*\).*/\1/p')
  interp=$(readelf -l "$HAVEGED_BIN" 2>/dev/null \
    | sed -n 's|.*program interpreter: \([^]]*\)\].*|\1|p' | head -n 1)
  if [[ "$LINKAGE" == static ]]; then
    [[ -z "$interp" ]] \
      || die "static build still has an interpreter: $interp"
    echo "verified static binary has no interpreter"
  else
    # musl's dynamic loader only accepts ET_DYN executables, and full RELRO
    # (BIND_NOW) faults in do_relocs before main() on kernels that map r-x
    # segments read-only.
    [[ "$elf_type" == DYN ]] \
      || die "expected PIE ET_DYN for $HAVEGED_BIN, got: $elf_type"
    if readelf -d "$HAVEGED_BIN" | grep -q 'BIND_NOW'; then
      die "unexpected BIND_NOW (DF_BIND_NOW/DF_1_NOW) in $HAVEGED_BIN"
    fi
    echo "verified dynamic binary is PIE without BIND_NOW"
  fi
fi

if [[ "${STRIP_BINARIES:-1}" == "1" ]]; then
  "$STRIP" "$HAVEGED_BIN" || true
fi

cat > "$INSTALL_PREFIX/BUILD_INFO.txt" <<EOF
software=$SOFTWARE_NAME
version=$HAVEGED_VERSION
target=$TARGET_TRIPLET
arch=$TARGET_ARCH
linkage=$LINKAGE
build=$BUILD_TRIPLET
binaries=haveged
cflags=$HAVEGED_CFLAGS
ldflags=$HAVEGED_LDFLAGS
EOF

write_output install_prefix "$INSTALL_PREFIX"
write_output haveged_bin "$HAVEGED_BIN"

echo "installed to $INSTALL_PREFIX"
