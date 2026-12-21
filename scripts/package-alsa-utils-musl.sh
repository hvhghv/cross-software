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

SOFTWARE_NAME=${SOFTWARE_NAME:-alsa-utils}
ALSA_UTILS_VERSION=${ALSA_UTILS_VERSION:-1.2.13}
TARGET_TRIPLET=${TARGET_TRIPLET:?TARGET_TRIPLET is required}
LINKAGE=${LINKAGE:-static}
INSTALL_PREFIX=${INSTALL_PREFIX:?INSTALL_PREFIX is required}
DIST_DIR=${DIST_DIR:-"$REPO_ROOT/dist"}
PACKAGE_NAME=${PACKAGE_NAME:-"$SOFTWARE_NAME-$ALSA_UTILS_VERSION-$TARGET_TRIPLET-$LINKAGE"}

[[ -d "$INSTALL_PREFIX" ]] || die "install prefix not found: $INSTALL_PREFIX"
[[ -x "$INSTALL_PREFIX/sbin/alsactl" ]] \
  || die "missing alsactl binary: $INSTALL_PREFIX/sbin/alsactl"
[[ -x "$INSTALL_PREFIX/bin/amixer" ]] \
  || die "missing amixer binary: $INSTALL_PREFIX/bin/amixer"

PACKAGE_ROOT="$DIST_DIR/$PACKAGE_NAME"
PACKAGE_FILE="$DIST_DIR/$PACKAGE_NAME.tar.gz"

rm -rf "$PACKAGE_ROOT" "$PACKAGE_FILE" "$PACKAGE_FILE.sha256"
mkdir -p "$DIST_DIR" "$PACKAGE_ROOT"

cp -a "$INSTALL_PREFIX/." "$PACKAGE_ROOT/"

cat >> "$PACKAGE_ROOT/BUILD_INFO.txt" <<EOF
package=$PACKAGE_NAME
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
