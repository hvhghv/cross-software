#!/usr/bin/env bash

set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=musl-toolchain-common.sh
source "$SCRIPT_DIR/musl-toolchain-common.sh"

# Builds a self-hosted (native) musl toolchain: the result runs on
# TARGET_TRIPLET and produces binaries for TARGET_TRIPLET.
#
# musl-cross-make's NATIVE=1 is not usable here. It only rewrites HOST,
# SYSROOT and --host, but the obj_musl/obj_gcc dependency chain lives inside
# the "ifeq ($(HOST),)" branch of litecross/Makefile. With NATIVE=1 that branch
# is skipped, so obj_musl is never actually built and the build dies with
# "cd: can't cd to obj_musl".
#
# Instead this runs a conventional two-pass build driven by the existing cross
# toolchain:
#
#   pass 1 (binutils)  --build=<host> --host=<target> --target=<target>
#   pass 2 (gcc)       --build=<host> --host=<target> --target=<target>
#
# --build is the machine running the build (x86_64), --host is the machine the
# produced binaries run on (the target). The cross toolchain supplies a
# compiler that emits target code, and the target sysroot comes from the
# matching cross toolchain package.
#
# Target binaries that must execute during the build (as, ld, cc1, ...) run
# through binfmt_misc + qemu-user-static, which the workflow registers.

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

# The cross toolchain is the bootstrap compiler. It is unpacked by the
# workflow into CROSS_TOOLCHAIN_ROOT and provides <target>-gcc plus a sysroot.
CROSS_TOOLCHAIN_ROOT=${CROSS_TOOLCHAIN_ROOT:?CROSS_TOOLCHAIN_ROOT is required}
CROSS_CC="$CROSS_TOOLCHAIN_ROOT/bin/$TARGET_TRIPLET-gcc"
CROSS_CXX="$CROSS_TOOLCHAIN_ROOT/bin/$TARGET_TRIPLET-g++"
CROSS_SYSROOT="$CROSS_TOOLCHAIN_ROOT/$TARGET_TRIPLET"
[[ -x "$CROSS_CC" ]] || die "cross compiler not found: $CROSS_CC"
[[ -x "$CROSS_CXX" ]] || die "cross C++ compiler not found: $CROSS_CXX"
[[ -d "$CROSS_SYSROOT" ]] || die "cross sysroot not found: $CROSS_SYSROOT"

# --build describes the machine running the build. The cross toolchain itself
# is a musl x86_64 binary, so that is the build triple.
BUILD_TRIPLET=${BUILD_TRIPLET:-x86_64-linux-musl}

if [[ "$TOOLCHAIN_FLAVOR" == lto ]]; then
  OPT_FLAGS='-O2'
else
  OPT_FLAGS='-O2 -g -fno-lto'
fi

# The tools produced during the build (as, ld, cc1, ...) are target binaries
# that have to run on the x86_64 runner through qemu-user. A dynamically
# linked musl binary would look for /lib/ld-musl-<arch>.so.1 on the build
# machine and fail with "Could not open '/lib/ld-musl-...'", so the build-time
# tools are linked statically. Only the final installed toolchain stays
# dynamic, and it is tested through the packaged sysroot.
HOST_LDFLAGS=${HOST_LDFLAGS:--static}

# gcc's configure compiles and then runs probe programs with the target
# compiler. Those probes need the same treatment: a dynamically linked probe
# cannot start because the runner has no /lib/ld-musl-<arch>.so.1, which
# surfaces as "checking size of int... 0" followed by
# "cannot compute sizeof (long long)". LDFLAGS_FOR_TARGET is what gcc uses for
# target-side links, so it has to carry -static as well.
export LDFLAGS_FOR_TARGET="${LDFLAGS_FOR_TARGET:-$HOST_LDFLAGS}"

