{
  lib,
  stdenv,
  kernel,
}:

# ipu-bridge with the HM1092 added to its sensor table, plus a DMI quirk that
# marks the ThinkPad X9-14's IR module as physically inverted.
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

  patches = [ ../patches/ipu-bridge-hm1092.patch ];

  # The source is the whole kernel tree; only the one file gets built.
  postPatch = ''
    # The sensor-table line is added here and not in the patch: the table's neighbours
    # differ between kernels (7.3 added a HIMX1092 entry), a patch hunk anchored on them
    # fails, and the line after the opening brace always exists.
    sed -i 's|^static const struct ipu_sensor_config ipu_supported_sensors\[\] = {$|&\n\tIPU_SENSOR_CONFIG("HM1092", 1, 180480000),|' \
      drivers/media/pci/intel/ipu-bridge.c
    grep -q 'IPU_SENSOR_CONFIG("HM1092"' drivers/media/pci/intel/ipu-bridge.c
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
