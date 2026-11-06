# Recovering the HM1092 register tables

There is no public datasheet for the Himax HM1092. Everything the driver needs
— the init sequence, the mode geometry, the PLL setup — came out of Intel's
Windows driver. This is how, in enough detail to repeat it for a different
sensor.

## 1. Find out what the sensor actually is

The ACPI device is there whether or not anything claims it:

```console
$ ls /sys/bus/i2c/devices/
i2c-HM1092:00      # the IR sensor
i2c-SONY471A:00    # the RGB sensor
i2c-TXNW3643:01    # TI LM3643, the IR emitter driver
```

`HM1092` never appears as a quoted string in the decompiled ACPI tables,
because the sensor devices compute their `_HID` at runtime from BIOS NVS
(`Method (_HID) { Return (HCID (Zero)) }`), so grepping the DSDT for it comes up
empty. Read the live namespace instead.

The sensor answers on i2c before any driver touches it, which makes probing
cheap:

```console
$ sudo i2cdetect -y -r 2
20: -- -- -- -- 24 -- -- --      # HM1092
60: -- -- -- 63 -- -- -- --      # LM3643
$ sudo i2ctransfer -y 2 w2@0x24 0x00 0x00 r1    # 0x10
$ sudo i2ctransfer -y 2 w2@0x24 0x00 0x01 r1    # 0x91
```

Note that reading four bytes from `0x0000` gives `10 ff ff ff`, not `10 91 ...`.
That is the first hint that the part has no register auto-increment, which later
turns out to matter a great deal.

## 2. Get the vendor driver

Lenovo publishes an unauthenticated update catalogue, which avoids fighting the
support site's bot protection:

```console
$ curl -s https://download.lenovo.com/catalog/21QA_Win11.xml
```

Each entry points at a descriptor naming the payload. The "Intel MIPI Camera
Driver" is `n4dim10w.exe`. It is an Inno Setup installer:

```console
$ innoextract -e -d inno n4dim10w.exe
$ ls 'inno/code$GetExtractPath$/MIPI/x64/'
hm1092.sys  hm1092.inf  imx471.sys  lm3643.sys  ...
```

`hm1092.inf` is worth reading on its own — it confirms the ACPI HID
(`ACPI\HM1092`), names the part "Integrated IR Camera", and carries
`IRFlashLedIntensity = 40`, which is the illuminator level the OEM uses.

## 3. Work out the table format using a sensor you already understand

This is the part worth copying. Do **not** start on the unknown sensor.

The same package ships `imx471.sys`, and the IMX471 has a working Linux driver
whose register tables are public. So: find the known tables in the known binary
first, and the layout falls out for free.

`imx471.c` starts its global settings with `{0x0136, 0x13}, {0x0137, 0x33}`.
Searching `imx471.sys` for `0x0136` and dumping around each hit:

```
024ad0  01 00 00 00 36 01 00 00 13 00 00 00 00 00 00 00
024ae0  01 00 00 00 37 01 00 00 33 00 00 00 00 00 00 00
024af0  01 00 00 00 7e 3c 00 00 08 00 00 00 00 00 00 00
```

There it is, and it keeps matching for the whole table. The format is 16-byte
records:

```c
struct {
    u32 type;   /* 1 = 8-bit i2c write, 0x20 = delay, 0xffff = end of table */
    u32 addr;
    u32 value;
    u32 reserved;
};
```

Now scan `hm1092.sys` for runs of the same shape. It yields seven tables: a
162-register global init, three mode tables, and small ones for stream on
(`0x0100 = 1`), stream off (`0x0100 = 0`) and software reset.

The registers are reassuringly ordinary SMIA/CCS: `0x0103` reset, `0x0100` mode
select, `0x0202/0x0203` coarse integration, `0x0340/0x0342` FLL and LLP,
`0x0344`-`0x034f` crop and output size, `0x0104` grouped hold.

## 4. Recover the mode geometry

Pointers to each table are referenced from an array of 144-byte mode
descriptors in `.data`:

```
028710  88 02 00 00 70 01 00 00 3c 00 00 00 02 00 00 00
028720  00 d0 83 15 00 00 00 00 00 00 00 00 01 00 00 00
028730  00 00 00 00 00 00 00 00 b0 71 02 40 01 00 00 00
         ^ width 0x288=648  ^ height 0x170=368  ^ fps 0x3c=60
         ^ 0x1583d000 = 360 960 000            ^ table pointer
```

Three modes: 1296x736 @ 30, and 648x368 at 30 and 60.

## 5. Derive the link frequency

Nothing states it outright, but the mode timing pins it down. The full mode has
`LLP = 1508` and `FLL = 798` at 30 fps:

```
1508 * 798 * 30      = 36.10 Mpixel/s
36.10 M * 10 bits    = 361.0 Mbit/s
```

which matches the `360 960 000` in the descriptor to within the rounding of
"30 fps" (the real rate is 29.995). One lane, so the DDR clock is half:
**180 480 000 Hz**.

Confirm rather than trust: apply `patches/0003`, which adds a `dev_dbg` to
`ipu_bridge_parse_ssdb()`, boot with `dyndbg="file ipu-bridge.c +p"` and read
what the firmware says.

```
acpi HM1092:00: SSDB: link 1, lanes 1, mclk 19200000 Hz, vcmtype 0, degree 0
```

## 6. Write the driver

`drivers/media/i2c/ov01a10.c` is the right skeleton for anything behind an Intel
IPU: same CCI regmap helpers, same `v4l2_link_freq_to_bitmap()` hardware-config
check, same "wait for ipu-bridge to build the fwnode graph" `-EPROBE_DEFER`
dance. `hm11b1.c` from `intel/ipu6-drivers` is the closest Himax relative and
worth reading for register semantics, but it is written against older kernel
APIs.

## 7. Expect the hardware to disagree with you

Two things only showed up on real silicon:

- **No register auto-increment.** Every 16-bit field must be two 8-bit
  accesses. A `CCI_REG16` write to `0x0340` is NAKed with `-EREMOTEIO`, and a
  `CCI_REG16` read of the chip ID returns `0x10ff`.
- **The chip ID is `0x1091`**, not `0x1092`.

And once it streams, the first frames are nearly black — that is the IR
bandpass filter, not a bug. See the illuminator notes in the README.