# CC_FOR_BUILD must produce programs that run on the *build* machine. gcc
# creates a nested build.<pid> directory for its own generators (genattrtab,
# genrecog, ...) and compiles them with CC_FOR_BUILD; pointing that at the
# cross compiler yields aarch64 binaries that cannot execute on the x86_64
# runner, which shows up as "checking size of int... 0" inside that nested
# configure. The host gcc is the correct choice there.
#
# The host compiler must not inherit the -static used for target builds:
# linking a probe statically against the runner's glibc fails (no static
# libstdc++/libc for it), and gcc then reports "g++ supports C++14 features
# by default... no". BUILD_LDFLAGS therefore stays empty.
BUILD_CC=${BUILD_CC:-gcc}
BUILD_CXX=${BUILD_CXX:-g++}
BUILD_LDFLAGS=${BUILD_LDFLAGS:-}
require_command "$BUILD_CC"
require_command "$BUILD_CXX"

# gcc/configure re-runs itself in a build.<pid> subdirectory when build != host
# and drives that nested configure with the *_FOR_BUILD variables. Those have
# to come from the environment: the values passed on the top-level configure
# command line are consumed by the outer run only, so the nested run would
# otherwise fall back to the bare "g++" it finds in PATH and inherit
# LDFLAGS_FOR_TARGET=-static, which cannot link against the runner's glibc.
#
# --with-build-sysroot points every compile at the target musl sysroot, which
# is right for target code but wrong for the build-side probes: /usr/bin/g++
# then searches the musl sysroot for its C++ headers, finds none, and reports
# "supports C++14 features... no" for every -std flag. Pinning the build-side
# sysroot to / keeps those probes on the host's own headers.
#
# The gcc stage prepends the freshly built native binutils to PATH so gcc
# links against the target assembler it just produced. That also shadows the
# host "as" for /usr/bin/g++, which then fails with
#
#   as: unrecognized option `--64'
#
# and every build-side probe reports "no". -B/usr/bin makes the host compiler
# look for its own assembler before PATH.
export CC_FOR_BUILD="${CC_FOR_BUILD:-$BUILD_CC}"
export CXX_FOR_BUILD="${CXX_FOR_BUILD:-$BUILD_CXX}"
export CFLAGS_FOR_BUILD="${CFLAGS_FOR_BUILD:---sysroot=/}"
export CXXFLAGS_FOR_BUILD="${CXXFLAGS_FOR_BUILD:---sysroot=/}"
export CPPFLAGS_FOR_BUILD="${CPPFLAGS_FOR_BUILD:-}"
export LDFLAGS_FOR_BUILD="${LDFLAGS_FOR_BUILD:-$BUILD_LDFLAGS}"

# Resolve the host compilers to absolute paths before the cross toolchain is
# prepended to PATH. gcc's configure probes a bare "g++" for C++14 support, and
# once the cross prefix is first in PATH that lookup can land on a different
# binary than the host one. Pinning the absolute path removes the ambiguity.
BUILD_CC=$(command -v "$BUILD_CC")
BUILD_CXX=$(command -v "$BUILD_CXX")

# gcc's configure probes the host C++ compiler for C++14 support and aborts
# with "A compiler with support for C++14 language features is required" when
# the probe fails. Print what is about to be used so a failure is diagnosable
# from the log alone.
echo "build cc=$BUILD_CC ($("$BUILD_CC" -dumpversion 2>/dev/null || echo unknown))"
echo "build cxx=$BUILD_CXX ($("$BUILD_CXX" -dumpversion 2>/dev/null || echo unknown))"
# Mirror gcc/configure's probe: it assembles and compiles without -static, so
# exercise the same path. -B/usr/bin is included because the gcc stage puts the
# freshly built target binutils first in PATH, which otherwise shadows the
# host assembler and makes every build-side probe fail.
if ! printf 'int main(){return 0;}\n' \
  | "$BUILD_CXX" -B/usr/bin -x c++ -std=c++14 --sysroot=/ \
      -o /tmp/build-cxx-probe - 2>/tmp/build-cxx-probe.err
