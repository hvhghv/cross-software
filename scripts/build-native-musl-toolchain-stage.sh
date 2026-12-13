#!/usr/bin/env bash

set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=musl-toolchain-common.sh
source "$SCRIPT_DIR/musl-toolchain-common.sh"

# Builds a self-hosted (native) musl toolchain, i.e. a compiler that runs on
# TARGET_TRIPLET and produces binaries for TARGET_TRIPLET.
#
# musl-cross-make supports this natively through NATIVE=1, which makes
# litecross set HOST=$(TARGET), configure binutils/gcc with --host=$(TARGET)
# and --with-sysroot=/, and place objects in build/<TARGET>/<TARGET>.
#
# The build itself is still driven by the x86_64 host, so every target binary
# that has to run during the build (cc1, as, ld, ...) is executed through the
# binfmt_misc/QEMU user-mode emulator registered by the workflow.

TARGET_TRIPLET=${TARGET_TRIPLET:?TARGET_TRIPLET is required}
TOOLCHAIN_STAGE=${TOOLCHAIN_STAGE:?TOOLCHAIN_STAGE is required}
TOOLCHAIN_FLAVOR=${TOOLCHAIN_FLAVOR:-nolto}
JOBS=${JOBS:-2}

validate_native_target "$TARGET_TRIPLET"
[[ "$TOOLCHAIN_FLAVOR" == nolto || "$TOOLCHAIN_FLAVOR" == lto ]] \
  || die "unsupported toolchain flavor: $TOOLCHAIN_FLAVOR"
for command in make tar zstd; do
  require_command "$command"
done

QEMU_RUNNER=$(target_qemu_runner "$TARGET_TRIPLET")
[[ -n "$QEMU_RUNNER" ]] || die "no QEMU runner defined for $TARGET_TRIPLET"
require_command "$QEMU_RUNNER"

WORK_ROOT=$(native_work_root "$TARGET_TRIPLET")
MCM_ROOT=$(native_mcm_root "$TARGET_TRIPLET")
BUILD_ROOT=$(native_build_root "$TARGET_TRIPLET")
guard_toolchain_work_root "$WORK_ROOT"

run_stage_make() (
  # litecross expands PWD into the GCC target-binutils paths.
  cd "$BUILD_ROOT"
  make NATIVE=1 "$@"
)

if [[ "$TOOLCHAIN_FLAVOR" == lto ]]; then
  DEFAULT_BUILD_FLAGS='-O2'
else
  DEFAULT_BUILD_FLAGS='-O2 -g -fno-lto'
fi
export CFLAGS="${CFLAGS:-$DEFAULT_BUILD_FLAGS}"
export CXXFLAGS="${CXXFLAGS:-$DEFAULT_BUILD_FLAGS}"
export CFLAGS_FOR_TARGET="${CFLAGS_FOR_TARGET:-$DEFAULT_BUILD_FLAGS}"
export CXXFLAGS_FOR_TARGET="${CXXFLAGS_FOR_TARGET:-$DEFAULT_BUILD_FLAGS}"
export BOOT_CFLAGS="${BOOT_CFLAGS:-$DEFAULT_BUILD_FLAGS}"

