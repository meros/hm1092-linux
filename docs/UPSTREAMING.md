# Taking this upstream

This driver is not in mainline Linux. This page says what is different about
it, what an upstream submission would have to fix first, and what has and has
not been checked. Nothing here was sent to anyone; no maintainer or other
author was contacted.

Claims are marked **checked** (read from a kernel source tree or a git history,
with the version) or **unverified** (reported, or assumed, and not looked at).

## What mainline has today

- **checked, Linux 6.18.60 and 7.3.1 source:** there is no HM1092 sensor driver
  under `drivers/media/`.
- **checked, `git.kernel.org`, torvalds tree:** `ipu-bridge` has an entry
  `IPU_SENSOR_CONFIG("HIMX1092", 2, 180000000, 180480000)`, added on
  2026-07-30 by commit `4fdb0342f05e` ("media: ipu-bridge: Add Himax HM1092 IR
  sensor") and present in v7.3. Its message names Dell (19.2 MHz external
  clock, 180.48 MHz link) and ASUS (24 MHz clock, 180 MHz link) as the two
  platforms, and says the sensor "never binds" without the entry. So a driver
  for this part exists or is in progress somewhere, and the bridge side was
  merged ahead of it.
- **unverified:** whether a competing sensor driver series is posted to
  linux-media, by whom, and how far along it is. It was reported to the author.
  `lore.kernel.org` refused automated fetches (HTTP 403), so it was not looked
  up. Before sending anything, search linux-media yourself and talk to that
  author rather than posting a second driver.

## What is unique to this repository

Compared with the mainline entry above, and **as far as the author knows**
(none of this was checked against the competing series):

- **The ThinkPad ACPI HID.** ThinkPads enumerate the sensor as `HM1092`, not
  `HIMX1092` (`patches/0001`). The driver matches both.
- **The DMI rotation quirk for the X9-14 (21QA, 21QB)** for the IR camera
  (`patches/0002`). Mainline lists those machine types for the RGB sensor
  (`SONY471A`) only. Whether the IR module is upside down on other ThinkPad
  models is untested.
- **The 1296x736 mode and 648x368 mode** with the register values this driver
  writes, taken from the Windows driver. Another driver reading the same
  Windows tables would have the same numbers, so the mode set is not a
  differentiator; the arithmetic that confirms the link frequency
  (`docs/REVERSE-ENGINEERING.md`, section 5) is the written-up part.
- **The IR emitter notes** (`docs/IR-EMITTER-BRIEF.md`): the LM3643 register map
  as wired on this laptop, which is shifted by one from the LM3644 layout, and
  the finding that neither the SoC nor the sensor strobes it. There is no
  in-kernel emitter driver here; the userspace tools drive it.
- **Not unique, and not a reason to merge ahead of the other series:** the
  sensor driver skeleton (it follows `ov01a10.c`).

## What an upstream submission would need

1. **Provenance of the register tables.** The init sequence and mode tables in
   `src/hm1092_regs.h` were extracted from `hm1092.sys`, a proprietary Windows
   driver, with no datasheet (`docs/REVERSE-ENGINEERING.md`). Mainline sensor
   drivers do carry register tables with unexplained values, usually from a
   vendor datasheet or a vendor Linux/Android driver under a GPL licence. Values
   read out of a Windows binary are a different footing, and whether they can
   be submitted under GPL-2.0 needs an answer before a patch is posted, from
   someone qualified to give one. This repository does not settle it and this
   is not legal advice. The cleanest route is a statement from Himax or the
   module vendor, or tables the competing series already has.
2. **Commit form.** A series, not a tree dump: ipu-bridge entries (a quirk
   patch separate from the sensor entry, as in the two patches here), the
   driver, then `MAINTAINERS` and `MODULE_DEVICE_TABLE` entries. Each patch
   needs a real description, `Signed-off-by:` from a person who can certify the
   origin (DCO), and `checkpatch.pl --strict` clean (it is, on `hm1092.c` and
   `hm1092_regs.h`, 0 errors and 0 warnings against 7.3.1's script). The
   kernel asks for an `Assisted-by:` tag on AI-assisted patches: the HIMX1092
   commit above carries one; read the current process documentation in the tree
   you send against, not this paragraph.
3. **Mono format: Y10 or SGRBG10.** A monochrome sensor would normally report
   `MEDIA_BUS_FMT_Y10_1X10`. This driver reports `MEDIA_BUS_FMT_SGRBG10_1X10`
   because of what the IPU capture nodes accept. **Checked in the 7.3.1
   source:** the IPU7 CSI-2 subdevice (`drivers/staging/media/ipu7/ipu7-isys-csi2.c`)
   lists Y10 but the IPU7 capture nodes (`ipu7-isys-video.c`) have no Y10 pixel
   format, while IPU6 (`ipu6-isys-video.c`) has `Y10` and `Y10P`. **Unverified:**
   that Y10 fails end to end on IPU7 hardware (not tried), and what reviewers
   would accept as the answer: Y10 on the sensor with an ISYS fix, or the
   Bayer relabel as a documented workaround.
4. **A device-tree binding, if any.** The sensor is ACPI-only on every machine
   seen. **Checked in 7.3.1:** `hi556` and `ov01a10`, which are ACPI-only
   Intel-camera sensors, have no binding under
   `Documentation/devicetree/bindings/media/i2c/`. A binding is needed only if
   the driver gains an `of_match_table`, and then it must follow the
   dt-bindings review rules. **Unverified:** whether linux-media would ask for
   one anyway.
5. **Link frequencies and clocks.** The mainline bridge entry lists 180.48 MHz
   (19.2 MHz clock) and 180.0 MHz (24 MHz clock, ASUS). This driver has the
   PLL values for 19.2 MHz only and one link-frequency menu item
   (180 480 000 Hz), so it would not work on the ASUS platform as it stands
   (**unverified**, no such hardware here). Supporting it needs the 24 MHz
   register set.
6. **Power and reset.** The driver requests optional reset and powerdown GPIOs
   and an `avdd` regulator; on the X9-14 there are none of the GPIOs
   (`INT3472:01` provides only `avdd` and a privacy LED). Mainline reviewers
   will want the power sequence tied to the INT3472 resources that exist on
   real boards.
7. **The emitter.** Independent of the sensor series: an LED-class flash driver
   for the LM3643 with `v4l2-flash`, and the sensor-to-emitter association
   (`docs/IR-EMITTER-BRIEF.md`). Not needed to merge the sensor.
8. **Hardware coverage.** Tested on one machine (ThinkPad X9-14 Gen 1). The
   ipu-bridge side needs at least one more board (Dell, ASUS) to confirm that
   the fwnode graph and clocks come out as the mainline commit says.
