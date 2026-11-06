# SPDX-License-Identifier: GPL-2.0-only
{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.hardware.hm1092;
  inherit (lib)
    mkEnableOption
    mkIf
    mkOption
    types
    ;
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
        sensor table (patches/0001) and, on kernel 7.3 and newer, reports the
        ThinkPad X9-14's IR camera as rotated 180 degrees (patches/0002).
        Without the entry the sensor is never given a CSI-2 endpoint and the
        driver never probes, so turning this off only makes sense once the
        entry has landed in your kernel.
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
          Always publish the frame rotated 180 degrees. Left off, the relay
          follows the rotation control of the sensor driver and rotates when
          it reads 180. That control says 180 for the ThinkPad X9-14 on kernel
          7.3 and newer with patchIpuBridge on (patches/0002); on older kernels
          ipu-bridge has no quirk for it, the control reads 0, and this option
          is what rotates the frame. Worth getting right: dlib's face detector
          is not rotation invariant, so an upside-down frame simply finds no
          face.
        '';
      };

      torch = mkOption {
        type = types.ints.between 0 127;
        default = 40;
        description = ''
          LM3643 torch brightness. 40 is what Intel's Windows driver uses
          (IRFlashLedIntensity in hm1092.inf). Higher wears the emitter and
          buys little; it runs continuous rather than strobed for now.

          This is a compatibility value, not a measured safety limit. The
          emitter is near-infrared, so it is invisible and triggers no blink
          reflex. Do not raise it without a meter.
        '';
      };

      width = mkOption {
        type = types.ints.positive;
        default = 1296;
        description = "Sensor width to configure and publish.";
      };

      height = mkOption {
        type = types.ints.positive;
        default = 736;
        description = "Sensor height to configure and publish.";
      };

      maxIlluminationMs = mkOption {
        type = types.ints.positive;
        default = 8000;
        description = ''
          Hard cap on a single continuous emitter burst. The relay drops the
          source and darkens the LED when a burst reaches this, regardless of
          whether a consumer is still attached. A face-unlock attempt that
          needs more than eight seconds of illumination has already failed.
        '';
      };

      dutyWindowSeconds = mkOption {
        type = types.ints.positive;
        default = 60;
        description = ''
          Rolling window for the emitter duty limit, measured on
          CLOCK_BOOTTIME so a suspend cannot hide time from it.
        '';
      };

      dutyFraction = mkOption {
        type = types.numbers.between 0.0 1.0;
        default = 0.5;
        description = ''
          Fraction of dutyWindowSeconds the emitter may be lit. Reaching it
          forces a cooldown during which the relay publishes black rather than
          relighting. Bounds exposure when something upstream attaches a
          consumer in a loop.
        '';
      };

      control = mkOption {
        type = types.bool;
        default = true;
        description = ''
          Open the root-only control socket at /run/hm1092/control. Through it
          the face verifier can send a face box to meter on, ask for an unlit
          prewarm before a consumer arrives, and set a per-frame emitter
          pattern. Nothing on it can put a frame on the sink. Every published
          frame carries a 16-byte tag in row 0 (see the relay's docstring)
          saying whether it was lit, dark or mixed.
        '';
      };

      lingerMs = mkOption {
        type = types.ints.unsigned;
        default = 0;
        description = ''
          Keep the sensor streaming, unlit, this long after the last consumer
          leaves, so a retry skips sensor power-up and stream-on. The emitter
          goes dark the moment the consumer leaves either way.
        '';
      };

      prewarmMaxMs = mkOption {
        type = types.ints.unsigned;
        default = 3000;
        description = "Longest unlit prewarm a control message may ask for.";
      };

      analogueGain = mkOption {
        type = types.nullOr (types.ints.between 0 240);
        default = null;
        example = 64;
        description = ''
          Sensor analogue gain, set once when the relay starts (the driver
          default is 32). A lit face at laptop distance reads about 100 of
          1023 raw counts at the default, so the 8-bit stretch does the work;
          more analogue gain puts that range into the sensor instead. Does not
          touch the emitter. null leaves the driver default.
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
    boot.extraModulePackages = [
      (config.boot.kernelPackages.callPackage ../package.nix { })
    ]
    ++ lib.optional cfg.patchIpuBridge (config.boot.kernelPackages.callPackage ./ipu-bridge.nix { });

    boot.kernelModules = [ "hm1092" ] ++ lib.optional cfg.illuminator "i2c-dev";

    environment.systemPackages = lib.optional cfg.captureTool (pkgs.callPackage ./capture.nix { });

    # The sink is group-owned rather than world-readable; see the `group`
    # option. udev sets it on every re-creation of the node.
    services.udev.extraRules = mkIf cfg.relay.enable ''
      KERNEL=="${baseNameOf cfg.relay.sink}", MODE="0660", GROUP="${cfg.relay.group}"
    '';

    systemd.services.hm1092-relay = mkIf cfg.relay.enable {
      description = "HM1092 IR camera -> ${cfg.relay.sink} (grayscale, illuminated on demand)";
      wantedBy = [ "multi-user.target" ];
      after = [ "modprobe@v4l2loopback.service" ];

      # Restarting must never be rate-limited into giving up. If this unit
      # stays down the sink node has no producer, and a node with no producer
      # is a node something else can claim; see the trust model in the relay.
      startLimitIntervalSec = 0;

      serviceConfig =
        let
          relay = pkgs.callPackage ./relay.nix { };
          capture = pkgs.callPackage ./capture.nix { };
          # The relay records the bus it resolved; this reads it back. Do NOT
          # "helpfully" sweep every /dev/i2c-* instead: address 0x63 is not
          # unique to the LM3643, and writing a standby value to whatever else
          # answers there on another bus is a good way to break an unrelated
          # device. If the bus is unknown there is nothing safe to do.
          torchOff = pkgs.writeShellScript "hm1092-torch-off" ''
            bus_file=/run/hm1092/i2c-bus
            [ -r "$bus_file" ] || exit 0
            bus=$(cat "$bus_file" 2>/dev/null) || exit 0
            case "$bus" in
              "" | *[!0-9]*) exit 0 ;;
            esac
            [ -e "/dev/i2c-$bus" ] || exit 0
            ${relay}/bin/hm1092-torch --bus "$bus" off >/dev/null 2>&1 || true
            exit 0
          '';
        in
        {
          # notify, so anything ordered after this unit starts only once the
          # sink is actually claimed and primed. With Type=simple the window
          # between fork and the first sink.write() is a window in which the
          # node has no producer.
          Type = "notify";
          NotifyAccess = "main";

          Restart = "always";
          RestartSec = 3;

          # Sandboxing that does not touch device access. There is no
          # PrivateDevices, DeviceAllow or ProtectClock here on purpose, for
          # the reason given above ExecStart. ProtectSystem is "full" rather
          # than "strict" because the start script creates /run/hm1092. The
          # unit still runs as root: the capture node, /dev/media* and the
          # i2c bus are all root or group-video devices. Not yet tried on the
          # hardware: if the relay does not come up after a rebuild, drop
          # these first.
          NoNewPrivileges = true;
          ProtectSystem = "full";
          ProtectHome = true;
          PrivateTmp = true;
          ProtectKernelTunables = true;
          ProtectKernelModules = true;
          ProtectKernelLogs = true;
          ProtectControlGroups = true;
          ProtectHostname = true;
          RestrictSUIDSGID = true;
          RestrictRealtime = true;
          RestrictNamespaces = true;
          LockPersonality = true;
          SystemCallArchitectures = "native";
          # The relay speaks only to the control socket and to sd_notify.
          RestrictAddressFamilies = [ "AF_UNIX" ];

          # The relay's select loop wakes at least every 200 ms, so a clean
          # stop takes well under a second. Two seconds is generous; going
          # higher only delays the SIGKILL that leaves the emitter lit.
          TimeoutStopSec = 2;

          # Force standby before starting and after stopping. The start-side
          # call is the one that earns its keep: if the previous instance was
          # SIGKILLed its `finally` never ran, and the torch is still on.
          ExecStartPre = [ torchOff ];
          ExecStopPost = [ torchOff ];

          # No DeviceAllow here on purpose. Listing anything turns on device
          # whitelisting for the unit, and this needs three different classes:
          # /dev/i2c-* for the illuminator, char-video4linux (major 81) for the
          # capture and loopback nodes, and /dev/media* — which is a *separate*
          # dynamic major (243 here), not part of char-video4linux. A list that
          # looks complete silently blocks media-ctl, and the service then loops
          # forever failing to resolve the graph.
          ExecStart = pkgs.writeShellScript "hm1092-relay-start" ''
            set -euo pipefail

            # hm1092-capture --configure-only walks the media graph, enables
            # the sensor -> CSI-2 -> capture links, sets the formats and prints
            # the node, geometry and i2c bus as KEY=VALUE. Resolved at start
            # rather than hardcoded: node numbers shift whenever another V4L2
            # device registers first (plugging in a USB webcam moved this from
            # video8 to video10), and the i2c bus moves with probe order.
            conf=""
            for _ in $(seq 1 60); do
              if conf=$(${capture}/bin/hm1092-capture --configure-only \
                          -W ${toString cfg.relay.width} \
                          -H ${toString cfg.relay.height} 2>/dev/null); then
                [ -n "$conf" ] && break
              fi
              conf=""
              sleep 1
            done

            if [ -z "$conf" ]; then
              echo "hm1092-relay: no hm1092 capture node in any media graph" >&2
              exit 1
            fi

            HM1092_NODE=""; HM1092_I2C_BUS=""; HM1092_SUBDEV=""
            eval "$conf"

            if [ -z "$HM1092_NODE" ]; then
              echo "hm1092-relay: capture node not reported" >&2
              exit 1
            fi
            if [ -z "$HM1092_I2C_BUS" ]; then
              echo "hm1092-relay: i2c bus not derivable; refusing to start" >&2
              echo "hm1092-relay: without it the emitter cannot be turned off" >&2
              exit 1
            fi

            # Record the bus before streaming, so ExecStopPost can darken the
            # emitter without re-walking the media graph.
            mkdir -p /run/hm1092
            printf '%s' "$HM1092_I2C_BUS" > /run/hm1092/i2c-bus

            echo "hm1092-relay: source $HM1092_NODE -> sink ${cfg.relay.sink}" \
                 "(i2c-$HM1092_I2C_BUS)"

            exec ${relay}/bin/hm1092-relay \
              -i "$HM1092_NODE" -o ${cfg.relay.sink} \
              -W ${toString cfg.relay.width} \
              -H ${toString cfg.relay.height} \
              --i2c-bus "$HM1092_I2C_BUS" \
              --torch ${toString cfg.relay.torch} \
              --max-illumination-ms ${toString cfg.relay.maxIlluminationMs} \
              --duty-window-s ${toString cfg.relay.dutyWindowSeconds} \
              --duty-fraction ${toString cfg.relay.dutyFraction} \
              ${lib.optionalString cfg.relay.rotate180 "--rotate180"} \
              ${lib.optionalString cfg.relay.control "--control /run/hm1092/control"} \
              --linger-ms ${toString cfg.relay.lingerMs} \
              --prewarm-max-ms ${toString cfg.relay.prewarmMaxMs} \
              ''${HM1092_SUBDEV:+--subdev "$HM1092_SUBDEV"} \
              ${lib.optionalString (
                cfg.relay.analogueGain != null
              ) "--analogue-gain ${toString cfg.relay.analogueGain}"}
          '';
        };
    };
  };
}
