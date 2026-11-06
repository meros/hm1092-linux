# SPDX-License-Identifier: GPL-2.0-only
{
  lib,
  stdenv,
  kernel,
}:

# ipu-bridge with the HM1092 added to its sensor table and, on kernels 7.3 and
# newer, a DMI quirk that marks the ThinkPad X9-14's IR module as physically
# inverted. The patches are in ../patches.
#
# ipu-bridge translates the ACPI SSDB tables into the fwnode graph that binds a
# sensor to an IPU CSI-2 port. Its supported-sensor list is a static array, so a
# sensor missing from it never gets an endpoint and never probes, no matter what
# drivers are loaded.
#
# Built from the running kernel's own source and installed into updates/, which
# depmod prefers over kernel/. This deliberately shadows the in-tree module
# rather than patching the kernel, so no kernel rebuild is needed.
#
# It must be the module present at boot; it cannot be swapped on a live system.
# ipu_bridge_init() leaks its struct ipu_bridge on the success path and never
# unregisters the software nodes it creates, and those nodes' property arrays
# point into the module's .rodata. Unloading it leaves dangling swnodes behind,
# and the next sensor probe oopses in fwnode_property_read_int_array().

stdenv.mkDerivation {
  pname = "ipu-bridge-hm1092";
  version = kernel.version;

  src = kernel.src;

  # 0001 adds the HM1092 sensor-table entry and applies to every kernel that has
  # ipu-bridge with a sorted table (checked on 6.18, 6.19, 7.0 to 7.3). 0002, the
  # ThinkPad X9-14 rotation quirk, needs the DMI table and the walk over every
  # matching entry that arrived in 7.3; on older kernels it is skipped and the
  # IR camera is reported as not rotated. 0003 (SSDB debug print) is optional
  # and not applied here.
  patches = [
    ../patches/0001-media-ipu-bridge-Add-the-Himax-HM1092-ACPI-HID.patch
  ]
  ++ lib.optional (lib.versionAtLeast kernel.version "7.3") ../patches/0002-media-ipu-bridge-Mark-the-ThinkPad-X9-14-HM1092-as-upside-down.patch;

  # The source is the whole kernel tree; only the one file gets built.
  postPatch = ''
    mkdir -p "$NIX_BUILD_TOP/build"
    cp drivers/media/pci/intel/ipu-bridge.c "$NIX_BUILD_TOP/build/"
    cd "$NIX_BUILD_TOP/build"
    cat > Makefile <<'MAKEFILE'
    obj-m += ipu-bridge.o
    MAKEFILE
    sed -i 's/^    //' Makefile
  '';

  hardeningDisable = [ "pic" ];
  nativeBuildInputs = kernel.moduleBuildDependencies;

  buildPhase = ''
    runHook preBuild
    make -C ${kernel.dev}/lib/modules/${kernel.modDirVersion}/build \
      M=$PWD modules
    runHook postBuild
  '';

  installPhase = ''
    runHook preInstall
    # commonMakeFlags carry nixpkgs' signing rule, which writes the .ko.cer the module tree needs.
    make -C ${kernel.dev}/lib/modules/${kernel.modDirVersion}/build \
      ${lib.escapeShellArgs (kernel.commonMakeFlags or [ ])} \
      M=$PWD INSTALL_MOD_PATH=$out INSTALL_MOD_DIR=updates modules_install
    runHook postInstall
  '';

  meta = {
    description = "Intel IPU sensor bridge, with Himax HM1092 support";
    homepage = "https://github.com/meros/hm1092-linux";
    license = lib.licenses.gpl2Only;
    platforms = [ "x86_64-linux" ];
  };
}
