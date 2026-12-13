#!/usr/bin/env bash

set -euo pipefail

# Registers a qemu-user-static binfmt_misc handler so that target-architecture
# ELF binaries can be executed directly from the x86_64 runner. Native
# toolchain builds need this: cc1, as, ld and friends are target binaries.
#
# On Ubuntu runners qemu-user-static ships a binfmt config file, so the format
# is usually already installed but not enabled (systemd-binfmt is not running).
# In that case update-binfmts --install fails with "binary format already
# installed by qemu-user-static", so we enable the existing entry instead of
# replacing it.

if [[ $# -ne 1 ]]; then
  echo "usage: $0 <qemu-<arch>-static>" >&2
  exit 2
fi

QEMU_BIN=$1
case "$QEMU_BIN" in
  qemu-arm-static) BINFMT_NAME=qemu-arm ;;
  qemu-aarch64-static) BINFMT_NAME=qemu-aarch64 ;;
  qemu-riscv64-static) BINFMT_NAME=qemu-riscv64 ;;
  *)
    echo "error: unsupported QEMU binary: $QEMU_BIN" >&2
    exit 2
    ;;
esac

QEMU_PATH=$(command -v "$QEMU_BIN" || true)
if [[ -z "$QEMU_PATH" ]]; then
  echo "error: $QEMU_BIN not found in PATH" >&2
  exit 1
fi

REGISTRATION=/proc/sys/fs/binfmt_misc/$BINFMT_NAME

echo "configuring $BINFMT_NAME -> $QEMU_PATH"

# binfmt_misc must be mounted before anything can be registered or enabled.
sudo mkdir -p /proc/sys/fs/binfmt_misc
if ! mountpoint -q /proc/sys/fs/binfmt_misc; then
  sudo mount -t binfmt_misc binfmt_misc /proc/sys/fs/binfmt_misc
fi

# update-binfmts --enable only flips the enabled flag of an existing format.
if sudo update-binfmts --enable "$BINFMT_NAME" 2>/dev/null \
  && [[ -e "$REGISTRATION" ]]; then
  echo "$BINFMT_NAME was already installed; enabled it"
else
  # No format yet: register one that points at the static QEMU binary.
  case "$BINFMT_NAME" in
    qemu-arm)
      MAGIC='\x7fELF\x01\x01\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x02\x00\x28\x00'
      ;;
    qemu-aarch64)
      MAGIC='\x7fELF\x02\x01\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x02\x00\xb7\x00'
      ;;
    qemu-riscv64)
      MAGIC='\x7fELF\x02\x01\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x02\x00\xf3\x00'
      ;;
  esac
  MASK='\xff\xff\xff\xff\xff\xff\xff\x00\xff\xff\xff\xff\xff\xff\xff\xff\xfe\xff\xff\xff'

  sudo update-binfmts --install "$BINFMT_NAME" "$QEMU_PATH" \
    --magic "$MAGIC" --mask "$MASK" --offset 0 --credentials yes --preserve no
  sudo update-binfmts --enable "$BINFMT_NAME"
fi

# The kernel entry appears once the handler is registered; wait for it.
for _ in $(seq 1 20); do
  [[ -e "$REGISTRATION" ]] && break
  sleep 0.5
done

if [[ ! -e "$REGISTRATION" ]]; then
  echo "error: $BINFMT_NAME did not appear in /proc/sys/fs/binfmt_misc" >&2
  ls -l /proc/sys/fs/binfmt_misc/ >&2 || true
  exit 1
fi

if [[ "$(head -n 1 "$REGISTRATION")" != "enabled" ]]; then
  echo "error: $BINFMT_NAME is registered but not enabled" >&2
  cat "$REGISTRATION" >&2 || true
  exit 1
fi

echo "$BINFMT_NAME is enabled"
cat "$REGISTRATION"

# Target binaries that are dynamically linked against musl resolve their
# interpreter from an absolute path (/lib/ld-musl-<arch>.so.1). During a native
# toolchain build binutils and gcc run freshly built target tools, so that
# loader has to exist on the build machine. Install it from the cross sysroot
# when the caller provides one.
if [[ -n "${QEMU_SYSROOT:-}" ]]; then
  loader=$(find "$QEMU_SYSROOT/lib" -maxdepth 1 -name 'ld-musl-*.so.1' -print -quit 2>/dev/null || true)
  if [[ -n "$loader" ]]; then
    loader_name=$(basename "$loader")
    target_path="/lib/$loader_name"
    if [[ ! -e "$target_path" ]]; then
      sudo mkdir -p /lib
      # Copy the real libc.so and point the loader name at it, matching how the
      # packaged toolchain lays it out.
      sudo cp -L "$loader" "/lib/libc.so"
      sudo ln -sfn libc.so "$target_path"
      echo "installed $target_path -> libc.so from $loader"
    else
      echo "$target_path already present"
    fi
  else
    echo "warning: no ld-musl-*.so.1 found in $QEMU_SYSROOT/lib" >&2
  fi
fi