then
  echo "host C++ compiler cannot build a C++14 program:" >&2
  cat /tmp/build-cxx-probe.err >&2
  die "host C++ compiler is unusable: $BUILD_CXX"
fi
if ! /tmp/build-cxx-probe; then
  echo "host C++ compiler produced a program that does not run" >&2
  die "host C++ compiler output is not executable: $BUILD_CXX"
fi
rm -f /tmp/build-cxx-probe /tmp/build-cxx-probe.err
echo "host C++14 probe ok"

# The native compiler has to be able to run on the target, so it is linked
# against the target musl. gcc/binutils also need a handful of host libraries
# at build time, which come from the cross toolchain prefix.
export PATH="$CROSS_TOOLCHAIN_ROOT/bin:$PATH"
# CC_FOR_BUILD/CXX_FOR_BUILD build gcc's own generators, which run on the
# build machine, so they must be native compilers, not the cross toolchain.
export CC_FOR_BUILD="$BUILD_CC"
export CXX_FOR_BUILD="$BUILD_CXX"

CONFIGURE_COMMON=(
  --build="$BUILD_TRIPLET"
  --host="$TARGET_TRIPLET"
  --target="$TARGET_TRIPLET"
  --prefix=/
  --disable-nls
  --disable-werror
)

stage_binutils() {
  local src="$MCM_ROOT/binutils-$BINUTILS_VERSION"
  local obj="$BUILD_ROOT/obj_binutils"
  local prefix="$BUILD_ROOT/stage-binutils"

  [[ -d "$src" ]] || die "binutils source not found: $src"
  rm -rf "$obj" "$prefix"
  mkdir -p "$obj"

  (
    cd "$obj"
    CC="$CROSS_CC" CXX="$CROSS_CXX" \
    CFLAGS="$OPT_FLAGS" CXXFLAGS="$OPT_FLAGS" LDFLAGS="$HOST_LDFLAGS" \
      "$src/configure" \
        "${CONFIGURE_COMMON[@]}" \
        --disable-multilib \
        --disable-shared \
        --enable-static \
        --disable-gdb \
        --disable-gdbserver \
        --disable-gprof \
        --enable-gas \
        --enable-ld \
        --disable-gold \
        --enable-deterministic-archives \
        --with-sysroot=/
    make -j "$JOBS"
    make -j "$JOBS" DESTDIR="$prefix" install
  )

  # binutils installs unprefixed tools into bin/ and the target-prefixed ones
  # (as, ld, nm, ...) into <target>/bin/. Accept either layout.
  local found_as='' found_ld=''
  for candidate in \
    "$prefix/bin/$TARGET_TRIPLET-as" \
    "$prefix/$TARGET_TRIPLET/bin/as"
  do
    [[ -x "$candidate" ]] && { found_as=$candidate; break; }
  done
  for candidate in \
    "$prefix/bin/$TARGET_TRIPLET-ld" \
    "$prefix/$TARGET_TRIPLET/bin/ld"
  do
    [[ -x "$candidate" ]] && { found_ld=$candidate; break; }
  done

  if [[ -z "$found_as" || -z "$found_ld" ]]; then
    echo "binutils stage contents:" >&2
    find "$prefix" -maxdepth 3 -type f -name 'as' -o -maxdepth 3 -type f -name 'ld' >&2 || true
    ls -R "$prefix/bin" >&2 || true
    ls -R "$prefix/$TARGET_TRIPLET/bin" >&2 || true
    die "native as/ld were not built (as=${found_as:-missing} ld=${found_ld:-missing})"
  fi
  echo "native binutils: as=$found_as ld=$found_ld"
  write_output binutils_prefix "$prefix"
}

