#!/usr/bin/env bash

set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=musl-toolchain-common.sh
source "$SCRIPT_DIR/musl-toolchain-common.sh"

TOOLCHAIN_ROOT=${1:?toolchain root argument is required}
PACKAGE_VARIANT=${2:?package variant argument is required}
TARGET_TRIPLET=${TARGET_TRIPLET:?TARGET_TRIPLET is required}
QEMU_RUNNER=${QEMU_RUNNER:-}
NATIVE_TOOLCHAIN=${NATIVE_TOOLCHAIN:-}

if [[ -n "$NATIVE_TOOLCHAIN" ]]; then
  validate_native_target "$TARGET_TRIPLET"
  # Every tool in a native package runs on the target architecture.
  [[ -n "$QEMU_RUNNER" ]] || die "QEMU_RUNNER is required to test a native toolchain"
else
  validate_target "$TARGET_TRIPLET"
fi
case "$PACKAGE_VARIANT" in
  debug|nodebug)
    LTO_ENABLED=no
    ;;
  lto-nodebug)
    LTO_ENABLED=yes
    ;;
  *)
    die "unsupported package variant: $PACKAGE_VARIANT"
    ;;
esac

for command in file readelf strings; do
  require_command "$command"
done
if [[ -n "$QEMU_RUNNER" ]]; then
  require_command "$QEMU_RUNNER"
fi

TOOLCHAIN_ROOT=$(realpath "$TOOLCHAIN_ROOT")
CC="$TOOLCHAIN_ROOT/bin/$TARGET_TRIPLET-gcc"
CXX="$TOOLCHAIN_ROOT/bin/$TARGET_TRIPLET-g++"
LD="$TOOLCHAIN_ROOT/bin/$TARGET_TRIPLET-ld"
[[ -x "$CC" ]] || die "compiler not found: $CC"
[[ -x "$CXX" ]] || die "C++ compiler not found: $CXX"
[[ -x "$LD" ]] || die "linker not found: $LD"

# Native toolchains run on the target architecture, so every compiler
# invocation and every produced binary goes through the QEMU user-mode runner.
if [[ -n "$NATIVE_TOOLCHAIN" ]]; then
  run_cc() { "$QEMU_RUNNER" -L "$TOOLCHAIN_ROOT" "$@"; }
else
  run_cc() { "$@"; }
fi

SYSROOT=$(run_cc "$CC" -print-sysroot)
# A native toolchain is configured without --with-sysroot, so gcc reports an
# empty sysroot and resolves headers and libraries relative to its own prefix.
# In that case the prefix is the sysroot.
if [[ -z "$SYSROOT" ]]; then
  SYSROOT="$TOOLCHAIN_ROOT"
