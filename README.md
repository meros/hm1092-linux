# hm1092-linux

A Linux driver for the **Himax HM1092**, the monochrome near-infrared sensor
behind the Windows Hello face-unlock camera on Intel IPU6/IPU7 laptops. As of
Linux 7.3 there is no sensor driver for this part in mainline, in
`intel/ipu6-drivers` or in `intel/ipu7-drivers`: the sensor enumerates as an ACPI
device, sits there unclaimed, and produces nothing. (Mainline `ipu-bridge`
gained an entry for it in 7.3, which is only half of what is needed; see
[docs/UPSTREAMING.md](docs/UPSTREAMING.md).)

Developed on a **Lenovo ThinkPad X9-14 Gen 1** (Lunar Lake, IPU7), the only
machine it has been tried on. Built against Linux 6.18.60 and 7.3.1; an earlier
build of the driver is loaded on that machine's 7.3.1 kernel at the time of
writing.

**Needs Linux 6.18 or newer.** The driver uses `devm_v4l2_sensor_clk_get()`,
which first appeared in 6.18 (checked: it is absent from 6.17). Older kernels
fail at build time with a message saying so, and DKMS skips them.

## What you get

| | |
|---|---|
| `hm1092` | v4l2 subdev driver: 1296x736 @ 30 and 648x368 @ 30, RAW10 mono (reported as SGRBG10), exposure / analogue + digital gain / vblank / test pattern, orientation and rotation as the firmware reports them |
| `ipu-bridge` patches | the HM1092 sensor-table entry (kernels 6.18 and newer), and a DMI quirk for the X9-14's inverted module (kernel 7.3 and newer) |
| `hm1092-capture` | one command from cold hardware to a PNG, illuminator included |
| `hm1092-relay` | publishes the sensor as an 8-bit grayscale v4l2loopback node so OpenCV consumers (howdy, face unlock) can read it, lighting the emitter only while something is attached |
| NixOS module | `hardware.hm1092.enable = true;` |
| DKMS | for the sensor driver on everyone else; the bridge patch has a helper script, see below |

