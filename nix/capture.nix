# SPDX-License-Identifier: GPL-2.0-only
{
  lib,
  stdenv,
  makeWrapper,
  python3,
  v4l-utils,
  i2c-tools,
}:

# hm1092-capture: configure the media graph, pulse the IR illuminator, grab a
# frame, write a PNG. Standard library only; the external tools are wrapped in.

stdenv.mkDerivation {
  pname = "hm1092-capture";
  version = import ./version.nix;

  src = ../tools;

  nativeBuildInputs = [ makeWrapper ];
  buildInputs = [ python3 ];

  dontBuild = true;

  installPhase = ''
    runHook preInstall
    install -Dm755 hm1092-capture $out/bin/hm1092-capture
    # lm3643.py sits next to the script because the script adds its
    # own directory to sys.path. Shipping one copy per tool would
    # reintroduce exactly the drift this module was made to end.
    install -Dm644 lm3643.py $out/bin/lm3643.py
    patchShebangs $out/bin/hm1092-capture
    wrapProgram $out/bin/hm1092-capture \
      --prefix PATH : ${
        lib.makeBinPath [
          v4l-utils
          i2c-tools
        ]
      }
    runHook postInstall
  '';

  meta = {
    description = "Capture a still from the HM1092 IR camera";
    homepage = "https://github.com/meros/hm1092-linux";
    license = lib.licenses.gpl2Only;
    platforms = lib.platforms.linux;
    mainProgram = "hm1092-capture";
  };
}