stage_gcc() {
  local src="$MCM_ROOT/gcc-$GCC_VERSION"
  local obj="$BUILD_ROOT/obj_gcc"
  local prefix="$BUILD_ROOT/stage-gcc"
  local binutils_prefix="$BUILD_ROOT/stage-binutils"
  local gcc_flags=()

  [[ -d "$src" ]] || die "gcc source not found: $src"
  [[ -d "$binutils_prefix/bin" ]] \
    || die "binutils stage must run before gcc"
  rm -rf "$obj" "$prefix"
  mkdir -p "$obj"

  if [[ "$TOOLCHAIN_FLAVOR" == lto ]]; then
    gcc_flags+=(--enable-lto)
  else
    gcc_flags+=(--disable-lto)
  fi

  # GCC needs GMP, MPFR and MPC headers and libraries. The cross sysroot does
  # not ship them (they are build-time only for the cross toolchain), so the
  # sources are placed inside the GCC tree and GCC builds them in-tree.
  # A symlink is not enough: GCC's configure tests for $srcdir/gmp/gmp.h and
  # does not follow links there, so copy the trees instead.
  for dep in "gmp-$GMP_VERSION" "mpfr-$MPFR_VERSION" "mpc-$MPC_VERSION"; do
    [[ -d "$MCM_ROOT/$dep" ]] || die "missing dependency source: $MCM_ROOT/$dep"
    dest="$src/${dep%%-*}"
    rm -rf "$dest"
    cp -a "$MCM_ROOT/$dep" "$dest"
  done
  echo "in-tree dependencies: $(ls -d "$src"/gmp "$src"/mpfr "$src"/mpc 2>&1 | tr '\n' ' ')"

  (
    cd "$obj"
    # The freshly built native binutils must be found before the cross one so
    # that gcc links against the target assembler/linker it just produced.
    #
    # CC/CXX stay on the cross toolchain: gcc's top-level configure compiles
    # target programs with them, so they must emit target code. The C++14
    # probe that gcc/configure runs also uses CXX, and its result is executed
    # on the build machine -- that works because binfmt_misc plus the musl
    # loader installed by the workflow let target binaries run, and
    # LDFLAGS_FOR_TARGET=-static keeps the probe free of a loader dependency.
    # CC_FOR_BUILD/CXX_FOR_BUILD cover the generators that must run natively;
    # they are exported earlier so gcc's nested build.<pid> configure sees the
    # same clean values.
    PATH="$binutils_prefix/bin:$binutils_prefix/$TARGET_TRIPLET/bin:$PATH" \
    CC="$CROSS_CC" CXX="$CROSS_CXX" \
    CC_FOR_BUILD="$BUILD_CC -B/usr/bin" \
    CXX_FOR_BUILD="$BUILD_CXX -B/usr/bin" \
    CFLAGS_FOR_TARGET="$OPT_FLAGS" CXXFLAGS_FOR_TARGET="$OPT_FLAGS" \
    BOOT_CFLAGS="$OPT_FLAGS" \
    LDFLAGS_FOR_TARGET="$HOST_LDFLAGS" \
      "$src/configure" \
        "${CONFIGURE_COMMON[@]}" \
        --enable-languages=c,c++ \
        --disable-bootstrap \
        --disable-multilib \
        --disable-shared \
        --enable-static \
        --disable-libquadmath \
        --disable-decimal-float \
        --disable-libitm \
        --disable-libgomp \
        --disable-libvtv \
        --disable-libsanitizer \
        --disable-libmudflap \
        --disable-libmpx \
        --disable-gnu-indirect-function \
        --enable-initfini-array \
        --enable-libstdcxx-time=rt \
        --enable-checking=release \
        --enable-tls \
        --disable-fixincludes \
        --with-build-sysroot="$CROSS_SYSROOT" \
        "${gcc_flags[@]}" \
      || {
        # configure only reports the final symptom; the conftest failure that
        # caused it is in config.log.
        echo "gcc configure failed, relevant config.log excerpts:" >&2
        grep -n -A 20 -E 'C\+\+14|conftest.cpp|cannot find|error:' config.log 2>/dev/null \
          | tail -120 >&2 || true
        exit 1
      }
    # configure cached every compiler variable, so make only needs the target
    # flags it cannot infer.
    make -j "$JOBS" all-gcc
    make -j "$JOBS" all-target-libgcc
    make -j "$JOBS" DESTDIR="$prefix" install-gcc install-target-libgcc
  )

  [[ -x "$prefix/bin/$TARGET_TRIPLET-gcc" ]] || die "native gcc was not built"
  write_output gcc_prefix "$prefix"
}

