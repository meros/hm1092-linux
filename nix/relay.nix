# SPDX-License-Identifier: GPL-2.0-only
{
  lib,
  python3,
}:

# hm1092-relay: hold a v4l2loopback node as its sole producer, light the IR
# illuminator while a consumer is attached, and republish the sensor's SGRBG10
# as GRAY8 so ordinary V4L2 consumers (OpenCV, and through it howdy) can read
# it.
#
# Unlike hm1092-capture this is not standard-library-only: it needs numpy for
# the 10-to-8 bit conversion (953k pixels per frame will not survive a Python
# loop at 30 fps) and linuxpy for the OUTPUT-side CLIENT_USAGE events that tell
# it when to light the lamp.

python3.pkgs.buildPythonApplication {
  pname = "hm1092-relay";
  version = import ./version.nix;
  format = "other";

  src = ../tools;

  propagatedBuildInputs = with python3.pkgs; [
    numpy
    linuxpy
  ];

  dontBuild = true;

  installPhase = ''
    runHook preInstall
    install -Dm755 hm1092-relay $out/bin/hm1092-relay
    # lm3643.py sits next to the script because the script adds its
    # own directory to sys.path. Shipping one copy per tool would
    # reintroduce exactly the drift this module was made to end.
    install -Dm644 lm3643.py $out/bin/lm3643.py

    # Standalone emitter control, so the unit can force standby before it
    # starts and after it stops without loading the relay. The start-side call
    # is the one that matters: if the previous instance died to SIGKILL the
    # torch is still lit, and nothing else will turn it off.
    {
      echo '#!${python3.interpreter}'
      cat lm3643.py
    } > $out/bin/hm1092-torch
    chmod 755 $out/bin/hm1092-torch
    runHook postInstall
  '';

  meta = {
    description = "Publish the HM1092 IR camera as a grayscale v4l2loopback node";
    homepage = "https://github.com/meros/hm1092-linux";
    license = lib.licenses.gpl2Only;
    platforms = lib.platforms.linux;
    mainProgram = "hm1092-relay";
  };
}
