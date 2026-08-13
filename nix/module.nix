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

    relay = {
      enable = mkEnableOption ''
        hm1092-relay: republish the sensor as an 8-bit grayscale v4l2loopback
        node, lighting the IR illuminator only while a consumer is attached.
        Needed by anything that reads the camera through OpenCV (howdy among
        them), because the ISYS node hands out SGRBG10 and OpenCV wants GRAY8
      '';

      sink = mkOption {
        type = types.str;
        example = "/dev/video45";
        description = ''
          v4l2loopback node to publish on. This module does not allocate it:
          v4l2loopback takes its device list in a single modprobe line, so the
          node has to come from wherever the rest of the system's loopbacks are
          declared. The relay holds the OUTPUT side open for its whole
          lifetime, so nothing else can claim it.
        '';
      };

      group = mkOption {
        type = types.str;
        default = "video";
        example = "howdy";
        description = ''
          Group owning the sink node. Leave this at "video" only if you do not
          authenticate against the camera. Anything that can open the OUTPUT
          side can inject frames, and injected frames are a face-unlock bypass
          needing neither a photo nor physical access, so an authentication
          sensor wants a group holding just the accounts allowed to use it.
        '';
      };

      rotate180 = mkOption {
        type = types.bool;
        default = false;
        description = ''
          Publish the frame rotated 180 degrees, for modules mounted inverted
          (the ThinkPad X9-14's is; ipu-bridge reports it through the DMI quirk
          in patches/, but V4L2 has no auto-rotation). Worth getting right:
          dlib's face detector is not rotation invariant, so an upside-down
          frame simply finds no face.
        '';
      };

      torch = mkOption {
        type = types.ints.between 0 127;
        default = 40;
        description = ''
          LM3643 torch brightness. 40 is what Intel's Windows driver uses
          (IRFlashLedIntensity in hm1092.inf). Higher wears the emitter and
          buys little; it runs continuous rather than strobed for now.
        '';
      };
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

    # The sink is group-owned rather than world-readable; see the `group`
    # option. udev sets it on every re-creation of the node.
    services.udev.extraRules = mkIf cfg.relay.enable ''
      KERNEL=="${baseNameOf cfg.relay.sink}", MODE="0660", GROUP="${cfg.relay.group}"
    '';

    systemd.services.hm1092-relay = mkIf cfg.relay.enable {
      description = "HM1092 IR camera -> ${cfg.relay.sink} (grayscale, illuminated on demand)";
      wantedBy = [ "multi-user.target" ];
      after = [ "modprobe@v4l2loopback.service" ];

      serviceConfig = {
        Type = "simple";
        Restart = "on-failure";
        RestartSec = 3;
        # No DeviceAllow here on purpose. Listing anything turns on device
        # whitelisting for the unit, and this needs three different classes:
        # /dev/i2c-* for the illuminator, char-video4linux (major 81) for the
        # capture and loopback nodes, and /dev/media* — which is a *separate*
        # dynamic major (243 here), not part of char-video4linux. A list that
        # looks complete silently blocks media-ctl, and the service then loops
        # forever failing to resolve the graph.
        ExecStart =
          let
            relay = pkgs.callPackage ./relay.nix { };
            capture = pkgs.callPackage ./capture.nix { };
          in
          pkgs.writeShellScript "hm1092-relay-start" ''
            set -euo pipefail

            # hm1092-capture --configure-only walks the media graph, enables
            # the sensor -> CSI-2 -> capture links, sets the formats and prints
            # the capture node. Resolved at start rather than hardcoded: node
            # numbers shift whenever another V4L2 device registers first
            # (plugging in a USB webcam moved this from video8 to video10).
            src=""
            for _ in $(seq 1 60); do
              if src=$(${capture}/bin/hm1092-capture --configure-only 2>/dev/null); then
                [ -n "$src" ] && break
              fi
              src=""
              sleep 1
            done

            if [ -z "$src" ]; then
              echo "hm1092-relay: no hm1092 capture node in any media graph" >&2
              exit 1
            fi
            echo "hm1092-relay: source $src -> sink ${cfg.relay.sink}"

            exec ${relay}/bin/hm1092-relay \
              -i "$src" -o ${cfg.relay.sink} \
              --torch ${toString cfg.relay.torch} \
              ${lib.optionalString cfg.relay.rotate180 "--rotate180"}
          '';
      };
    };
  };
}
