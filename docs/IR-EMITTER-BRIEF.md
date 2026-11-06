# Brief: proper kernel support for the LM3643 IR emitter

Hand this to whoever picks up the illuminator work. It is written to be
self-contained.

## Goal

The HM1092 IR camera is useless in practice without its infrared emitter: the
module has an IR bandpass filter and LED room lighting emits almost no NIR, so
ambient frames sit at a mean level of ~33/1023. Today nothing in the kernel
claims the emitter, and `tools/hm1092-capture` bangs on its i2c registers
directly for the duration of a capture.

Replace that with a real driver:

1. An LED-class-flash driver for the **TI LM3643** exposing torch and flash.
2. `v4l2-flash` integration so the emitter appears as a sub-device and can be
   associated with the sensor.
3. Ideally, **per-frame strobe** driven from the sensor rather than leaving the
   emitter in continuous torch — that is how Windows does it, and it matters
   for both eye safety and power.

Success means `hm1092-capture` can drop its i2c poking entirely and a normal
V4L2 client gets a usable IR frame.

## Where the device is

| | |
|---|---|
| Part | Texas Instruments LM3643, dual flash/torch LED driver |
| ACPI HID | `TXNW3643` (instance `:01` is the one wired to the IR camera) |
| i2c | bus 2, address `0x63`, 8-bit register addresses and data |
| ACPI `_DEP` | `FLM1` depends on `\_SB.LNK1`, the HM1092 sensor device |
| Current driver | none; the i2c client exists unbound |

There are six `TXNW3643` ACPI instances but only `:01` has an i2c client on
this machine, matching the one camera link that has an emitter.

## Register map

Established empirically by read/write probing on live hardware. **The map is
shifted by one from the LM3644 layout that most datasheets and search results
will lead you to.** Getting this wrong costs an hour: writes to `0x00` are
silently dropped and read back as `0x00`.

| Reg | Meaning | Power-on value here | Verified |
|---|---|---|---|
| `0x00` | ID / revision, **read-only** | `0x00` | yes, writes ignored |
| `0x01` | **Enable** | `0x00` | yes, writes stick |
| `0x02` | IVFM | `0x01` | read only so far |
| `0x03` | LED1 flash brightness | `0xbf` | |
| `0x04` | LED2 flash brightness | `0x3f` | |
| `0x05` | LED1 torch brightness | `0xbf` | yes, writable |
| `0x06` | LED2 torch brightness | `0x3f` | yes, writable |
| `0x07` | boost configuration | `0x09` | |
| `0x08` | timing configuration | `0x1a` | |
| `0x09` | ? | `0x08` | |
| `0x0a` | flags 1 | `0x00` | reads `0x09` after a torch cycle — **investigate** |
| `0x0b` | flags 2 | `0x00` | |
| `0x0c` | device ID | `0x02` | |
| `0x0d` | last flash | `0x1f` | |
| `0x0e`+ | NAK | | yes |

Enable register (`0x01`) bit layout:

| Bits | Meaning (TI SNVS967A §9.6.1) |
|---|---|
| `[1:0]` | LED1 / LED2 enable |
| `[3:2]` | mode: `00` standby, `01` IR drive, `10` torch, `11` flash |
| `[4]` | TORCH/TEMP pin enable |
| `[5]` | strobe enable |
| `[6]` | strobe type: `0` level, `1` edge (edge is not valid in IR mode) |
| `[7]` | TX pin enable |

An earlier version of this table guessed bits 4-7 in the wrong order; the
datasheet layout above is the one to trust. Writing `0x0b` (LED1+LED2, torch)
works and visibly lights the scene; the captured mean level goes 33 → 141.

**Current trap.** IR drive and flash modes use the *flash* brightness registers
(`0x03`/`0x04`), not the torch ones: `I ≈ code × 11.725 mA + 10.9 mA`, against
`code × 1.4 mA + 0.977 mA` for torch. They power up at `0x3f` = 729 mA. Torch
code 40 (57 mA) corresponds to flash code 4 (58 mA). Write and read back the
flash registers before entering either mode.

Known-good sequence:

```
0x05 = 0x28    # LED1 torch brightness 40
0x06 = 0x28    # LED2 torch brightness 40
0x01 = 0x0b    # LED1+LED2 on, mode = torch
...capture...
0x01 = 0x00    # standby
```

Brightness `40` is not arbitrary: it is `IRFlashLedIntensity` from Intel's
`hm1092.inf`, i.e. what the OEM driver uses.

## Suggested approach

`drivers/leds/flash/leds-lm3601x.c` is the closest in-tree relative — same
vendor, same flash/torch split, regmap-based, already wired to
`v4l2_flash_init()`. `leds-sy7802.c` and `leds-rt4505.c` are more recent and
cleaner examples of the same shape. Model the new driver on those rather than
extending `leds-lm3601x` in place; the LM3601x is a single-LED part from a
different family and sharing the code will fight you.

Points to get right:

- **ACPI enumeration.** Match on `TXNW3643` via `acpi_match_table`. There is no
  device tree here; brightness limits and LED count have to come from the driver
  or from the ACPI `_DSM`, not from `fwnode` child nodes the way the DT bindings
  assume.
- **Two LEDs.** Both emitters are populated. Whether they should be driven
  together or independently is unknown; Windows sets both.
- **Association with the sensor.** ACPI `_DEP` already links `FLM1` to the
  HM1092. `ipu-bridge` has no notion of a flash device, so wiring the emitter to
  the sensor's `flash-leds` property probably needs a bridge change too. Note
  the sensor's SSDB reports `flashsupport = 3`.

