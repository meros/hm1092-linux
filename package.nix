# SPDX-License-Identifier: GPL-2.0-only
{
  lib,
  stdenv,
  kernel,
}:

# Himax HM1092 mono/NIR sensor driver, built out of tree against `kernel`.
#
# On its own this module is not enough: ipu-bridge has to know the HM1092 ACPI
# HID before the sensor is given a CSI-2 endpoint. See nix/ipu-bridge.nix.

stdenv.mkDerivation {
  pname = "hm1092";
  version = import ./nix/version.nix;

  src = ./src;

  hardeningDisable = [ "pic" ];
  nativeBuildInputs = kernel.moduleBuildDependencies;

  makeFlags = [
    "KDIR=${kernel.dev}/lib/modules/${kernel.modDirVersion}/build"
    "INSTALL_MOD_PATH=${placeholder "out"}"
  ];

  installPhase = ''
    runHook preInstall
    # commonMakeFlags carry the signing rule (nixpkgs writes hm1092.ko.cer through it); the
    # module tree build fails without that certificate.
    make -C ${kernel.dev}/lib/modules/${kernel.modDirVersion}/build \
      ${lib.escapeShellArgs (kernel.commonMakeFlags or [ ])} \
      M=$PWD INSTALL_MOD_PATH=$out INSTALL_MOD_DIR=updates modules_install
    runHook postInstall
  '';

  meta = {
    description = "Himax HM1092 mono/NIR (Windows Hello IR) sensor driver";
    homepage = "https://github.com/meros/hm1092-linux";
    license = lib.licenses.gpl2Only;
    platforms = lib.platforms.linux;
    broken = kernel.kernelOlder "6.18";
  };
}