case "$TOOLCHAIN_STAGE" in
  bootstrap)
    SOURCE_BUNDLE=${SOURCE_BUNDLE:?SOURCE_BUNDLE is required for bootstrap stage}
    [[ -f "$SOURCE_BUNDLE" ]] || die "source bundle not found: $SOURCE_BUNDLE"
    rm -rf "$WORK_ROOT"
    mkdir -p "$WORK_ROOT"
    tar -I zstd -xf "$SOURCE_BUNDLE" -C "$WORK_ROOT"
    cp "$TOOLCHAIN_CONFIG_DIR/config.mak" "$MCM_ROOT/config.mak"

    make -C "$MCM_ROOT" TARGET="$TARGET_TRIPLET" NATIVE=1 extract_all
    make -C "$MCM_ROOT" TARGET="$TARGET_TRIPLET" NATIVE=1 \
      "build/$TARGET_TRIPLET/$TARGET_TRIPLET/Makefile" \
      "build/$TARGET_TRIPLET/$TARGET_TRIPLET/config.mak"
    run_stage_make -j "$JOBS" \
      "obj_gcc/$TARGET_TRIPLET/libgcc/libgcc.a" \
      obj_kernel_headers/.lc_built

    [[ -f "$BUILD_ROOT/obj_gcc/gcc/xgcc" ]] || die "bootstrap xgcc was not built"
    [[ -f "$BUILD_ROOT/obj_gcc/$TARGET_TRIPLET/libgcc/libgcc.a" ]] \
      || die "bootstrap libgcc was not built"
    [[ -f "$BUILD_ROOT/obj_sysroot/.lc_headers" ]] || die "musl headers were not installed"
    [[ -f "$BUILD_ROOT/obj_kernel_headers/.lc_built" ]] || die "Linux headers were not built"
    rm -rf "$MCM_ROOT/sources"
    create_native_stage_archive "$TARGET_TRIPLET" bootstrap
    ;;

  musl)
    INPUT_STAGE_ARCHIVE=${INPUT_STAGE_ARCHIVE:?INPUT_STAGE_ARCHIVE is required for musl stage}
    restore_native_stage_archive "$TARGET_TRIPLET" "$INPUT_STAGE_ARCHIVE"
    run_stage_make -j "$JOBS" obj_sysroot/.lc_libs
    [[ -f "$BUILD_ROOT/obj_sysroot/lib/libc.so" ]] || die "musl libc.so was not installed"
    [[ -f "$BUILD_ROOT/obj_sysroot/lib/libc.a" ]] || die "musl libc.a was not installed"
    create_native_stage_archive "$TARGET_TRIPLET" musl
    ;;

  finish)
    INPUT_STAGE_ARCHIVE=${INPUT_STAGE_ARCHIVE:?INPUT_STAGE_ARCHIVE is required for finish stage}
    restore_native_stage_archive "$TARGET_TRIPLET" "$INPUT_STAGE_ARCHIVE"
    if [[ "$TOOLCHAIN_FLAVOR" == lto ]]; then
      cp "$TOOLCHAIN_CONFIG_DIR/config-lto.mak" "$MCM_ROOT/config.mak"
      rm -rf "$BUILD_ROOT/obj_gcc"
    else
      cp "$TOOLCHAIN_CONFIG_DIR/config.mak" "$MCM_ROOT/config.mak"
    fi
    run_stage_make -j "$JOBS" obj_gcc/.lc_built

    INSTALL_PREFIX=$(native_install_prefix "$TARGET_TRIPLET")
    rm -rf "$INSTALL_PREFIX"
    run_stage_make -j "$JOBS" OUTPUT="$INSTALL_PREFIX" install

    # A native toolchain installs into a flat prefix: bin/, lib/, include/.
    [[ -x "$INSTALL_PREFIX/bin/$TARGET_TRIPLET-gcc" ]] || die "final gcc was not installed"
    [[ -x "$INSTALL_PREFIX/bin/$TARGET_TRIPLET-g++" ]] || die "final g++ was not installed"
    [[ -x "$INSTALL_PREFIX/bin/$TARGET_TRIPLET-ld" ]] || die "final ld was not installed"
    [[ -d "$INSTALL_PREFIX/include" ]] || die "final sysroot headers were not installed"

    write_output install_prefix "$INSTALL_PREFIX"
    echo "installed native $TARGET_TRIPLET $TOOLCHAIN_FLAVOR toolchain to $INSTALL_PREFIX"
    ;;

  *)
    die "unsupported toolchain stage: $TOOLCHAIN_STAGE"
    ;;
esac
