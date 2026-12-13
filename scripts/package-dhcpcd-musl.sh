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

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd "$SCRIPT_DIR/.." && pwd)

TARGET=${TARGET:-x86_64-linux-musl}
LINK_TYPE=${LINK_TYPE:-static}
DHCPCD_VERSION=${DHCPCD_VERSION:-10.5.0}

BUILD_BASE="$REPO_ROOT/build/dhcpcd-${DHCPCD_VERSION}-${TARGET}-musl-${LINK_TYPE}"
INSTALL_DIR="$BUILD_BASE/install"
PACKAGE_DIR="$BUILD_BASE/package"

[[ -d "$INSTALL_DIR" ]] || die "install directory not found: $INSTALL_DIR"

echo "Creating package structure..."
rm -rf "$PACKAGE_DIR"
mkdir -p "$PACKAGE_DIR"

# Copy main binary
echo "Copying dhcpcd binary..."
mkdir -p "$PACKAGE_DIR/usr/sbin"
cp -a "$INSTALL_DIR/usr/sbin/dhcpcd" "$PACKAGE_DIR/usr/sbin/" 2>/dev/null || true

# Copy hooks
echo "Copying dhcpcd hooks..."
mkdir -p "$PACKAGE_DIR/usr/libexec/dhcpcd-hooks"
cp -a "$INSTALL_DIR/usr/libexec/dhcpcd-hooks/"* "$PACKAGE_DIR/usr/libexec/dhcpcd-hooks/" 2>/dev/null || true

# Copy configuration files
echo "Copying configuration files..."
mkdir -p "$PACKAGE_DIR/etc"
cp -a "$INSTALL_DIR/etc/dhcpcd.conf" "$PACKAGE_DIR/etc/" 2>/dev/null || true

# Copy library files (if any)
if [[ -d "$INSTALL_DIR/usr/lib" ]]; then
  echo "Copying libraries..."
  mkdir -p "$PACKAGE_DIR/usr/lib"
  cp -a "$INSTALL_DIR/usr/lib/dhcpcd/"* "$PACKAGE_DIR/usr/lib/" 2>/dev/null || true
fi

# Generate build info
echo "Generating build info..."
cat > "$PACKAGE_DIR/BUILD_INFO.txt" <<EOF
DHCPCD Version: ${DHCPCD_VERSION}
Target: ${TARGET}
Link Type: ${LINK_TYPE}
Build Date: $(date -u +"%Y-%m-%d %H:%M:%S UTC")
Toolchain: musl-gcc
EOF

cd "$PACKAGE_DIR"

# Generate file list
echo "Generating file list..."
find . -type f -o -type l | sort > FILELIST.txt

# Generate directory tree
echo "Generating directory tree..."
if command -v tree >/dev/null 2>&1; then
  tree -a -L 3 > TREE.txt
else
  find . -print | sed -e 's;[^/]*/;|____;g;s;____|; |;g' > TREE.txt
fi

ARCHIVE_NAME="dhcpcd-${DHCPCD_VERSION}-${TARGET}-${LINK_TYPE}.tar.gz"
ARCHIVE_PATH="$REPO_ROOT/$ARCHIVE_NAME"

echo "Creating archive: ${ARCHIVE_NAME}..."
tar czf "$ARCHIVE_PATH" -C "$PACKAGE_DIR" .

ARCHIVE_SIZE=$(du -h "$ARCHIVE_PATH" | cut -f1)
echo "Package created: ${ARCHIVE_NAME} (${ARCHIVE_SIZE})"

write_output "archive_name" "$ARCHIVE_NAME"
write_output "archive_path" "$ARCHIVE_PATH"
write_output "archive_size" "$ARCHIVE_SIZE"
