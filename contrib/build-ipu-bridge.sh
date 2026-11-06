#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-2.0-only
#
# Build ipu-bridge.ko with the HM1092 added to its sensor table, for the kernel
# you are running (or any kernel you have a build tree for), and install it
# into updates/, where depmod prefers it over the in-tree module.
#
# DKMS builds hm1092.ko but cannot build this one: it has no kernel source to
# take ipu-bridge.c from. Run this after every kernel update that replaces the
# kernel, then reboot (ipu-bridge cannot be swapped on a live system, see the
# README).
#
#   contrib/build-ipu-bridge.sh                    # fetch ipu-bridge.c for $(uname -r), build, install
#   contrib/build-ipu-bridge.sh --no-install       # build only; the .ko is left in ./build-ipu-bridge/
#   contrib/build-ipu-bridge.sh --src ~/linux      # use ipu-bridge.c from a kernel source tree
#   contrib/build-ipu-bridge.sh --kdir /path/to/build --release 7.3.1
#   contrib/build-ipu-bridge.sh --sign key.priv cert.der   # sign for Secure Boot
#
# Needs: bash, patch, make, a C compiler, the kernel headers/build tree of the
# target kernel, and curl (unless --src is given). Installing needs root.
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
patches=$here/../patches
tree_path=drivers/media/pci/intel/ipu-bridge.c

release=$(uname -r)
kdir=
src=
install=1
sign_key=
sign_cert=
out=./build-ipu-bridge

usage() { sed -n '4,/^set -e/p' "$0" | sed 's/^# \{0,1\}//; /^set -e/d'; }

while [ $# -gt 0 ]; do
  case $1 in
    --src) src=$2; shift 2 ;;
    --kdir) kdir=$2; shift 2 ;;
    --release) release=$2; shift 2 ;;
    --out) out=$2; shift 2 ;;
    --no-install) install=0; shift ;;
    --sign) sign_key=$2; sign_cert=$3; shift 3 ;;
    -h | --help) usage; exit 0 ;;
    *) echo "unknown argument: $1" >&2; usage >&2; exit 2 ;;
  esac
done

kdir=${kdir:-/lib/modules/$release/build}
[ -d "$kdir" ] || { echo "no kernel build tree at $kdir (install your distro's kernel headers package)" >&2; exit 1; }

# 7.3.1-arch1-1 -> 7.3.1; 6.18.0-rc1 -> 6.18; 6.18.0 -> 6.18 (mainline tags drop the .0).
base=$(printf '%s' "$release" | sed -E 's/^([0-9]+\.[0-9]+(\.[0-9]+)?).*/\1/; s/\.0$//')
major_minor=$(printf '%s' "$base" | cut -d. -f1,2)

at_least() { [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | head -n1)" = "$2" ]; }

if ! at_least "$major_minor" 6.18; then
  echo "kernel $release is older than 6.18; the hm1092 driver does not build there" >&2
  exit 1
fi

work=$out/tree
rm -rf "$out"
mkdir -p "$work/$(dirname "$tree_path")"

if [ -n "$src" ]; then
  cp "$src/$tree_path" "$work/$tree_path"
else
  # One file from the mainline tree at the matching tag. Distribution kernels
  # carry their own changes to this file now and then; if the patches below do
  # not apply, pass --src with your distribution's kernel source.
  url="https://git.kernel.org/pub/scm/linux/kernel/git/stable/linux.git/plain/$tree_path?h=v$base"
  echo "fetching $url"
  curl -fsSL "$url" -o "$work/$tree_path"
fi

apply() {
  echo "applying $(basename "$1")"
  patch -d "$work" -p1 --dry-run -s < "$1" > /dev/null || {
    echo "$(basename "$1") does not apply to this ipu-bridge.c" >&2
    echo "(an entry for HM1092 may already be there, or the file differs from mainline)" >&2
    exit 1
  }
  patch -d "$work" -p1 -s < "$1"
}

apply "$patches"/0001-*.patch
# The rotation quirk needs the DMI table and the matching loop of Linux 7.3.
if at_least "$major_minor" 7.3; then
  apply "$patches"/0002-*.patch
else
  echo "kernel $major_minor has no per-sensor DMI rotation table (needs 7.3): the X9-14's IR"
  echo "camera will report rotation 0; pass --rotate180 to hm1092-capture / hm1092-relay"
fi

build=$out/build
mkdir -p "$build"
cp "$work/$tree_path" "$build/"
echo 'obj-m += ipu-bridge.o' > "$build/Makefile"
make -C "$kdir" M="$(cd "$build" && pwd)" modules

ko=$build/ipu-bridge.ko
echo "built $ko"

if [ -n "$sign_key" ]; then
  "$kdir/scripts/sign-file" sha256 "$sign_key" "$sign_cert" "$ko"
  echo "signed $ko"
fi

if [ "$install" = 1 ]; then
  dest=/lib/modules/$release/updates
  echo "installing into $dest (needs root)"
  install -D -m 0644 "$ko" "$dest/ipu-bridge.ko"
  depmod -a "$release"
  echo "done. Reboot: ipu-bridge cannot be replaced on a running system."
  [ -n "$sign_key" ] || echo "If Secure Boot is on the module has to be signed (--sign), see the README."
fi