# Build musl with the compiler produced by the gcc stage and install it into
# the flat native prefix. The layout matches what a native gcc expects:
# lib/libc.so, lib/ld-musl-<arch>.so.1 and <target>/include/*.h.
build_and_install_musl() {
  local prefix=$1
  local musl_src="$MCM_ROOT/musl-$MUSL_VERSION"
  local musl_obj="$BUILD_ROOT/obj_musl"
  local gcc_prefix="$BUILD_ROOT/stage-gcc"
  local binutils_prefix="$BUILD_ROOT/stage-binutils"

  [[ -d "$musl_src" ]] || die "musl source not found: $musl_src"
  rm -rf "$musl_obj"
  mkdir -p "$musl_obj"

  (
    cd "$musl_obj"
    # The native compiler is a target binary, so it runs through binfmt_misc
    # (registered by the workflow).
    #
    # musl must be built shared: the packaged prefix needs libc.so and
    # ld-musl-<arch>.so.1, and a static-only libc would leave the toolchain
    # unable to produce ordinary dynamically linked programs.
    #
    # The target assembler has to be pinned explicitly. musl's Makefile calls
    # a bare "as", and with only the gcc prefix in PATH that resolves to the
    # host x86_64 assembler, which rejects the target's flags:
    #
    #   as: unrecognized option '-EL'
    #
    # AS/AR/RANLIB/LD/NM point at the freshly built target binutils instead.
    # binutils may install them as bin/<target>-<tool> or <target>/bin/<tool>,
    # so resolve each one individually.
    resolve_target_tool() {
      local name=$1
      for candidate in \
        "$binutils_prefix/bin/$TARGET_TRIPLET-$name" \
        "$binutils_prefix/$TARGET_TRIPLET/bin/$name"
      do
        [[ -x "$candidate" ]] && { echo "$candidate"; return 0; }
      done
      return 1
    }

    local target_as target_ar target_ranlib target_nm target_ld
    target_as=$(resolve_target_tool as) || die "native as not found"
    target_ar=$(resolve_target_tool ar) || die "native ar not found"
    target_ranlib=$(resolve_target_tool ranlib) || die "native ranlib not found"
    target_nm=$(resolve_target_tool nm) || die "native nm not found"
    target_ld=$(resolve_target_tool ld) || die "native ld not found"
    echo "musl build tools: as=$target_as ld=$target_ld"

    PATH="$gcc_prefix/bin:$binutils_prefix/bin:$binutils_prefix/$TARGET_TRIPLET/bin:$PATH" \
    CC="$gcc_prefix/bin/$TARGET_TRIPLET-gcc" \
    AS="$target_as" \
    AR="$target_ar" \
    RANLIB="$target_ranlib" \
    NM="$target_nm" \
    LD="$target_ld" \
    CFLAGS="$OPT_FLAGS" \
      "$musl_src/configure" \
        --prefix=/ \
        --host="$TARGET_TRIPLET" \
        --build="$BUILD_TRIPLET" \
        --disable-warnings
    # configure records AS/AR/... in config.mak, but the environment is
    # exported as well so the make stage cannot fall back to a host tool.
    PATH="$gcc_prefix/bin:$binutils_prefix/bin:$binutils_prefix/$TARGET_TRIPLET/bin:$PATH" \
    CC="$gcc_prefix/bin/$TARGET_TRIPLET-gcc" \
    AS="$target_as" AR="$target_ar" RANLIB="$target_ranlib" \
    NM="$target_nm" LD="$target_ld" \
      make -j "$JOBS"
    # Installing straight into the prefix puts libc.so under lib/ and the
    # headers under include/, which is what the packaged layout expects.
    make DESTDIR="$prefix" install
  )
}

