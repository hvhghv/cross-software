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

require_command() {
  command -v "$1" >/dev/null 2>&1 || die "required command not found: $1"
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

SOFTWARE_NAME=${SOFTWARE_NAME:-bluez}
BLUEZ_VERSION=${BLUEZ_VERSION:-5.88}
TARGET_TRIPLET=${TARGET_TRIPLET:?TARGET_TRIPLET is required}
TARGET_ARCH=${TARGET_ARCH:-$TARGET_TRIPLET}
LINKAGE=${LINKAGE:-static}
JOBS=${JOBS:-$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 2)}

case "$LINKAGE" in
  static|dynamic) ;;
  *) die "LINKAGE must be static or dynamic, got: $LINKAGE" ;;
esac

ARCHIVE_DIR=${ARCHIVE_DIR:-"$REPO_ROOT/archive"}
BUILD_ROOT=${BUILD_ROOT:-"$REPO_ROOT/build/$SOFTWARE_NAME-$BLUEZ_VERSION-$TARGET_TRIPLET-$LINKAGE"}
SRC_ROOT="$BUILD_ROOT/src"
INSTALL_PREFIX="$BUILD_ROOT/install"

BLUEZ_ARCHIVE="$ARCHIVE_DIR/bluez-$BLUEZ_VERSION.tar.xz"

[[ -f "$BLUEZ_ARCHIVE" ]] || die "missing bluez archive: $BLUEZ_ARCHIVE"

if command -v sha256sum >/dev/null 2>&1 && [[ -f "$ARCHIVE_DIR/SHA256SUMS" ]]; then
  (cd "$REPO_ROOT" && sha256sum --ignore-missing -c archive/SHA256SUMS)
fi

rm -rf "$BUILD_ROOT"
mkdir -p "$SRC_ROOT" "$INSTALL_PREFIX"

tar -xf "$BLUEZ_ARCHIVE" -C "$SRC_ROOT"
BLUEZ_SRC="$SRC_ROOT/bluez-$BLUEZ_VERSION"
[[ -d "$BLUEZ_SRC" ]] || die "extracted bluez source not found: $BLUEZ_SRC"

CC=$(resolve_tool "${MUSL_CC:-$TARGET_TRIPLET-gcc}")
AR=$(resolve_tool "${MUSL_AR:-$TARGET_TRIPLET-ar}")
RANLIB=$(resolve_tool "${MUSL_RANLIB:-$TARGET_TRIPLET-ranlib}")
STRIP=$(resolve_tool "${MUSL_STRIP:-$TARGET_TRIPLET-strip}")

export CC AR RANLIB
BUILD_TRIPLET=${BUILD_TRIPLET:-$(sh "$BLUEZ_SRC/build-aux/config.guess" 2>/dev/null \
  || sh "$BLUEZ_SRC/config.guess")}
COMMON_CFLAGS=${COMMON_CFLAGS:--Os -pipe}
BLUEZ_CFLAGS=${BLUEZ_CFLAGS:-$COMMON_CFLAGS}
BLUEZ_LDFLAGS=${BLUEZ_LDFLAGS:-}
CONFIGURE_LINK_FLAGS=()

