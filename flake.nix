# SPDX-License-Identifier: GPL-2.0-only
{
  description = "Himax HM1092 (Windows Hello IR camera) driver for Linux";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";
  };

  outputs =
    { self, nixpkgs }:
    let
      forAllSystems = nixpkgs.lib.genAttrs [ "x86_64-linux" ];
      pkgsFor = system: import nixpkgs { inherit system; };
    in
    {
      # The kernel modules are not in the overlay: they have to be built
      # against a specific kernel, which only the NixOS module knows. The
      # overlay carries the userspace tool.
      overlays.default = final: prev: {
        hm1092-capture = final.callPackage ./nix/capture.nix { };
        hm1092-relay = final.callPackage ./nix/relay.nix { };
      };

      packages = forAllSystems (
        system:
        let
          pkgs = pkgsFor system;
        in
        {
          default = pkgs.callPackage ./nix/capture.nix { };
          hm1092-capture = pkgs.callPackage ./nix/capture.nix { };
          hm1092-relay = pkgs.callPackage ./nix/relay.nix { };

          # Built against nixpkgs' default kernel (a 6.18 LTS, the oldest the
          # driver supports) and against the newest one, mostly so `nix flake
          # check` compiles the driver on both. Real systems get it from
          # nixosModules.default, which builds against the kernel actually in
          # use.
          hm1092 = pkgs.linuxPackages.callPackage ./package.nix { };
          hm1092-latest = pkgs.linuxPackages_latest.callPackage ./package.nix { };
          ipu-bridge-hm1092 = pkgs.linuxPackages.callPackage ./nix/ipu-bridge.nix { };
          ipu-bridge-hm1092-latest = pkgs.linuxPackages_latest.callPackage ./nix/ipu-bridge.nix { };
        }
      );

      nixosModules.default = import ./nix/module.nix;
      nixosModules.hm1092 = import ./nix/module.nix;

      devShells = forAllSystems (
        system:
        let
          pkgs = pkgsFor system;
        in
        {
          default = pkgs.mkShell {
            packages = with pkgs; [
              v4l-utils
              i2c-tools
              python3
              acpica-tools
              p7zip
              innoextract
            ];
          };
        }
      );

      checks = forAllSystems (
        system:
        let
          pkgs = pkgsFor system;
          # numpy for the relay's conversion code; linuxpy is stubbed by the
          # tests, so they need no v4l2 device, but it is here for the day one
          # of them imports it for real.
          testPython = pkgs.python3.withPackages (ps: [
            ps.numpy
            ps.linuxpy
          ]);
          # The tests are run the way the README says: `python3 -I`.
          pyTest =
            name: file:
            pkgs.runCommand "hm1092-${name}" { } ''
              cp -r ${./tools} tools
              cp -r ${./tests} tests
              ${testPython}/bin/python3 -I tests/${file}
              touch $out
            '';
          # checkpatch.pl comes out of the kernel source the driver is built
          # against. --no-tree because this is not a kernel tree; the 0 errors
          # and 0 warnings bar is the one linux-media applies.
          checkpatch =
            kernel:
            pkgs.runCommand "hm1092-checkpatch" { nativeBuildInputs = [ pkgs.perl ]; } ''
              tar -xf ${kernel.src} --strip-components=2 --wildcards \
                '*/scripts/checkpatch.pl' '*/scripts/spelling.txt' '*/scripts/const_structs.checkpatch'
              for f in ${./src/hm1092.c} ${./src/hm1092_regs.h}; do
                perl checkpatch.pl --no-tree --strict --file "$f"
              done
              touch $out
            '';
        in
        {
          capture = self.packages.${system}.hm1092-capture;
          driver = self.packages.${system}.hm1092;
          driver-latest = self.packages.${system}.hm1092-latest;
          ipu-bridge = self.packages.${system}.ipu-bridge-hm1092;
          ipu-bridge-latest = self.packages.${system}.ipu-bridge-hm1092-latest;
          relay = self.packages.${system}.hm1092-relay;

          checkpatch = checkpatch pkgs.linuxPackages_latest.kernel;

          # The emitter caps are the one thing here whose regression is a
          # physical hazard rather than a broken feature, so they gate the
          # build. No hardware needed: the i2c writes and the clock are both
          # substituted.
          emitter-safety = pyTest "emitter-safety" "test_lm3643.py";
          # The same caps through the LED class backend, and the lookup that
          # picks the sensor's own flood LED.
          led-class = pyTest "led-class" "test_ledclass.py";

          # The 10->8 bit mapping. Not a hazard like the emitter caps, but a
          # silent one: a scale chosen badly leaves the emitter lit, the
          # sensor exposed and the face plainly visible in the raw data while
          # everything downstream concludes the camera cannot see.
          autoscale = pyTest "autoscale" "test_autoscale.py";

          # The relay's control-socket parser, its per-frame emitter schedule
          # and the frame tag. A mixed frame tagged pure would hand a
          # liveness check a frame that is neither lit nor dark.
          schedule = pyTest "schedule" "test_schedule.py";

          # An upside-down frame finds no face, so the rotation choice is
          # pinned too.
          rotation = pyTest "rotation" "test_rotation.py";
        }
      );

      formatter = forAllSystems (system: (pkgsFor system).nixfmt-tree);
    };
}
