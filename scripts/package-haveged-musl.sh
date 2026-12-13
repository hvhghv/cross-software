#!/usr/bin/env bash
set -euo pipefail

die() {
  echo "error: $*" >&2
  exit 1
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
LINKAGE=${LINKAGE:-static}
INSTALL_PREFIX=${INSTALL_PREFIX:?INSTALL_PREFIX is required}
DIST_DIR=${DIST_DIR:-"$REPO_ROOT/dist"}
PACKAGE_NAME=${PACKAGE_NAME:-"$SOFTWARE_NAME-$HAVEGED_VERSION-$TARGET_TRIPLET-$LINKAGE"}

[[ -d "$INSTALL_PREFIX" ]] || die "install prefix not found: $INSTALL_PREFIX"
[[ -x "$INSTALL_PREFIX/sbin/haveged" ]] || die "missing haveged binary: $INSTALL_PREFIX/sbin/haveged"

PACKAGE_ROOT="$DIST_DIR/$PACKAGE_NAME"
PACKAGE_FILE="$DIST_DIR/$PACKAGE_NAME.tar.gz"

rm -rf "$PACKAGE_ROOT" "$PACKAGE_FILE" "$PACKAGE_FILE.sha256"
mkdir -p "$DIST_DIR" "$PACKAGE_ROOT"

cp -a "$INSTALL_PREFIX/." "$PACKAGE_ROOT/"

# haveged is useless without something to start it: the whole point is to have
# entropy available before dropbear generates host keys. Unlike the dropbear
# overlay, which only adds convenience, this init script is required for the
# package to do anything, so it ships inside the archive. The layout mirrors
# the target filesystem root, so unpacking onto / installs it directly.
HAVEGED_ETC_DIR=${HAVEGED_ETC_DIR:-"$REPO_ROOT/etc/haveged"}
if [[ -d "$HAVEGED_ETC_DIR" ]]; then
  mkdir -p "$PACKAGE_ROOT/etc"
  cp -a "$HAVEGED_ETC_DIR/." "$PACKAGE_ROOT/etc/"
  # Keep the scripts executable regardless of how the repo was checked out.
  while IFS= read -r script; do
    chmod 0755 "$script"
  done < <(find "$PACKAGE_ROOT/etc/init.d" -type f -name '[SK][0-9][0-9]*' 2>/dev/null || true)
else
  die "haveged etc overlay not found: $HAVEGED_ETC_DIR"
fi

cat >> "$PACKAGE_ROOT/BUILD_INFO.txt" <<EOF
package=$PACKAGE_NAME
etc_overlay=etc/init.d/S10haveged
created_utc=$(date -u +%Y-%m-%dT%H:%M:%SZ)
EOF

tar -czf "$PACKAGE_FILE" -C "$DIST_DIR" "$PACKAGE_NAME"
(
  cd "$DIST_DIR"
  sha256sum "$(basename "$PACKAGE_FILE")" > "$(basename "$PACKAGE_FILE").sha256"
)
rm -rf "$PACKAGE_ROOT"

write_output package_file "$PACKAGE_FILE"
write_output checksum_file "$PACKAGE_FILE.sha256"

echo "package=$PACKAGE_FILE"