# bluez requires glib-2.0 and dbus-1 unconditionally, which blocks embedded
# builds even though the GATT stack and the mainloop implementation do not use
# either. The tarball ships a pre-generated configure, so the checks are
# rewritten in configure.ac and the script regenerated with autoreconf.
#
# The substitution keeps the original PKG_CHECK_MODULES lines intact but wraps
# them in a shell conditional that --disable-glib/--disable-dbus can turn off.
# The three D-Bus directory lookups get the same treatment, otherwise configure
# still aborts with "D-Bus configuration directory is required".
patch_configure_ac() {
  local file="$BLUEZ_SRC/configure.ac"

  grep -q 'cross-software: glib/dbus optional' "$file" && return 0

  # Replace the two unconditional pkg-config checks with a guarded block.
  python3 - "$file" <<'PY'
import sys

path = sys.argv[1]
with open(path, "r", encoding="utf-8") as handle:
    text = handle.read()

marker = "# cross-software: glib/dbus optional"
if marker in text:
    sys.exit(0)

old = """PKG_CHECK_MODULES(GLIB, glib-2.0 >= 2.36)
PKG_CHECK_MODULES(DBUS, dbus-1 >= 1.10)"""

new = """# cross-software: glib/dbus optional
# The daemon, its plugins and libshared-glib need glib and dbus. The GATT
# stack, the mainloop implementation and libbluetooth.la do not, so allow
# embedded builds to disable both and still produce the libraries and tools.
AC_ARG_ENABLE([glib],
        AS_HELP_STRING([--disable-glib],
                [build without glib (GATT library and tools only)]),
        [enable_glib=${enableval}], [enable_glib=yes])
AC_ARG_ENABLE([dbus],
        AS_HELP_STRING([--disable-dbus],
                [build without dbus (GATT library and tools only)]),
        [enable_dbus=${enableval}], [enable_dbus=yes])
AS_IF([test "x${enable_glib}" = "xyes"],
        [PKG_CHECK_MODULES(GLIB, glib-2.0 >= 2.36)])
AS_IF([test "x${enable_dbus}" = "xyes"],
        [PKG_CHECK_MODULES(DBUS, dbus-1 >= 1.10)])
AM_CONDITIONAL(GLIB_ENABLED, test "x${enable_glib}" = "xyes")
AM_CONDITIONAL(DBUS_ENABLED, test "x${enable_dbus}" = "xyes")"""

if old not in text:
    sys.exit("configure.ac: glib/dbus check block not found")

text = text.replace(old, new, 1)

# The three D-Bus directory lookups abort when dbus is absent. Each one has an
# outer check (with --with-* unset) and, for dbusconfdir, a nested re-check
# after the pkg-config lookup, so every occurrence has to be guarded.
for var in ("path_dbusconfdir", "path_dbussystembusdir", "path_dbussessionbusdir"):
    old_abort = 'if (test -z "${%s}"); then' % var
    new_abort = ('if (test -z "${%s}" && \\\n'
                 '            test "x${enable_dbus}" = "xyes"); then') % var
    if old_abort not in text:
        sys.exit("configure.ac: %s abort check not found" % var)
    text = text.replace(old_abort, new_abort)

with open(path, "w", encoding="utf-8") as handle:
    handle.write(text)
PY

  echo "patched configure.ac for optional glib/dbus"
}