## Per-frame strobe

**Result (2026-10-25): not available as the hardware is configured today.**

- The firmware gives the emitter no GPIO. `\_SB.FLM1._CRS`, evaluated with
  `acpi_call`, returns one resource: I2cSerialBus, 400 kHz, address 0x63 on
  `\_SB.PC00.I2C2`. The GpioIo that `_CRS` adds when the NVS flag `F1GT` is 1
  (SSDT22) is absent, so `F1GT` is 0 on this machine.
- The sensor does not drive the emitter. With the relay stopped, the LM3643 in
  IR drive mode with level strobe enabled (`0x01 = 0x27`, flash current code 4)
  and the sensor streaming with the driver's init (`0x0350 = 0x53`), 20 frames
  read a 10-bit mean of 32, identical to the emitter in standby (32); torch at
  code 40 read 41. Not one frame received light.
- Still open: a board trace from the sensor to `STROBE` with the sensor's strobe
  output switched off. `0x0350` as the strobe control is a guess from the SMIA
  range; settling it means extracting the strobe sequence from `hm1092.sys`.

IR drive mode is the mechanism to use if strobe is ever found: STROBE high
gates the LED current directly, with no ramp (§9.3.3).

The leads that led here:

- The HM1092 init sequence writes `0x0350 = 0x53`, which is in the SMIA
  strobe-control region and is a strong candidate for the sensor's strobe
  output configuration. The mode tables also write `0x4800 = 0xac` and
  `0x4801 = 0xae` around the grouped-hold latch.
- The LM3643's `STROBE` pin has to be physically wired to the sensor for this to
  work at all. Confirm before designing around it — check the ACPI `_CRS` of
  `TXNW3643:01` and the `INT3472:01` GPIO assignments (`privacy` on gpio-22 and
  `avdd` on gpio-28 are accounted for; anything else is a candidate).
- `lm3643.sys` and `hm1092.sys` from the Windows package are the ground truth
  for the sequence. `docs/REVERSE-ENGINEERING.md` explains how to extract
  register tables from those binaries; the same 16-byte record format applies.
  `hm1092.inf` also carries an `IRStreamState` parameter, which suggests the
  sensor driver, not the flash driver, owns the strobe decision.

If strobe turns out not to be wired, continuous torch gated on streaming is an
acceptable fallback — but say so explicitly rather than leaving it implicit.

### What the relay does without strobe (software schedule)

Until strobe is confirmed, `hm1092-relay` switches the LED from userspace, per
block of frames, on a schedule the consumer sends over the control socket
(`pattern ID B BITS`), and tags every published frame lit, unlit or mixed.
The numbers that decide what is possible, for the 1296x736 mode:

| Quantity | Value |
|---|---|
| line time | 1 / (30 fps x 798 lines) = 41.8 us |
| readout of 736 rows (R) | 30.7 ms |
| default exposure, 741 lines (E) | 31.0 ms |
| frame period (P) | 33.3 ms |
| one frame's integration span, E + R | 61.7 ms |
| margin after frame n's last row before frame n+2 starts integrating, 2P - R - E | 4.95 ms |
| one Enable write on i2c-2 | about 0.1-0.5 ms (3 bytes; bus speed not measured) |

The span is longer than the period, so no schedule can make two adjacent frames
cleanly lit and cleanly dark: alternating every frame gives only mixed frames.
Switching right after a dequeue makes the next frame mixed and the one after
pure, provided the switch lands within the 4.95 ms margin. So the relay uses
blocks of at least two frames (one mixed, the rest pure), and marks the second
frame mixed too when a dequeue was late or a frame was dropped. That margin
assumes the ISYS completes a buffer within a millisecond or two of the last
row; it is not measured yet, and nothing in this repo checks it (a live check was
planned and is not written).

What strobe would add: with the sensor driving STROBE, the LED could pulse in
flash mode for a short exposure inside each frame, which both rejects ambient
light (a 3 ms exposure takes a tenth of the ambient a 31 ms one does) and makes
alternate frames pure. As tested above, neither the SoC nor the sensor drives
STROBE today, so the software schedule is what runs.

## Testing

```console
$ sudo hm1092-capture -o lit.png   --exposure 796 --gain 240
$ sudo hm1092-capture -o dark.png  --exposure 796 --gain 240 --no-torch
```

The reported 10-bit level range is the metric. On this machine, in a normally
lit room: mean 33 without the emitter, 141 with it. A working driver should
reproduce the lit figure without any userspace i2c access.

Watch `0x0a` (flags 1) across a cycle. It read `0x09` after a torch run here,
which may be a timeout or a current fault, and which a real driver should be
reporting rather than ignoring.

## Safety

This is a near-infrared emitter: invisible, and the blink reflex does not
protect against it. Keep test currents at or below the OEM's level of 40, do not
leave it enabled across long debugging sessions, and always restore standby on
error paths and driver removal. The LM3643 has a flash timeout for a reason;
do not disable it.

## Acceptance criteria

- [ ] `TXNW3643` binds a driver; the emitter appears under `/sys/class/leds`
- [ ] torch brightness controllable, with sane limits and a working timeout
- [ ] `v4l2-flash` sub-device registered and associated with the sensor
- [ ] emitter forced to standby on remove, suspend, and every error path
- [ ] `hm1092-capture` reaches its lit levels with `--no-torch` given, because
      the kernel is now doing the work
- [ ] `hm1092-capture`'s direct i2c path deleted
- [ ] fault flags surfaced rather than silently discarded