Not done yet: no in-kernel driver for the **LM3643** IR emitter, so nothing
strobes it per-frame. `hm1092-capture` and `hm1092-relay` drive it in torch
mode over i2c while they are capturing. See [Illuminator](#illuminator) and
[Safety](#safety).

### Face unlock

```nix
hardware.hm1092 = {
  enable = true;
  relay = {
    enable = true;
    sink = "/dev/video45";   # a v4l2loopback node you allocate
    group = "howdy";         # not "video" — see below
    rotate180 = true;        # only if the kernel does not report the rotation, see below
  };
};
```

Point howdy's `device_path` at the sink and enrol. Two things to get right:

- **Re-enrol.** Face models are wavelength-specific; anything trained against a
  visible-light camera will not match an IR frame.
- **Group.** Whoever can open the sink's OUTPUT side can inject frames, and an
  injected frame is a face-unlock bypass needing neither a photo nor physical
  access. Give the node a group holding only the accounts allowed to
  authenticate, not `video`.

dlib's detector is not rotation invariant: upside down it finds no face at all
rather than a worse one. The relay and `hm1092-capture` read the sensor's
rotation control (`camera_sensor_rotation`) and flip the frame when it says 180.
The driver fills that control from the rotation `ipu-bridge` reports, and
ipu-bridge reports 180 for the X9-14's IR camera only with the DMI quirk
(`patches/0002`, kernel 7.3 or newer). On an older kernel the control reads 0 for
an inverted module, and you pass `--rotate180` (NixOS: `relay.rotate180 = true`)
to force the flip. The decision logic is covered by `tests/test_rotation.py`; the
control path through the kernel has not been run on the hardware.

## Quick start — NixOS

```nix
{
  inputs.hm1092.url = "github:meros/hm1092-linux";

  outputs = { nixpkgs, hm1092, ... }: {
    nixosConfigurations.laptop = nixpkgs.lib.nixosSystem {
      modules = [
        hm1092.nixosModules.default
        { hardware.hm1092.enable = true; }
      ];
    };
  };
}
```

Rebuild and **reboot** — see [ipu-bridge is boot-only](#ipu-bridge-is-boot-only).
Then:

```console
$ hm1092-capture --list
media device : /dev/media0
sensor       : hm1092 2-0024  (/dev/v4l-subdev5)
receiver     : Intel IPU7 CSI2 1
capture      : Intel IPU7 ISYS Capture 8  (/dev/video8)
i2c bus      : 2

$ sudo hm1092-capture -o face.png --exposure 796 --gain 240
captured 14 frames, 10-bit levels 8..771 -> face.png
```

Options worth knowing:

| flag | |
|---|---|
| `--no-torch` | leave the illuminator off (expect a near-black frame) |
| `--torch-brightness N` | LM3643 torch level, 0-127, default 40; a LED class illuminator always runs at level 1 |
| `--no-rotate` / `--rotate180` | never / always flip the frame; default follows the driver's rotation control and flips if it is not there |
| `--raw` | no autoscaling, straight 10-to-8 bit truncation |
| `--keep-raw PATH` | also keep the undecoded capture |

## Quick start — any distro

Needs Linux 6.18 or newer, the kernel headers for it, `make` and a C compiler.
There are two kernel modules to install, and they differ in how:

1. `hm1092.ko`, the sensor driver: built from this repository, installed with
   `make` or DKMS.
2. `ipu-bridge.ko`, which must learn the sensor's ACPI HID or the driver never
   probes: your kernel's own module, rebuilt with the patches in `patches/`.

### 1. The sensor driver

Directly:

```console
$ make -C src
$ sudo make -C src install        # into updates/, then depmod
```

Or with DKMS, so it survives kernel updates:

```console
$ sudo mkdir -p /usr/src/hm1092-0.1.0
$ sudo cp -r src dkms.conf /usr/src/hm1092-0.1.0/
$ sudo dkms add -m hm1092 -v 0.1.0
$ sudo dkms install -m hm1092 -v 0.1.0
```

DKMS reads the version from `dkms.conf` (`PACKAGE_VERSION`), which is the one
place it is written; keep the directory name in step with it. To remove it again:

```console
$ sudo dkms remove -m hm1092 -v 0.1.0 --all
$ sudo rm -r /usr/src/hm1092-0.1.0
```

and for the plain install, `sudo rm /lib/modules/$(uname -r)/updates/hm1092.ko*`
followed by `sudo depmod -a`. The DKMS recipe has not been run by the author
(DKMS is not packaged for NixOS); the `make -C src KDIR=...` command it runs has.

To load it at boot, and to get `i2c-dev` for the illuminator:
`sudo install -m644 contrib/modules-load.conf /etc/modules-load.d/hm1092.conf`.

### 2. The ipu-bridge patch

The patches are in `patches/`:

| patch | what | kernels |
|---|---|---|
| `0001` | adds `IPU_SENSOR_CONFIG("HM1092", 1, 180480000)` to the sensor table | 6.18 and newer |
| `0002` | marks the X9-14's (21QA, 21QB) IR camera as upside down | 7.3 and newer (needs the DMI table and the walk over every matching entry) |
| `0003` | optional: logs each sensor's SSDB fields at debug level | 6.18 and newer |

On 6.18 to 7.2, apply `0001` only; the IR camera is then reported as not rotated,
see above. Each patch was checked to apply (`patch --dry-run`) to unmodified
`ipu-bridge.c` of 6.18.60 and 7.3.1, and `0001` and `0003` also to v6.19, v7.0,
v7.1 and v7.2; `0002` was written against 7.3 and fails on every older tree.

The easiest way is the helper, which fetches the one file for your kernel from
`git.kernel.org`, applies the patches that fit, builds against your headers and
installs into `updates/`, where `depmod` prefers it over the in-tree copy:

```console
$ contrib/build-ipu-bridge.sh --no-install     # build only, look at it first
$ sudo contrib/build-ipu-bridge.sh             # build and install
$ sudo reboot
```

Re-run it after every kernel update that replaces the kernel (DKMS cannot do
this one: it has no kernel source to take `ipu-bridge.c` from). It fetches
mainline's file for your version; a distribution kernel that changed
`ipu-bridge.c` may not take the patches, in which case use `--src` with your
distribution's source tree. It has been run end to end (fetch, patch, build, not
install) only against NixOS's 7.3.1 headers.

By hand, from a kernel source tree (`-p1`), or on a lone copy of the file (`-p5`,
which strips `a/drivers/media/pci/intel/`):

```console
$ patch -d /usr/src/linux -p1 < patches/0001-*.patch           # a whole tree: rebuild your kernel
$ mkdir build && cp ipu-bridge.c build/                          # or: a lone copy
$ patch -d build -p5 < patches/0001-media-ipu-bridge-Add-the-Himax-HM1092-ACPI-HID.patch
$ echo 'obj-m += ipu-bridge.o' > build/Makefile
$ make -C /lib/modules/$(uname -r)/build M=$PWD/build modules
$ sudo install -D build/ipu-bridge.ko /lib/modules/$(uname -r)/updates/ipu-bridge.ko
$ sudo depmod -a && sudo reboot
```

To undo: `sudo rm /lib/modules/$(uname -r)/updates/ipu-bridge.ko`, `sudo depmod -a`,
reboot.

### Secure Boot

With Secure Boot on (`mokutil --sb-state`), the kernel refuses unsigned modules,
and both `hm1092.ko` and the rebuilt `ipu-bridge.ko` are unsigned unless you sign
them. The author has not tried this; the usual route is:

- **DKMS 3.0 and newer** signs with a key pair under `/var/lib/dkms/`
  (`mok.key`, `mok.pub`) if one exists; Debian and Ubuntu create one at first
  install, other distributions may need you to create it and name it in
  `/etc/dkms/framework.conf` (`mok_signing_key`, `mok_certificate`).
- Enrol the public part once: `sudo mokutil --import /var/lib/dkms/mok.pub`, reboot,
  and confirm in the MOK manager that appears before the boot menu.
- Sign `ipu-bridge.ko` yourself, with the same pair:
  `contrib/build-ipu-bridge.sh --sign /var/lib/dkms/mok.key /var/lib/dkms/mok.pub`
  (the script wants the certificate in the form `sign-file` takes; convert with
  `openssl x509 -in mok.pub -outform DER` if yours is PEM).

NixOS is not covered: this flake does not sign its modules.

### Check your ACPI HID and the kernel log

If nothing shows up after a reboot, find out which of the three links is missing:

```console
$ ls /sys/bus/acpi/devices | grep -iE 'HM1092|HIMX1092'   # the sensor, by the HID the firmware reports
HM1092:00
$ ls /sys/bus/i2c/devices | grep -iE 'HM1092|HIMX1092'    # its i2c client
i2c-HM1092:00
$ ls /sys/bus/i2c/drivers/hm1092                          # the driver, bound to it
$ dmesg | grep -iE 'hm1092|himx1092|ipu|v4l2|media'
$ sudo cat /sys/kernel/debug/devices_deferred             # a probe waiting for the bridge
```

- **No ACPI device:** this is not the machine's IR sensor, or the firmware calls
  it something else. Open an issue with the output of `ls /sys/bus/acpi/devices`.
- **ACPI device but no driver bound, and `waiting for fwnode graph endpoint` in
  `devices_deferred`:** `ipu-bridge` does not know the HID. The patch adds
  `HM1092`. If yours reports `HIMX1092` (reported on some Dell machines),
  kernels before 7.3 need that string in the patch instead, and 7.3 and later
  already have it. The driver itself matches both.
- **`no matching link frequencies found`:** the firmware reports a link frequency
  other than 180 480 000 Hz. The mainline bridge entry also lists 180 000 000 Hz
  for a 24 MHz clock (reported for ASUS machines); this driver has the register
  set for the 19.2 MHz clock only, and has not been tried with the other.
- **`chip id mismatch`:** the chip answers, but is not an HM1092 (it reads
  0x1091 here; 0x1092 is accepted too).
- **Probe worked:** there is no log line on success (it is `dev_dbg`). Check
  `ls /sys/bus/i2c/drivers/hm1092/` for the bound device and run
  `hm1092-capture --list`.

For the SSDB values the firmware gives the bridge (link, lanes, MCLK, degree),
apply `patches/0003` and boot with `dyndbg="file ipu-bridge.c +p"` on the kernel
command line.

### Reporting a bug

Open an issue from the template. It asks for: kernel (`uname -a`), laptop model
(`cat /sys/class/dmi/id/{sys_vendor,product_name,product_version,board_name}`),
the ACPI HID (above), `dmesg | grep -iE 'hm1092|ipu|v4l2'` from a boot with the
modules installed, `hm1092-capture --list`, and whether you installed the
bridge patch. Do not post a captured face image you would not want public.

The tools need `python3` (the capture tool uses the standard library only; the
relay also needs `numpy` and `linuxpy`), `v4l-utils` and `i2c-tools`. The relay
as a service for non-Nix systems is in `contrib/`: a unit, a start script that
resolves the media graph the way the NixOS module does, a udev rule that puts the
node in a dedicated group, and a defaults file. It follows the NixOS unit and has
not been run on hardware.

## Safety

The IR emitter is driven from userspace and **its safety limits are software
only**. This is a near-infrared LED: invisible, with no blink reflex.

- The LM3643 is run in **torch mode**, which has no hardware timeout. The author
  has not tested what happens if the host stops while the LED is lit; nothing on
  the hardware side turns it off.
- The limits are in `tools/lm3643.py`: a cap on a single burst (8 s by default), a
  rolling duty limit (half of any 60 s), an absolute watchdog checked every tick,
  and a forced standby before the relay starts and after it stops. The tests in
  `tests/test_lm3643.py` pin the caps; the LED class backend inherits them, and
  `tests/test_ledclass.py` pins that. A `SIGKILL`, a hung kernel or a power cut
  while the LED is lit defeats all of them. No sleep hook ships with this
  repository.
- The brightness, **level 40**, is the value Intel's Windows driver writes
  (`IRFlashLedIntensity`). It is a compatibility value, not a measured eye-safety
  limit, and nobody has put a meter in front of the part. Do not call it eye-safe
  and do not raise it without one.
- Do not leave a capture or the relay running unattended, and do not point the
  camera module at someone's eyes from a few centimetres.

This is software for experimenting with your own hardware, with no warranty (see
the licence). The proper fix is a kernel driver with a hardware timeout, see
[docs/IR-EMITTER-BRIEF.md](docs/IR-EMITTER-BRIEF.md).

## The hardware

Each fact is marked by what it rests on: **measured** on the development
machine, **recovered** from Intel's Windows driver, **derived** by arithmetic from
those, or **assumed** (not checked).

| | | basis |
|---|---|---|
| Sensor | Himax HM1092, 1/9" 720p mono/NIR | recovered (`hm1092.inf`); size and optics not checked |
| ACPI HID | `HM1092`; mainline `ipu-bridge` lists `HIMX1092` (reported on Dell and ASUS) | measured (`HM1092:00` in sysfs); the other from the kernel source |
| i2c | bus 2, address `0x24`, 16-bit register addresses, 8-bit data | measured |
| Chip ID | reads `0x1091` from `0x0000`/`0x0001`; the driver accepts `0x1092` too | measured; `0x1092` assumed |
| CSI-2 | link 1, **1 lane**, RAW10 | measured (ACPI SSDB, read with a debug print) |
| MCLK | 19.2 MHz, from `INT3472:01-clk` | measured (SSDB) |
| Link frequency | 180 480 000 Hz (360.96 Mbit/s), pixel rate 36 096 000 | derived from the mode timing; agrees with the SSDB |
| Modes in the driver | 1296x736 @ 30, 648x368 @ 30 | recovered; the tools in this repo use 1296x736, and 648x368 has not been run on hardware |
| Not in the driver | 648x368 @ 60 | recovered; differs from the 30 fps table only in frame length (370 lines instead of 740), which the vblank control already reaches. **Untested.** |
| 648x368 | a reduction of the whole 1296x736 array, 2:1 | recovered: the readout-window registers cover the array and only the output size halves. Whether it is binning or skipping is **assumed**, and the table writes registers whose meaning is unknown |
| Timing | full mode LLP 1508, FLL 798 | recovered |
| Power | `avdd` regulator plus a privacy LED from `INT3472:01`; **no reset or powerdown GPIO** | measured |
| Illuminator | TI LM3643 at `0x63` on the same bus | measured (i2c scan, ACPI `TXNW3643`) |
| Strobe from sensor to emitter | **not wired as configured** | measured: 20 frames with the emitter in IR-drive mode read the same mean as standby ([details](docs/IR-EMITTER-BRIEF.md)); that `0x0350` is the sensor's strobe output is **assumed** from the SMIA register range |
| Module orientation (X9-14) | inverted; ACPI still says 0 | observed by the author |

The link frequency is not documented anywhere; it falls out of the mode timing
and cross-checks exactly:

```
1508 px * 798 lines * 30 fps * 10 bits = 360.96 Mbit/s over 1 lane
                                       = 180.48 MHz DDR clock
```

and the ACPI SSDB independently reports `link 1, lanes 1, mclk 19200000 Hz`.

## Gotchas

These cost real time, so they are worth stating plainly.

### The part has no register auto-increment

In either direction. A 16-bit read of the chip ID at `0x0000` returns `0x10`
followed by a bus-idle `0xff`; a 16-bit write to `0x0340` is NAKed with
`-EREMOTEIO`. Every 16-bit field — exposure, VTS, digital gain, the chip ID —
is therefore two separate 8-bit transactions. This is why the driver uses
`CCI_REG8` throughout and never `CCI_REG16`.

### ipu-bridge is boot-only

`ipu_bridge_init()` leaks its `struct ipu_bridge` on the success path and never
unregisters the software nodes it registers — the comment in-tree says as much,
"so that it survives if the module is unloaded". Those nodes' property arrays
point into the module's `.rodata`. `rmmod ipu_bridge` therefore leaves dangling
swnodes behind, and the next sensor probe faults in
`fwnode_property_read_int_array()`:

```
BUG: unable to handle page fault for address: ffffffffc0db7530
  software_node_read_int_array+0x83/0xe0
  fwnode_property_read_int_array+0x55/0xe0
  v4l2_fwnode_endpoint_alloc_parse+0x106/0x1c0 [v4l2_fwnode]
```

There is no way to hot-swap it. Reboot after installing.

### Illuminator

The module carries an IR bandpass filter, and modern LED room lighting emits
almost no NIR, so ambient frames are close to black — mean level 33 out of 1023
in a lit room here. With the LM3643 in torch mode that goes to 141 and the image
is perfectly usable.

Nothing in the kernel claims the LM3643, so `hm1092-capture` pokes it directly.
Its register map is shifted one from the LM3644 many datasheets lead you to
expect: **`0x00` is a read-only ID and `0x01` is Enable**, with mode in bits
`[3:2]` (`10` = torch) and LED1/LED2 in the low two bits. Torch brightness is
`0x05` and `0x06`. Writes to `0x00` are silently dropped.

Doing this properly means a v4l2-flash driver strobed from the sensor, which is
how Windows drives it. Patches welcome.

Some boards describe the emitter as a GPIO of the sensor's INT3472 instead, and
the kernel registers it as a LED class device named after the sensor, for
example `/sys/class/leds/HIMX1092_00::ir_flood_led` (Dell XPS 14 DA14260, Dell
Latitude 7340), with no LM3643 on the bus. `hm1092-capture` uses that LED when
it finds it, under the same burst cap and duty limit, and `--list` shows which
one it picked. It is on/off only: "on" is level 1. `hm1092-relay` does not use
it yet.

In the meantime the relay exposes a root-only control socket
(`/run/hm1092/control`, `relay.control`): a consumer can send the face box to
meter on, ask for an unlit prewarm, or set a per-frame emitter pattern for
liveness and lit-minus-dark imaging. Every frame it publishes carries a 16-byte
tag in row 0 saying whether it was lit, dark or mixed; the format is in the
relay's docstring, and the timing limits in `docs/IR-EMITTER-BRIEF.md`.

### The module is mounted upside down

On the X9-14, both the IR and RGB modules are physically inverted, and the ACPI
SSDB still reports `degree 0`. Patch `0002` adds a DMI quirk (kernel 7.3 and
newer) so the `rotation` property comes out as 180 and userspace can do the right
thing; mainline 7.3 already has the RGB half. If your machine is affected, add it
to `upside_down_sensor_dmi_ids` — note that Lenovo puts the machine type in
`DMI_BOARD_NAME` (`21QA`) and the marketing name in `DMI_PRODUCT_VERSION`, not
`DMI_PRODUCT_NAME`.

## Supported machines

| Machine | Status |
|---|---|
| ThinkPad X9-14 Gen 1 (21QA/21QB) | the development machine (21QA) |
| Anything else with ACPI `HM1092` or `HIMX1092` behind an IPU6/IPU7 and a 19.2 MHz sensor clock | **unverified**; the sensor config is not board-specific as far as is known |

Intel's driver package ships tuning for three HM1092 modules — `CJFLE26IR`,
`BBG803N3` and `CJFOE83` — all sharing one register set, which is a good sign
the init sequence generalises. If it works on your machine, or doesn't, please
open an issue from the template.

## Provenance

The register sequences in `src/hm1092_regs.h` and the mode geometry were
recovered from `hm1092.sys`, Intel's Windows driver, shipped in Lenovo package
`n4dim10w.exe`. There is no public datasheet for this part. The method, and how
the table format was validated against a known-good driver, is written up in
[docs/REVERSE-ENGINEERING.md](docs/REVERSE-ENGINEERING.md).

Be aware of what that means: these tables are extracted from a proprietary
binary, not independently derived. That is fine for running your own hardware,
and it is the same position every "recovered from the vendor blob" sensor driver
starts from, but it is a real obstacle to merging this upstream as-is.
[docs/UPSTREAMING.md](docs/UPSTREAMING.md) lists what is different about this
repository and what an upstream submission would need.

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md). Changes are listed in
[CHANGELOG.md](CHANGELOG.md).

## Licence

GPL-2.0-only, matching the kernel: `LICENSE` is GPL version 2, every source
file carries `SPDX-License-Identifier: GPL-2.0-only`, and the module declares
`MODULE_LICENSE("GPL")`, the kernel's string for GPL v2.