# --enable-tools still pulls in a handful of utilities that need glib or dbus
# even though the option itself is not tied to them:
#
#   mpris-proxy   links $(GLIB_LIBS) $(DBUS_LIBS), includes <dbus/dbus.h>
#   btiottest     links $(GLIB_LIBS)
#   bneptest      links $(GLIB_LIBS) $(DBUS_LIBS)
#   gatt-service  includes <glib.h> and <dbus/dbus.h>
#
# They are removed from Makefile.tools by rewriting the specific lines that
# list or describe them. sed is used rather than a patch because the file is
# regenerated from Makefile.tools.in by automake during autoreconf, and the
# edits have to survive that.
patch_makefile_tools() {
  local file="$BLUEZ_SRC/Makefile.tools"

  grep -q 'cross-software: drop glib/dbus tools' "$file" && return 0

  # One awk pass handles every case, because the entries that need removing
  # appear both in program lists (possibly spanning continuation lines) and in
  # per-target _SOURCES/_LDADD assignments (also possibly spanning lines).
  # Matching them with sed gets fragile once backslash continuations are
  # involved, so the whole rewrite is done in awk.
  #
  # Removing a continuation line can leave the previous line ending in a
  # backslash followed by a blank line, which automake rejects. The buffer
  # below keeps the previous line and strips its trailing backslash when the
  # line after it is dropped.
  awk '
    # Buffer one line so a dropped line can fix up its predecessor.
    function flush() {
      if (pending != "") {
        print pending
        pending = ""
      }
    }

    # Program list continuation lines. The _PROGRAMS keyword sits on the
    # previous line, so match the tool names directly and strip just those
    # tokens, leaving the rest of the line (and its trailing backslash) alone.
    # The gatt-service line also carries profiles/iap/iapd, which has to go
    # too, so that line is removed outright.
    /tools\/gatt-service/ && !/_LDADD|_SOURCES/ {
      sub(/[ \t]*\\[ \t]*$/, "", pending)
      next
    }
    /^[ \t]*profiles\/iap\/iapd$/ {
      sub(/[ \t]*\\[ \t]*$/, "", pending)
      next
    }
    /tools\/mpris-proxy/ && !/_LDADD|_SOURCES|systemduserunit/ {
      gsub(/tools\/mpris-proxy[ \t]*/, "")
      flush(); pending = $0; next
    }
    /tools\/sdptool/ && !/_LDADD|_SOURCES/ {
      gsub(/tools\/sdptool[ \t]*/, "")
      flush(); pending = $0; next
    }
    /^[ \t]*tools\/btiotest tools\/bneptest \\$/ {
      sub(/[ \t]*\\[ \t]*$/, "", pending)
      next
    }

    # bluez 5.88 ships a broken continuation here: the tools/btproxy line is
    # missing its trailing backslash, so the next line (tools/cltest ...) is
    # parsed as a separate shell command during "make install" and fails with
    # "tools/cltest: No such file or directory". Repair the backslash so the
    # list stays one statement, and drop the test tools that pull in glib via
    # libshared-mainloop.
    /^[ \t]*tools\/cltest tools\/oobtest tools\/advtest \\$/ {
      sub(/[ \t]*\\[ \t]*$/, "", pending)
      next
    }

    # The GATT client/server are the point of this build, but bluez lists them
    # under noinst_PROGRAMS, so they are compiled and then thrown away. Pull
    # them out of that list and re-add them as installed programs below.
    /tools\/btgatt-client/ && !/_LDADD|_SOURCES/ {
      gsub(/tools\/btgatt-client[ \t]*/, "")
      gsub(/tools\/btgatt-server[ \t]*/, "")
      flush(); pending = $0; next
    }

    # Per-target assignments, including continuation lines.
    /^(tools_(mpris_proxy|btiotest|bneptest|gatt_service|sdptool|cltest|oobtest|advtest)|profiles_iap_iapd)_(SOURCES|LDADD) = / {
      skip = 1
    }
    /^bin_PROGRAMS \+= tools\/meshctl$/ {
      sub(/[ \t]*\\[ \t]*$/, "", pending)
      next
    }
    /^tools_meshctl_(SOURCES|LDADD) = / { skip = 1 }
    skip {
      if ($0 ~ /\\$/) next
      skip = 0
      next
    }

    # The systemd unit for mpris-proxy is gone with the tool.
    /systemduserunit_DATA \+= tools\/mpris-proxy\.service$/ {
      sub(/[ \t]*\\[ \t]*$/, "", pending)
      next
    }

    {
      flush()
      pending = $0
    }

    END { flush() }
  ' "$file" > "$file.tmp"
  mv "$file.tmp" "$file"

  # bluez 5.88 has a missing line continuation on the btproxy line of the
  # noinst_PROGRAMS list. Once the following cltest line is removed the list
  # would end there, silently dropping the remaining tools. Restore it.
  sed -i 's|^\([[:space:]]*tools/btsnoop tools/btproxy\)[[:space:]]*$|\1 \\|' "$file"

  # The GATT tools were removed from noinst_PROGRAMS above; install them.
  cat >> "$file" <<'EOF'

# cross-software: install the GATT client/server instead of building them as
# noinst programs. bluez only ships them for its own test suite.
bin_PROGRAMS += tools/btgatt-client tools/btgatt-server
EOF

  printf '%s\n' '# cross-software: drop glib/dbus tools' | cat - "$file" > "$file.tmp"
  mv "$file.tmp" "$file"

  echo "patched Makefile.tools to drop glib/dbus tools"
}

# The daemon itself is built unconditionally and pulls in glib through
# src/log.c, src/backtrace.c and libshared-glib. Guard it (and the plugin
# machinery that goes with it) behind the GLIB_ENABLED conditional defined in
# the patched configure.ac, so --disable-glib really drops the daemon.
patch_makefile_am() {
  local file="$BLUEZ_SRC/Makefile.am"

  grep -q 'cross-software: guard bluetoothd' "$file" && return 0

  python3 - "$file" <<'PY'
import sys

path = sys.argv[1]
with open(path, "r", encoding="utf-8") as handle:
    lines = handle.readlines()

marker = "# cross-software: guard bluetoothd\n"
if marker in lines:
    sys.exit(0)

# The daemon block starts at "builtin_modules =" and ends with the
# nodist_src_bluetoothd_SOURCES assignment. Everything in between belongs to
# bluetoothd, so wrapping the whole range keeps automake from complaining
# about variables without a program.
start = None
end = None
for index, line in enumerate(lines):
    if line.startswith("builtin_modules ="):
        start = index
    if line.startswith("nodist_src_bluetoothd_SOURCES ="):
        end = index
        break

if start is None or end is None:
    sys.exit("Makefile.am: bluetoothd block not found")

header = [
    marker,
    "# The daemon needs glib (src/log.c, src/backtrace.c, libshared-glib) and\n",
    "# dbus. Only build it when glib is enabled.\n",
    "if GLIB_ENABLED\n",
]
footer = ["endif\n"]

lines[start:start] = header
# The footer goes after the original end line, which shifted by len(header).
lines.insert(end + len(header) + 1, footer[0])

with open(path, "w", encoding="utf-8") as handle:
    handle.writelines(lines)
PY

  echo "patched Makefile.am to guard bluetoothd"
}

