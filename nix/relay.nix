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
  version = "0.1.0";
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
