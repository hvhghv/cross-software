#!/usr/bin/env bash

set -euo pipefail

# Registers a qemu-user-static binfmt_misc handler so that target-architecture
# ELF binaries can be executed directly from the x86_64 runner. Native
# toolchain builds need this: cc1, as, ld and friends are target binaries.
#
# Ubuntu runners do not enable systemd-binfmt, and the qemu-user-static
# package only drops the binaries in /usr/bin, so nothing is registered until
# we ask update-binfmts to do it.

if [[ $# -ne 1 ]]; then
  echo "usage: $0 <qemu-<arch>-static>" >&2
  exit 2
fi

QEMU_BIN=$1
case "$QEMU_BIN" in
  qemu-arm-static)
    BINFMT_NAME=qemu-arm
    MAGIC='\x7fELF\x01\x01\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x02\x00\x28\x00'
    MASK='\xff\xff\xff\xff\xff\xff\xff\x00\xff\xff\xff\xff\xff\xff\xff\xff\xfe\xff\xff\xff'
    ;;
  qemu-aarch64-static)
    BINFMT_NAME=qemu-aarch64
    MAGIC='\x7fELF\x02\x01\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x02\x00\xb7\x00'
    MASK='\xff\xff\xff\xff\xff\xff\xff\x00\xff\xff\xff\xff\xff\xff\xff\xff\xfe\xff\xff\xff'
    ;;
  qemu-riscv64-static)
    BINFMT_NAME=qemu-riscv64
    MAGIC='\x7fELF\x02\x01\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x02\x00\xf3\x00'
    MASK='\xff\xff\xff\xff\xff\xff\xff\x00\xff\xff\xff\xff\xff\xff\xff\xff\xfe\xff\xff\xff'
    ;;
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

echo "registering $BINFMT_NAME -> $QEMU_PATH"

# binfmt_misc must be mounted before update-binfmts can write to it.
sudo mkdir -p /proc/sys/fs/binfmt_misc
if ! mountpoint -q /proc/sys/fs/binfmt_misc; then
  sudo mount -t binfmt_misc binfmt_misc /proc/sys/fs/binfmt_misc
fi

sudo update-binfmts --enable "$BINFMT_NAME" 2>/dev/null || true
if ! sudo update-binfmts --install "$BINFMT_NAME" "$QEMU_PATH" \
  --magic "$MAGIC" --mask "$MASK" --offset 0 --credentials yes --preserve no
then
  # Already installed from a previous run in the same job: re-point it.
  sudo update-binfmts --remove "$BINFMT_NAME" "$QEMU_PATH" 2>/dev/null || true
  sudo update-binfmts --install "$BINFMT_NAME" "$QEMU_PATH" \
    --magic "$MAGIC" --mask "$MASK" --offset 0 --credentials yes --preserve no
fi
sudo update-binfmts --enable "$BINFMT_NAME"

# update-binfmts writes a config file; the kernel entry only appears once the
# handler is registered, so wait for it instead of assuming it is immediate.
for _ in $(seq 1 20); do
  if [[ -e "/proc/sys/fs/binfmt_misc/$BINFMT_NAME" ]]; then
    break
  fi
  sleep 0.5
done

if [[ ! -e "/proc/sys/fs/binfmt_misc/$BINFMT_NAME" ]]; then
  echo "error: $BINFMT_NAME did not appear in /proc/sys/fs/binfmt_misc" >&2
  ls -l /proc/sys/fs/binfmt_misc/ >&2 || true
  exit 1
fi

if [[ "$(cat "/proc/sys/fs/binfmt_misc/$BINFMT_NAME" | head -n 1)" != "enabled" ]]; then
  echo "error: $BINFMT_NAME is registered but not enabled" >&2
  cat "/proc/sys/fs/binfmt_misc/$BINFMT_NAME" >&2 || true
  exit 1
fi

echo "$BINFMT_NAME is enabled"
cat "/proc/sys/fs/binfmt_misc/$BINFMT_NAME"
