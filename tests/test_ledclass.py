# SPDX-License-Identifier: GPL-2.0-only
"""Emitter-safety tests for lm3643.LedClassIlluminator and flood_led().

The LED class backend inherits every cap from Illuminator; these tests check
that the caps still reach the LED, that "on" never writes more than level 1,
and that the lookup only ever returns the LED of the sensor it was asked about.

Pure unit tests. sysfs is a directory tree in a temporary directory and the
clock is replaced, so this needs no hardware and runs in the sandbox.
"""

import os
import shutil
import sys
import tempfile
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', 'tools'))
import lm3643

CLOCK = [1000.0]
lm3643.now = lambda: CLOCK[0]

def adv(dt): CLOCK[0] += dt

fails = []
def check(name, cond):
    print(('  ok   ' if cond else '  FAIL ') + name)
    if not cond: fails.append(name)

ROOT = tempfile.mkdtemp(prefix="hm1092-sysfs-")
SYS = os.path.join(ROOT, "sys")

def mkfile(path, text):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w") as f:
        f.write(text)

def mkled(name, max_brightness="1"):
    d = os.path.join(SYS, "class", "leds", name)
    mkfile(os.path.join(d, "brightness"), "0\n")
    mkfile(os.path.join(d, "max_brightness"), max_brightness + "\n")
    return os.path.join(d, "brightness")

def mksubdev(node, i2c_dev, acpi):
    """/sys/class/video4linux/<node>/device -> the i2c client, whose
    firmware_node -> its ACPI device, as on the XPS 14."""
    acpi_dir = os.path.join(SYS, "devices", "LNXSYSTM:00", acpi)
    os.makedirs(acpi_dir, exist_ok=True)
    client = os.path.join(SYS, "devices", "i2c-17", i2c_dev)
    os.makedirs(client, exist_ok=True)
    os.symlink(acpi_dir, os.path.join(client, "firmware_node"))
    v4l = os.path.join(SYS, "class", "video4linux", node)
    os.makedirs(v4l, exist_ok=True)
    os.symlink(client, os.path.join(v4l, "device"))

def level(path):
    with open(path) as f:
        return f.read().strip()

print("flood_led() follows the sensor, not a glob")
led0 = mkled("HIMX1092_00::ir_flood_led")
mkled("HIMX1092_01::ir_flood_led")
mkled("OVTI08F4_00::privacy_led")
mksubdev("v4l-subdev3", "i2c-HIMX1092:00", "HIMX1092:00")
mksubdev("v4l-subdev5", "i2c-OVTI08F4:00", "OVTI08F4:00")
os.makedirs(os.path.join(SYS, "class", "video4linux", "v4l-subdev0"))
check("finds HIMX1092_00::ir_flood_led from /dev/v4l-subdev3",
      lm3643.flood_led("/dev/v4l-subdev3", SYS) == led0)
check("no flood LED for a sensor without one (privacy LED ignored)",
      lm3643.flood_led("/dev/v4l-subdev5", SYS) is None)
check("None for a subdev without a firmware node",
      lm3643.flood_led("/dev/v4l-subdev0", SYS) is None)
check("None for an unknown subdev", lm3643.flood_led("/dev/v4l-subdev9", SYS) is None)
check("None without a subdev", lm3643.flood_led(None, SYS) is None)

def mk(path=led0, **kw):
    with open(path, "w") as f:
        f.write("0\n")
    return lm3643.LedClassIlluminator(path, **kw)

print("on is level 1, off is level 0")
CLOCK[0] = 1000.0
dimmable = mkled("DIMM_00::ir_flood_led", max_brightness="255")
lamp = mk(dimmable, brightness=127)
check("assert_on lights", lamp.assert_on() and lamp.on)
check("writes 1 even when max_brightness is 255", level(dimmable) == "1")
check("an LM3643 torch level is ignored", lamp.brightness == 1)
lamp.close()
check("close() writes 0", level(dimmable) == "0")
check("close() releases the fd", lamp._fd is None)

print("burst cap and duty limit reach the LED")
CLOCK[0] = 1000.0
lamp = mk(max_burst_s=8.0, duty_window_s=60.0, duty_fraction=0.5)
lamp.assert_on()
adv(7.9); check("still lit at 7.9s", lamp.tick() and level(led0) == "1")
adv(0.2); lamp.tick()
check("dark at 8.1s (burst cap)", not lamp.on and level(led0) == "0")
CLOCK[0] = 1000.0
lamp = mk(max_burst_s=100.0, duty_window_s=60.0, duty_fraction=0.5)
for i in range(6):
    lamp.assert_on(); adv(5.0); lamp.tick(); lamp.set(False); adv(1.0)
check("assert_on refuses when the budget is spent",
      lamp.assert_on() is False and level(led0) == "0")
CLOCK[0] = 1000.0
lamp = mk(max_burst_s=8.0)
lamp.assert_on()
adv(3600.0)
lamp.tick()
check("burst cap fires across a 1h jump", not lamp.on and level(led0) == "0")

print("a per-frame schedule can only lower the duty")
CLOCK[0] = 1000.0
lamp = mk()
check("gate refuses to start a burst", lamp.gate(True) is False and level(led0) == "0")
lamp.assert_on()
check("gate dark inside a burst", lamp.gate(False) and level(led0) == "0")
lamp.assert_on()
check("re-assert keeps a dark block dark", level(led0) == "0")
lamp.gate(True)
check("gate light", level(led0) == "1")
lamp.close()

print("set(False) is unconditional")
lamp = mk()
lamp.assert_on()
with open(led0, "w") as f:
    f.write("1\n")                 # pretend the LED core and the cache agree it is lit
lamp.set(False)
check("writes 0", level(led0) == "0")
lamp.on = True                     # cached state disagrees with the LED
with open(led0, "w") as f:
    f.write("1\n")
lamp.set(False)
check("writes 0 even when it believes it is off already", level(led0) == "0")
lamp.close()

print("read_enable() reports what the LED core holds")
lamp = mk()
lamp.assert_on()
check("lit reads as torch", lamp.read_enable() == lm3643.ENABLE_TORCH_BOTH)
lamp.set(False)
check("dark reads as standby", lamp.read_enable() == lm3643.ENABLE_STANDBY)
check("probe() reads max_brightness", lamp.probe() == 1)
lamp.close()

print("a LED that cannot be written stays off")
lamp = lm3643.LedClassIlluminator(os.path.join(SYS, "class", "leds", "gone", "brightness"))
try:
    lamp.assert_on(); check("assert_on raises OSError", False)
except OSError:
    check("assert_on raises OSError", True)
check("and the lamp is not marked lit", not lamp.on)
lamp.close()
check("close() after a failed open does not raise", True)

shutil.rmtree(ROOT)

print()
print("FAILED: " + ", ".join(fails) if fails else "all LED class emitter checks passed")
sys.exit(1 if fails else 0)
