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

          # Built against nixpkgs' default kernel, mostly so `nix flake check`
          # compiles the driver. Real systems get it from nixosModules.default,
          # which builds against the kernel actually in use.
          hm1092 = pkgs.linuxPackages.callPackage ./package.nix { };
          ipu-bridge-hm1092 = pkgs.linuxPackages.callPackage ./nix/ipu-bridge.nix { };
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
        in
        {
          capture = self.packages.${system}.hm1092-capture;
          driver = self.packages.${system}.hm1092;
          relay = self.packages.${system}.hm1092-relay;

          # The emitter caps are the one thing here whose regression is a
          # physical hazard rather than a broken feature, so they gate the
          # build. No hardware needed: the i2c writes and the clock are both
          # substituted.
          emitter-safety = pkgs.runCommand "hm1092-emitter-safety" { } ''
            cp -r ${./tools} tools
            cp -r ${./tests} tests
            ${pkgs.python3}/bin/python3 tests/test_lm3643.py
            touch $out
          '';

          # The 10->8 bit mapping. Not a hazard like the emitter caps, but a
          # silent one: a scale chosen badly leaves the emitter lit, the
          # sensor exposed and the face plainly visible in the raw data while
          # everything downstream concludes the camera cannot see.
          autoscale = pkgs.runCommand "hm1092-autoscale" { } ''
            cp -r ${./tools} tools
            cp -r ${./tests} tests
            ${pkgs.python3.withPackages (ps: [ ps.numpy ])}/bin/python3 tests/test_autoscale.py
            touch $out
          '';
        }
      );

      formatter = forAllSystems (system: (pkgsFor system).nixfmt-tree);
    };
}
