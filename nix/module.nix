{ config, lib, pkgs, ... }:

let
  cfg = config.hardware.hm1092;
  inherit (lib) mkEnableOption mkIf mkOption types;
in
{
  options.hardware.hm1092 = {
    enable = mkEnableOption ''
      the Himax HM1092 mono/NIR sensor, the Windows Hello IR camera found
      behind the Intel IPU6/IPU7 on machines such as the ThinkPad X9-14
    '';

    patchIpuBridge = mkOption {
      type = types.bool;
      default = true;
      description = ''
        Shadow the in-tree ipu-bridge with a build that lists HM1092 in its
        sensor table. Without it the sensor is never given a CSI-2 endpoint
        and the driver never probes, so turning this off only makes sense
        once the entry has landed in your kernel.
      '';
    };

    captureTool = mkOption {
      type = types.bool;
      default = true;
      description = "Install hm1092-capture.";
    };

    illuminator = mkOption {
      type = types.bool;
      default = true;
      description = ''
        Load i2c-dev so userspace can drive the LM3643 IR emitter. The module
        has an IR bandpass filter, so without the illuminator frames are close
        to black under ordinary LED room lighting. No in-kernel driver claims
        the LM3643 yet; hm1092-capture pokes it directly over i2c.
      '';
    };
  };

  config = mkIf cfg.enable {
    boot.extraModulePackages =
      [ (config.boot.kernelPackages.callPackage ../package.nix { }) ]
      ++ lib.optional cfg.patchIpuBridge
        (config.boot.kernelPackages.callPackage ./ipu-bridge.nix { });

    boot.kernelModules = [ "hm1092" ] ++ lib.optional cfg.illuminator "i2c-dev";

    environment.systemPackages =
      lib.optional cfg.captureTool (pkgs.callPackage ./capture.nix { });
  };
}