# musl only ships the C library headers. Programs that talk to the kernel also
# need <linux/*.h>, <asm/*.h> and friends, which come from the kernel source's
# headers_install target. The cross toolchain gets them from musl-cross-make;
# the native one has to install them itself.
install_kernel_headers() {
  local prefix=$1
  local linux_src="$MCM_ROOT/linux-$LINUX_VERSION"
  local hdr_obj="$BUILD_ROOT/obj_kernel_headers"

  [[ -d "$linux_src" ]] || die "kernel source not found: $linux_src"
  rm -rf "$hdr_obj"
  mkdir -p "$hdr_obj/staged"

  # headers_install is architecture aware: ARCH selects the asm/ directory.
  local linux_arch
  case "$TARGET_TRIPLET" in
    x86_64-*) linux_arch=x86 ;;
    aarch64-*) linux_arch=arm64 ;;
    arm-*) linux_arch=arm ;;
    riscv64-*) linux_arch=riscv ;;
    *) die "no kernel ARCH mapping for $TARGET_TRIPLET" ;;
  esac

  make -C "$linux_src" \
    ARCH="$linux_arch" \
    O="$hdr_obj" \
    INSTALL_HDR_PATH="$hdr_obj/staged" \
    headers_install
  # Drop the bookkeeping files so they do not end up in the package.
  find "$hdr_obj/staged/include" \
    \( -name .install -o -name ..install.cmd \) -exec rm -f {} +

  cp -R "$hdr_obj/staged/include/." "$prefix/include/"
  echo "installed Linux $LINUX_VERSION headers for $linux_arch into $prefix/include"
}