# src/libshared-glib.la is the glib-backed variant of the shared helpers
# (io-glib.c, mainloop-glib.c, timeout-glib.c). Its only consumers here were
# bluetoothd and the unit tests, both of which are already disabled, but
# automake still tries to build it because it is listed in
# noinst_LTLIBRARIES unconditionally. Split that declaration so only the
# mainloop variant stays, and guard the glib variant's definitions.
patch_makefile_am_libshared() {
  local file="$BLUEZ_SRC/Makefile.am"

  grep -q 'cross-software: guard libshared-glib' "$file" && return 0

  python3 - "$file" <<'PY'
import sys

path = sys.argv[1]
with open(path, "r", encoding="utf-8") as handle:
    text = handle.read()

marker = "# cross-software: guard libshared-glib"
if marker in text:
    sys.exit(0)

old_decl = "noinst_LTLIBRARIES += src/libshared-glib.la src/libshared-mainloop.la\n"
new_decl = (
    marker + "\n"
    "# libshared-mainloop is plain C and always built; libshared-glib needs\n"
    "# glib and is only used by the daemon and the unit tests.\n"
    "noinst_LTLIBRARIES += src/libshared-mainloop.la\n"
    "if GLIB_ENABLED\n"
    "noinst_LTLIBRARIES += src/libshared-glib.la\n"
    "endif\n"
)
if old_decl not in text:
    sys.exit("Makefile.am: libshared declaration not found")
text = text.replace(old_decl, new_decl, 1)

# The definitions span several continuation lines indented with tabs, so they
# are located by their assignment names rather than by matching the exact
# whitespace.
lines = text.splitlines(keepends=True)
start = None
end = None
for index, line in enumerate(lines):
    if line.startswith("src_libshared_glib_la_SOURCES = "):
        start = index
    if start is not None and line.startswith("src_libshared_glib_la_CFLAGS = "):
        end = index
        break

if start is None or end is None:
    sys.exit("Makefile.am: libshared-glib definitions not found")

lines.insert(start, "if GLIB_ENABLED\n")
# +1 accounts for the line just inserted.
lines.insert(end + 2, "endif\n")
text = "".join(lines)

with open(path, "w", encoding="utf-8") as handle:
    handle.write(text)
PY

  echo "patched Makefile.am to guard libshared-glib"
}

# src/shared/rap.c includes <glib.h> directly, so it cannot be part of
# shared_sources: that list feeds both libshared-glib and
# libshared-mainloop, and the mainloop variant is supposed to be glib free.
# rap is only consumed by unit/test-rap, which --disable-test already drops.
patch_makefile_am_rap() {
  local file="$BLUEZ_SRC/Makefile.am"

  grep -q 'cross-software: drop rap from shared_sources' "$file" && return 0

  python3 - "$file" <<'PY'
import sys

path = sys.argv[1]
with open(path, "r", encoding="utf-8") as handle:
    text = handle.read()

marker = "# cross-software: drop rap from shared_sources"
if marker in text:
    sys.exit(0)

# rap.h/rap.c/cs-types.h sit at the end of the shared_sources list.
old = "\t\t\tsrc/shared/rap.h src/shared/rap.c src/shared/cs-types.h\n"
if old not in text:
    sys.exit("Makefile.am: rap entry in shared_sources not found")

# The entry is the last one in the list, so the previous line still ends with
# a backslash. Drop that backslash along with the line to keep the list valid.
old_with_prev = None
lines = text.splitlines(keepends=True)
for index, line in enumerate(lines):
    if line == old:
        if index == 0 or not lines[index - 1].rstrip("\n").endswith("\\"):
            sys.exit("Makefile.am: unexpected rap entry position")
        lines[index - 1] = lines[index - 1].rstrip("\n").rstrip("\\").rstrip() + "\n"
        del lines[index]
        old_with_prev = True
        break

if not old_with_prev:
    sys.exit("Makefile.am: rap entry not removed")

lines.insert(0, marker + "\n")
with open(path, "w", encoding="utf-8") as handle:
    handle.writelines(lines)
PY

  echo "patched Makefile.am to drop rap from shared_sources"
}