fi
SYSROOT=$(realpath "$SYSROOT")
case "$SYSROOT" in
  "$TOOLCHAIN_ROOT"/*) ;;
  "$TOOLCHAIN_ROOT") ;;
  *) die "compiler sysroot is not relocatable inside package: $SYSROOT" ;;
esac

[[ "$(run_cc "$CC" -dumpfullversion)" == "$GCC_VERSION" ]] || die "unexpected GCC version"
CC_VERBOSE=$(run_cc "$CC" -v 2>&1)
if [[ "$LTO_ENABLED" == yes ]]; then
  grep -F -- '--enable-lto' <<< "$CC_VERBOSE" >/dev/null \
    || die "GCC was not configured with --enable-lto"
else
  grep -F -- '--disable-lto' <<< "$CC_VERBOSE" >/dev/null \
    || die "GCC was not configured with --disable-lto"
fi
run_cc "$LD" --version | head -n 1 | grep -q "$BINUTILS_VERSION" || die "unexpected binutils version"
grep -q '^#define LINUX_VERSION_CODE 329733$' "$SYSROOT/include/linux/version.h" \
  || die "Linux headers are not version 5.8.5"
strings "$SYSROOT/lib/libc.so" | grep -F "$MUSL_VERSION" >/dev/null \
  || die "unexpected musl version"

for header in \
  linux/capability.h \
  linux/fs.h \
  linux/kd.h \
  linux/netlink.h \
  linux/version.h \
  linux/vt.h \
  scsi/sg.h
do
  [[ -f "$SYSROOT/include/$header" ]] || die "missing target header: $header"
done

LTO1=$(find "$TOOLCHAIN_ROOT" -type f -name lto1 -print -quit)
if [[ "$LTO_ENABLED" == yes ]]; then
  [[ -n "$LTO1" && -x "$LTO1" ]] || die "LTO compiler front end was not installed"
elif [[ -n "$LTO1" ]]; then
  die "LTO compiler front end found in LTO-disabled toolchain"
fi

TEST_ROOT="$REPO_ROOT/build/musl-toolchain-tests/$TARGET_TRIPLET-$PACKAGE_VARIANT"
rm -rf "$TEST_ROOT"
mkdir -p "$TEST_ROOT"

cat > "$TEST_ROOT/hello.c" <<'EOF'
#include <stdio.h>

int main(void) {
    puts("MUSL_TOOLCHAIN_C_OK");
    return 0;
}
EOF

cat > "$TEST_ROOT/hello.cpp" <<'EOF'
#include <iostream>

int main() {
    std::cout << "MUSL_TOOLCHAIN_CXX_OK" << std::endl;
    return 0;
}
EOF

cat > "$TEST_ROOT/headers.c" <<'EOF'
#include <linux/capability.h>
#include <linux/fs.h>
#include <linux/kd.h>
#include <linux/netlink.h>
#include <linux/version.h>
#include <linux/vt.h>
#include <scsi/sg.h>

int main(void) {
    return LINUX_VERSION_CODE == KERNEL_VERSION(5, 8, 5) ? 0 : 1;
}
EOF

if [[ "$LTO_ENABLED" == yes ]]; then
  COMPILE_FLAGS=(-O2 -flto)
else
  COMPILE_FLAGS=(-O2 -fno-lto)
  if run_cc "$CC" -flto -c "$TEST_ROOT/hello.c" -o "$TEST_ROOT/lto.o" \
    >"$TEST_ROOT/lto.out" 2>"$TEST_ROOT/lto.err"
  then
    die "compiler accepted -flto even though LTO must be disabled"
  fi
fi

run_cc "$CC" "${COMPILE_FLAGS[@]}" -c "$TEST_ROOT/headers.c" -o "$TEST_ROOT/headers.o"

read_interpreter() {
  readelf -l "$1" \
    | sed -n 's|.*program interpreter: \([^]]*\)\].*|\1|p'
}

run_target() {
  local linkage=$1
  local binary=$2
  local marker=$3
  local output

  if [[ -n "$QEMU_RUNNER" ]]; then
    if [[ "$linkage" == dynamic ]]; then
      output=$($QEMU_RUNNER -L "$SYSROOT" "$binary")
    else
      output=$($QEMU_RUNNER "$binary")
    fi
  elif [[ "$linkage" == dynamic ]]; then
    local interp
    local loader
    interp=$(read_interpreter "$binary")
    [[ -n "$interp" ]] || die "dynamic interpreter not found in $binary"
    loader="$SYSROOT$interp"
    [[ -x "$loader" ]] \
      || die "dynamic loader is not executable: interpreter=$interp loader=$loader"
    output=$("$loader" \
      --library-path "$SYSROOT/lib:$SYSROOT/usr/lib" \
      "$binary")
  else
    output=$("$binary")
  fi

  grep -Fq "$marker" <<< "$output" || die "runtime marker missing for $binary"
}

for linkage in dynamic static; do
  link_flags=()
  if [[ "$linkage" == static ]]; then
    link_flags=(-static)
  fi

  c_binary="$TEST_ROOT/hello-c-$linkage"
  cxx_binary="$TEST_ROOT/hello-cxx-$linkage"
  run_cc "$CC" "${COMPILE_FLAGS[@]}" "${link_flags[@]}" "$TEST_ROOT/hello.c" -o "$c_binary"
  run_cc "$CXX" "${COMPILE_FLAGS[@]}" "${link_flags[@]}" "$TEST_ROOT/hello.cpp" -o "$cxx_binary"

  if [[ "$linkage" == static ]]; then
    [[ -z "$(read_interpreter "$c_binary")" ]] || die "static C binary has an interpreter"
    [[ -z "$(read_interpreter "$cxx_binary")" ]] || die "static C++ binary has an interpreter"
  else
    [[ -n "$(read_interpreter "$c_binary")" ]] || die "dynamic C binary has no interpreter"
    [[ -n "$(read_interpreter "$cxx_binary")" ]] || die "dynamic C++ binary has no interpreter"
  fi

  run_target "$linkage" "$c_binary" MUSL_TOOLCHAIN_C_OK
  run_target "$linkage" "$cxx_binary" MUSL_TOOLCHAIN_CXX_OK
done

has_debug_sections() {
  readelf -S "$1" 2>/dev/null | grep '\.debug_' >/dev/null
}

if [[ "$PACKAGE_VARIANT" == debug ]]; then
  debug_found=0
  for candidate in \
    "$CC" \
    "$(find "$TOOLCHAIN_ROOT/libexec" -type f -name cc1 -print -quit 2>/dev/null || true)" \
    "$SYSROOT/lib/libc.so"
  do
    [[ -n "$candidate" && -f "$candidate" ]] || continue
    if has_debug_sections "$candidate"; then
      debug_found=1
      break
    fi
  done
  [[ "$debug_found" == 1 ]] || die "debug package does not contain debug sections"
else
  while IFS= read -r candidate; do
    if file -b "$candidate" | grep ELF >/dev/null && has_debug_sections "$candidate"; then
      die "nodebug package still contains debug sections: $candidate"
    fi
    case "$candidate" in
      *.a|*.o)
        if has_debug_sections "$candidate"; then
          die "nodebug archive/object still contains debug sections: $candidate"
        fi
        ;;
    esac
  done < <(find "$TOOLCHAIN_ROOT" -type f -print)
fi

echo "validated $TARGET_TRIPLET $PACKAGE_VARIANT toolchain"