stage_finish() {
  local src="$MCM_ROOT/gcc-$GCC_VERSION"
  local obj="$BUILD_ROOT/obj_gcc"
  local prefix="$BUILD_ROOT/stage-gcc"
  local binutils_prefix="$BUILD_ROOT/stage-binutils"
  local gcc_flags=()

  [[ -x "$prefix/bin/$TARGET_TRIPLET-gcc" ]] \
    || die "gcc stage must run before finish"
  if [[ "$TOOLCHAIN_FLAVOR" == lto ]]; then
    gcc_flags+=(--enable-lto)
  else
    gcc_flags+=(--disable-lto)
  fi

  (
    cd "$obj"
    # Everything was cached by the gcc stage's configure, so only the target
    # paths that make would not infer need repeating.
    PATH="$binutils_prefix/bin:$binutils_prefix/$TARGET_TRIPLET/bin:$PATH" \
      make -j "$JOBS" all-target-libstdc++-v3
    make -j "$JOBS" DESTDIR="$prefix" install-target-libstdc++-v3
  )

  # The native toolchain has to carry its own libc: without it the packaged
  # prefix has no libc.so, no ld-musl-<arch>.so.1 and no target headers, so
  # nothing can be compiled or linked with it. musl is built after gcc because
  # it needs the freshly built compiler, and installed into the flat prefix
  # where <target>/include and lib/ are expected.
  build_and_install_musl "$prefix"
  install_kernel_headers "$prefix"

  local install_prefix
  install_prefix=$(native_install_prefix "$TARGET_TRIPLET")
  rm -rf "$install_prefix"
  mkdir -p "$install_prefix"
  cp -a "$binutils_prefix/." "$install_prefix/"
  cp -a "$prefix/." "$install_prefix/"

  # binutils installs as/ld/nm/... into <target>/bin without the target prefix,
  # while the cross toolchain and every consumer expect bin/<target>-<tool>.
  # Create the prefixed names so both layouts work.
  if [[ -d "$install_prefix/$TARGET_TRIPLET/bin" ]]; then
    for tool in "$install_prefix/$TARGET_TRIPLET/bin"/*; do
      [[ -f "$tool" ]] || continue
      name=$(basename "$tool")
      case "$name" in
        "$TARGET_TRIPLET"-*) continue ;;
      esac
      ln -sfn "../$TARGET_TRIPLET/bin/$name" "$install_prefix/bin/$TARGET_TRIPLET-$name"
    done
  fi

  # ld resolves its default search directories relative to its own location.
  # A riscv64 ld invoked as <prefix>/riscv64-linux-musl/bin/ld looks in
  # <prefix>/riscv64-linux-musl/lib, not <prefix>/lib, so it finds neither the
  # C runtime objects nor the libraries:
  #
  #   ld: cannot find crt1.o: No such file or directory
  #   ld: cannot find -lstdc++: No such file or directory
  #
  # That directory already exists because libstdc++ installs into it, so a
  # symlink cannot replace it. Link every file from lib/ into it instead.
  local target_lib="$install_prefix/$TARGET_TRIPLET/lib"
  if [[ -d "$target_lib" ]]; then
    for entry in "$install_prefix/lib"/*; do
      [[ -e "$entry" ]] || continue
      name=$(basename "$entry")
      [[ -e "$target_lib/$name" ]] && continue
      ln -sfn "../../lib/$name" "$target_lib/$name"
    done
  fi
  echo "target lib: $target_lib crt1.o=$([[ -e "$target_lib/crt1.o" ]] && echo yes || echo no) libc.so=$([[ -e "$target_lib/libc.so" ]] && echo yes || echo no)"

  # A native toolchain is flat: bin/, lib/, include/, libexec/ and the target
  # headers live directly under the prefix.
  [[ -x "$install_prefix/bin/$TARGET_TRIPLET-gcc" ]] || die "final gcc missing"
  [[ -x "$install_prefix/bin/$TARGET_TRIPLET-g++" ]] || die "final g++ missing"
  [[ -x "$install_prefix/bin/$TARGET_TRIPLET-ld" ]] || die "final ld missing"

  write_output install_prefix "$install_prefix"
  echo "installed native $TARGET_TRIPLET $TOOLCHAIN_FLAVOR toolchain to $install_prefix"
}

case "$TOOLCHAIN_STAGE" in
  binutils)
    SOURCE_BUNDLE=${SOURCE_BUNDLE:?SOURCE_BUNDLE is required for binutils stage}
    [[ -f "$SOURCE_BUNDLE" ]] || die "source bundle not found: $SOURCE_BUNDLE"
    rm -rf "$WORK_ROOT"
    mkdir -p "$WORK_ROOT"
    tar -I zstd -xf "$SOURCE_BUNDLE" -C "$WORK_ROOT"
    # The source bundle ships tarballs under musl-cross-make/sources; unpack
    # them in place so the configure paths above resolve.
    (
      cd "$MCM_ROOT"
      for archive in sources/*.tar.*; do
        [[ -f "$archive" ]] || continue
        tar -xf "$archive" -C .
      done
    )
    stage_binutils
    create_native_stage_archive "$TARGET_TRIPLET" binutils
    ;;

  gcc)
    INPUT_STAGE_ARCHIVE=${INPUT_STAGE_ARCHIVE:?INPUT_STAGE_ARCHIVE is required for gcc stage}
    restore_native_stage_archive "$TARGET_TRIPLET" "$INPUT_STAGE_ARCHIVE"
    stage_gcc
    create_native_stage_archive "$TARGET_TRIPLET" gcc
    ;;

  finish)
    INPUT_STAGE_ARCHIVE=${INPUT_STAGE_ARCHIVE:?INPUT_STAGE_ARCHIVE is required for finish stage}
    restore_native_stage_archive "$TARGET_TRIPLET" "$INPUT_STAGE_ARCHIVE"
    stage_finish
    ;;

  *)
    die "unsupported toolchain stage: $TOOLCHAIN_STAGE"
    ;;
esac