# gdbus/ is bluez's glib-based D-Bus helper library. Its only consumers are
# bluetoothd and the unit tests, both already disabled, but automake still
# builds it because noinst_LTLIBRARIES lists it unconditionally.
patch_makefile_am_gdbus() {
  local file="$BLUEZ_SRC/Makefile.am"

  grep -q 'cross-software: guard gdbus' "$file" && return 0

  python3 - "$file" <<'PY'
import sys

path = sys.argv[1]
with open(path, "r", encoding="utf-8") as handle:
    text = handle.read()

marker = "# cross-software: guard gdbus"
if marker in text:
    sys.exit(0)

old_decl = "noinst_LTLIBRARIES += gdbus/libgdbus-internal.la\n"
new_decl = (
    marker + "\n"
    "# gdbus wraps glib's D-Bus support and is only used by the daemon and\n"
    "# the unit tests.\n"
    "if GLIB_ENABLED\n"
    "noinst_LTLIBRARIES += gdbus/libgdbus-internal.la\n"
    "endif\n"
)
if old_decl not in text:
    sys.exit("Makefile.am: gdbus declaration not found")
text = text.replace(old_decl, new_decl, 1)

# The definitions span continuation lines, so locate them by assignment name.
lines = text.splitlines(keepends=True)
start = None
for index, line in enumerate(lines):
    if line.startswith("gdbus_libgdbus_internal_la_SOURCES = "):
        start = index
        break
if start is None:
    sys.exit("Makefile.am: gdbus definitions not found")

# Consume the assignment and its continuation lines.
end = start
while end < len(lines) and lines[end].rstrip("\n").endswith("\\"):
    end += 1

lines.insert(start, "if GLIB_ENABLED\n")
lines.insert(end + 2, "endif\n")

with open(path, "w", encoding="utf-8") as handle:
    handle.writelines(lines)
PY

  echo "patched Makefile.am to guard gdbus"
}

patch_configure_ac
# Makefile.tools is included by Makefile.am, so it has to be edited *before*
# autoreconf runs: automake inlines its contents into Makefile.in, and editing
# it afterwards would have no effect on the generated build rules.
patch_makefile_tools
# The daemon block lives in Makefile.am itself and is guarded the same way.
patch_makefile_am
patch_makefile_am_libshared
patch_makefile_am_rap
patch_makefile_am_gdbus

# The shipped configure predates the patch, so it has to be regenerated.
for command in autoreconf automake autoconf libtoolize; do
  require_command "$command"
done
(
  cd "$BLUEZ_SRC"
  autoreconf -fi >/dev/null 2>&1 || autoreconf -fi
)

# Only the parts that do not need glib or dbus are kept: the GATT stack, the
# self-contained mainloop, libbluetooth.la and the command line tools.
CONFIGURE_FLAGS=(
  --build="$BUILD_TRIPLET"
  --host="$TARGET_TRIPLET"
  --prefix="$INSTALL_PREFIX"
  --disable-glib
  --disable-dbus
  --disable-systemd
  --disable-udev
  --disable-cups
  --disable-obex
  --disable-mesh
  --disable-midi
  --disable-nfc
  --disable-a2dp
  --disable-avrcp
  --disable-network
  --disable-hid
  --disable-hog
  --disable-bap
  --disable-bass
  --disable-mcp
  --disable-ccp
  --disable-vcp
  --disable-micp
  --disable-csip
  --disable-tmap
  --disable-gmap
  --disable-asha
  --disable-hfp
  --disable-monitor
  --disable-client
  --disable-datafiles
  --disable-backtrace
  --disable-test
  --disable-manpages
  --enable-library
  --enable-tools
  --enable-deprecated
  --with-dbusconfdir=/etc/dbus-1
  --with-dbussystembusdir=/usr/share/dbus-1/system-services
  --with-dbussessionbusdir=/usr/share/dbus-1/services
)

