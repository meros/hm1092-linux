# Changelog

Format after [Keep a Changelog](https://keepachangelog.com/en/1.1.0/). The
version is `PACKAGE_VERSION` in `dkms.conf`.

## [Unreleased]

### Added

- `hm1092-capture` lights the emitter through the kernel's LED class device
  (`<sensor>::ir_flood_led`, registered by int3472 on Dell boards) when there is
  one, instead of an LM3643 over i2c, with the same caps
  (`lm3643.LedClassIlluminator`). `--list` reports the illuminator.

### Changed

- `hm1092-capture` runs without root when the user can already read and write
  the media device, the capture node and the sensor subdev (a seat ACL or the
  video group); the illuminator then stays off unless it is writable too.

## [0.1.0] - 2026-11-06

First tagged version. The driver, the tools and the Nix module existed before
this; this release adds the packaging and documentation around them.

### Added

- `BUILD_EXCLUSIVE_KERNEL` in `dkms.conf` and a Makefile error: the driver needs
  Linux 6.18 or newer, because of `devm_v4l2_sensor_clk_get()`.
- `patches/0001` to `0003`, replacing the single `ipu-bridge-hm1092.patch`
  (which did not apply with the `patch -p4` the README gave, and no longer
  carried the sensor-table line). `0001` adds the HM1092 HID and applies to
  Linux 6.18 and newer; `0002` is the X9-14 rotation quirk for 7.3 and newer;
  `0003` is an optional SSDB debug print. `nix/ipu-bridge.nix` applies the
  patches instead of editing the file with `sed`.
- The driver reports the sensor's orientation and rotation controls from the
  firmware (`v4l2_fwnode_device_parse`). `hm1092-capture` and `hm1092-relay`
  follow `camera_sensor_rotation`; `--rotate180` still forces the flip.
- `contrib/`: `build-ipu-bridge.sh` for non-Nix systems, an example systemd unit,
  start script, defaults file, udev rule and modules-load file for the relay.
- CI (`.github/workflows/ci.yml`): builds the driver against two kernels, runs
  checkpatch and the offline tests. `nix flake check` has the same checks.
- Issue template, `CONTRIBUTING.md`, this file, `docs/UPSTREAMING.md`.
- A Safety section in the README: the emitter's limits are software only.
- `SPDX-License-Identifier: GPL-2.0-only` on every source file, `MODULE_AUTHOR`.

### Changed

- `set_fmt` on the active state returns `-EBUSY` while streaming.
- The reported crop of the 648x368 mode is the full 1296x736 array, which is what
  its vendor table reads.
- The "chip detected" message is `dev_dbg`, not `dev_info`.
- `package.nix` is marked broken before 6.18, not 6.17 (6.17 lacks
  `devm_v4l2_sensor_clk_get()`).
- The relay's systemd unit is sandboxed (`NoNewPrivileges`, `ProtectSystem=full`,
  `ProtectKernel*` and others). Not yet run on hardware.
- `hm1092-capture` uses `mkstemp` and removes its scratch file on every path.
- README: minimum kernel, Secure Boot, install and uninstall, how to report a bug,
  and a table that separates what was measured from what was assumed. The old
  claim that nothing in it was guessed is gone.

### Removed

- The unused 648x368 @ 60 register table (it differs from the 30 fps table only
  in frame length) and the unused `<linux/unaligned.h>` include.
- References to a sleep hook, `verify_live.py` and `faced` as if they were part
  of this repository; they are marked as not shipped.

### Not verified on hardware

Built and unit-tested only: the fwnode rotation and orientation controls and the
tools that read them, the `-EBUSY` in `set_fmt`, the crop change, the relay unit
hardening, everything in `contrib/` except `build-ipu-bridge.sh` (run against
NixOS's 7.3.1 headers, not installed), and the DKMS recipe.

[Unreleased]: https://github.com/meros/hm1092-linux/compare/v0.1.0...HEAD
[0.1.0]: https://github.com/meros/hm1092-linux/releases/tag/v0.1.0