# The GATT tools and libbluetooth.la are plain C, but they still have to be
# linked the way the caller asked for. musl's dynamic loader only accepts PIE
# executables, and full RELRO faults in do_relocs before main() on kernels
# that map r-x segments read-only, so dynamic builds keep PIE and skip
# BIND_NOW.
if [[ "$LINKAGE" == static ]]; then
  CONFIGURE_LINK_FLAGS=(--enable-static --disable-shared)
  BLUEZ_LDFLAGS="$BLUEZ_LDFLAGS -static"
else
  CONFIGURE_LINK_FLAGS=(--disable-static --enable-shared)
  BLUEZ_CFLAGS="$BLUEZ_CFLAGS -fPIE"
  BLUEZ_LDFLAGS="$BLUEZ_LDFLAGS -pie -Wl,-z,relro"
fi

echo "software=$SOFTWARE_NAME"
echo "version=$BLUEZ_VERSION"
echo "target=$TARGET_TRIPLET"
echo "arch=$TARGET_ARCH"
echo "linkage=$LINKAGE"
echo "build=$BUILD_TRIPLET"
echo "cc=$CC"
echo "jobs=$JOBS"

(
  cd "$BLUEZ_SRC"

  # libtool consumes -static from LDFLAGS in --mode=link and drops it from the
  # real compiler invocation, so the tools come out dynamically linked even
  # though the library is static. A CCLD wrapper re-adds it at the point where
  # the actual link happens. The real compiler path is baked in because CC is
  # reassigned to the wrapper below.
  if [[ "$LINKAGE" == static ]]; then
    CCLD_WRAPPER="$BUILD_ROOT/ccld-static.sh"
    mkdir -p "$BUILD_ROOT"
    {
      printf '#!/bin/sh\n'
      printf 'exec "%s" -static "$@"\n' "$CC"
    } > "$CCLD_WRAPPER"
    chmod +x "$CCLD_WRAPPER"
    export CC="$CCLD_WRAPPER"
    export CCLD="$CCLD_WRAPPER"
  fi

  CFLAGS="$BLUEZ_CFLAGS" LDFLAGS="$BLUEZ_LDFLAGS" \
    ./configure "${CONFIGURE_FLAGS[@]}" "${CONFIGURE_LINK_FLAGS[@]}"

  make -j "$JOBS"
  make install
)

# A static build installs libbluetooth.a, a dynamic one libbluetooth.so.N,
# so accept either form.
BLUETOOTH_LIB=$(find "$INSTALL_PREFIX/lib" -maxdepth 1 \
  \( -name 'libbluetooth.so*' -o -name 'libbluetooth.a' \) -print -quit 2>/dev/null || true)
[[ -n "$BLUETOOTH_LIB" && -e "$BLUETOOTH_LIB" ]] \
  || die "libbluetooth was not installed under $INSTALL_PREFIX/lib"

# The GATT tools are the reason this build exists; make sure they landed.
for tool in btgatt-client btgatt-server; do
  [[ -x "$INSTALL_PREFIX/bin/$tool" ]] || die "$tool was not installed"
done

if [[ "${STRIP_BINARIES:-1}" == "1" ]]; then
  find "$INSTALL_PREFIX/bin" -maxdepth 1 -type f -perm -u+x \
    -exec "$STRIP" {} + 2>/dev/null || true
  find "$INSTALL_PREFIX/lib" -maxdepth 1 -type f -name '*.so*' \
    -exec "$STRIP" --strip-unneeded {} + 2>/dev/null || true
  # A static build only produces libbluetooth.a, which libtool archives with
  # debug info still attached; strip it so the package stays small.
  find "$INSTALL_PREFIX/lib" -maxdepth 1 -type f -name 'libbluetooth.a' \
    -exec "$STRIP" --strip-debug {} + 2>/dev/null || true
fi

cat > "$INSTALL_PREFIX/BUILD_INFO.txt" <<EOF
software=$SOFTWARE_NAME
version=$BLUEZ_VERSION
target=$TARGET_TRIPLET
arch=$TARGET_ARCH
linkage=$LINKAGE
build=$BUILD_TRIPLET
glib=disabled
dbus=disabled
library=$(basename "$BLUETOOTH_LIB")
tools=btgatt-client btgatt-server hciattach hciconfig hcitool rfcomm ciptool
cflags=$BLUEZ_CFLAGS
ldflags=$BLUEZ_LDFLAGS
EOF

write_output install_prefix "$INSTALL_PREFIX"
write_output bluetooth_lib "$BLUETOOTH_LIB"

echo "installed to $INSTALL_PREFIX"
