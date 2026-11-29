# SPDX-License-Identifier: GPL-2.0-only
"""lm3643 — the TI LM3643 IR illuminator, as wired on the ThinkPad X9-14 Gen 1.

There is no kernel driver for this part, so whoever captures frames also drives
the LED over raw i2c. That makes emitter safety a property of this file. Boards
whose kernel already exposes the emitter as a LED class device use
`LedClassIlluminator`, which keeps every cap below and only swaps the i2c
writes for writes to the LED's `brightness`.

Register map
------------
Reverse-engineered from the Windows driver; it differs from the public
datasheet in one important way: register 0x00 is a read-only device ID, and
0x01 is Enable. Writing an Enable value to 0x00 does nothing, which is a
silent failure mode worth knowing about.

Eye safety
----------
This LED emits near-infrared. NIR is invisible, so the blink reflex does not
protect against it: a human looking into a stuck-on emitter gets no warning
and feels no discomfort. Every code path that turns the emitter on must have a
path that turns it off, including the paths taken when the process is killed,
the camera stalls, or the machine suspends.

Three independent mechanisms enforce that here, because any one of them can be
bypassed by a sufficiently rude signal:

  1. `Illuminator.close()` on normal teardown and on every exception path.
  2. A per-burst cap (`max_burst_s`) and a rolling duty limit, so a caller that
     forgets to turn it off still gets a bounded exposure.
  3. An absolute watchdog deadline, checked on every tick regardless of what
     the caller believes the state to be.

`SIGKILL` defeats all three, which is why the systemd unit re-asserts standby
before it starts and after it stops. Nothing forces standby before a suspend:
no sleep hook ships with this repo, and `force_standby()` (`hm1092-torch off`)
is what one would call from it. This is the one subsystem where this much
belt and braces is proportionate.

The torch brightness used here (40) is the value the OEM driver writes as
`IRFlashLedIntensity`. That is a compatibility datum, NOT a measured safety
limit. Nothing in this project may describe it as eye-safe until someone has
put a meter in front of the part. See docs/IR-EMITTER-BRIEF.md.
"""

import fcntl
import os
import time

I2C_SLAVE = 0x0703

ADDR = 0x63

REG_ID = 0x00          # read-only
REG_ENABLE = 0x01
REG_FLAGS1 = 0x0A
REG_FLAGS2 = 0x0B
REG_TORCH_LED1 = 0x05
REG_TORCH_LED2 = 0x06

# Enable: bits [1:0] select LED1|LED2, bits [3:2] are the mode (0b10 = torch).
ENABLE_TORCH_BOTH = 0x0B
ENABLE_STANDBY = 0x00

TORCH_MAX = 0x7F

# The OEM value. See the module docstring before treating this as a limit.
TORCH_DEFAULT = 40


def now():
    """Monotonic and suspend-inclusive.

    CLOCK_MONOTONIC stops across s0ix on this platform, which would let a
    burst that spans a suspend appear shorter than it was. For an emitter
    budget the wall-clock truth is what matters, so use BOOTTIME.
    """
    return time.clock_gettime(time.CLOCK_BOOTTIME)


class Illuminator:
    """Torch-mode control of the LM3643.

    Flash mode is deliberately unimplemented: it needs strobe synchronisation
    with the sensor that neither the driver nor this relay exposes, and a
    mis-synchronised flash is both useless and much brighter than torch.
    """

    def __init__(self, bus, addr=ADDR, brightness=TORCH_DEFAULT,
                 max_burst_s=8.0, duty_window_s=60.0, duty_fraction=0.5,
                 log=None):
        if not 0 <= brightness <= TORCH_MAX:
            raise ValueError(f"torch brightness {brightness} outside 0-{TORCH_MAX}")
        self.path = f"/dev/i2c-{bus}"
        self.addr = addr
        self.brightness = brightness
        self.max_burst_s = max_burst_s
        self.duty_window_s = duty_window_s
        self.duty_budget_s = duty_window_s * duty_fraction
        self._log = log or (lambda _m: None)
        self._fd = None
        self.on = False
        self._burst_start = None
        # (start, end) of completed bursts inside the rolling window.
        self._history = []
        self._blocked_until = None
        # True while a per-frame schedule holds the LED dark inside a burst.
        # See gate().
        self._gated_off = False

    # -- i2c ---------------------------------------------------------------

    def _open(self):
        if self._fd is None:
            fd = os.open(self.path, os.O_RDWR | os.O_CLOEXEC)
            try:
                fcntl.ioctl(fd, I2C_SLAVE, self.addr)
            except OSError:
                os.close(fd)
                raise
            self._fd = fd
        return self._fd

    def _write(self, reg, value):
        os.write(self._open(), bytes([reg, value]))

    def _read(self, reg):
        fd = self._open()
        os.write(fd, bytes([reg]))
        return os.read(fd, 1)[0]

    def probe(self):
        """Read the ID register. Raises if the part is not where we think."""
        return self._read(REG_ID)

    def read_enable(self):
        """What the hardware actually believes, as opposed to `self.on`.

        Worth consulting after a resume: the rail is cut across s0ix, so the
        part comes back in standby with our cached state possibly saying on.
        """
        return self._read(REG_ENABLE)

    # -- budget ------------------------------------------------------------

    def _prune(self, t):
        cutoff = t - self.duty_window_s
        self._history = [(s, e) for (s, e) in self._history if e > cutoff]

    def _spent(self, t):
        """Emitter-on seconds inside the trailing window, including any burst
        currently in flight."""
        self._prune(t)
        cutoff = t - self.duty_window_s
        spent = sum(e - max(s, cutoff) for (s, e) in self._history)
        if self._burst_start is not None:
            spent += t - max(self._burst_start, cutoff)
        return spent

    def budget_exhausted(self, t=None):
        t = now() if t is None else t
        if self._blocked_until is not None and t < self._blocked_until:
            return True
        self._blocked_until = None
        return self._spent(t) >= self.duty_budget_s

    # -- control -----------------------------------------------------------

    def assert_on(self):
        """Write the torch registers unconditionally.

        Not a no-op when already on. The part can brown out or be reset by a
        rail transition without telling us, and the failure is silent: frames
        keep arriving, just dark, and face matching quietly degrades. Cheap
        enough to re-assert on every entry to the streaming branch.
        """
        t = now()
        if self.budget_exhausted(t):
            if self.on:
                self.set(False)
            return False
        self._write(REG_TORCH_LED1, self.brightness)
        self._write(REG_TORCH_LED2, self.brightness)
        # A re-assert must not relight a frame the schedule wants dark.
        self._write(REG_ENABLE, ENABLE_STANDBY if self._gated_off else ENABLE_TORCH_BOTH)
        if not self.on:
            self.on = True
            self._burst_start = t
            self._log(f"illuminator on (level {self.brightness})")
        return True

    def set(self, on):
        if on:
            return self.assert_on()
        self._gated_off = False
        if self._fd is None and not self.on:
            return False
        # Write standby even when we think it is already off. This is the
        # cheap half of "never leave it lit", and it costs one i2c write.
        try:
            self._write(REG_ENABLE, ENABLE_STANDBY)
        finally:
            if self.on:
                t = now()
                if self._burst_start is not None:
                    self._history.append((self._burst_start, t))
                self._burst_start = None
                self.on = False
                self._log("illuminator off")
        return False

    def gate(self, lit):
        """Switch the LED on or off INSIDE a burst, for a per-frame schedule.

        Only ever writes the Enable register, and only the two values this
        file already uses: standby, or torch at the brightness the burst was
        started with. It cannot start a burst, cannot raise the brightness,
        and leaves the budget alone: the whole burst keeps counting as lit,
        dark frames included. So a schedule can only lower the real duty
        below what the caps already allow, never raise it.

        Returns False, and writes nothing, when no burst is active.
        """
        if not self.on:
            return False
        self._gated_off = not lit
        self._write(REG_ENABLE, ENABLE_TORCH_BOTH if lit else ENABLE_STANDBY)
        return True

    @property
    def lit(self):
        """Whether the LED is meant to be emitting right now."""
        return self.on and not self._gated_off

    def tick(self):
        """Call often while streaming. Enforces the caps the caller forgot.

        Returns True if the emitter may stay on.
        """
        if not self.on:
            return not self.budget_exhausted()
        t = now()
        if self._burst_start is not None and t - self._burst_start >= self.max_burst_s:
            self._log(f"illuminator burst cap {self.max_burst_s}s reached")
            self.set(False)
            return False
        if self.budget_exhausted(t):
            self._log("illuminator duty budget exhausted, cooling down")
            self.set(False)
            # Refuse to relight until the window has drained enough to matter.
            self._blocked_until = t + self.duty_window_s * 0.25
            return False
        return True

    def close(self):
        try:
            self.set(False)
        finally:
            if self._fd is not None:
                try:
                    os.close(self._fd)
                finally:
                    self._fd = None


class LedClassIlluminator(Illuminator):
    """The same caps, for an emitter the kernel already drives as a LED.

    On some boards the firmware describes the flood LED as a GPIO of the
    sensor's INT3472 power controller, not as an LM3643, and int3472-discrete
    registers it as the LED class device `<sensor>::ir_flood_led` (Dell XPS 14
    DA14260, reported on a Latitude 7340 too). Nothing answers at 0x63 there.

    Only the transport changes. The `brightness` attribute stands in for the
    Enable register: torch is 1, standby is 0, and every other register write
    is dropped. The burst cap, the duty limit, `set()`, `gate()`, `tick()` and
    `close()` are Illuminator's, unchanged, so the caps above cover this LED
    too. "On" is level 1 whatever `max_brightness` says: on a GPIO LED that is
    the only level, and on a dimmable one it is the lowest, so nothing here can
    run a LED brighter than its minimum.
    """

    def __init__(self, brightness_path, **kw):
        kw.pop("brightness", None)  # an LM3643 torch level means nothing here
        super().__init__(bus=None, **kw)
        self.path = brightness_path
        self.brightness = 1  # what "on" writes, and what the log reports

    def _open(self):
        if self._fd is None:
            self._fd = os.open(self.path, os.O_RDWR | os.O_CLOEXEC)
        return self._fd

    def _write(self, reg, value):
        if reg != REG_ENABLE:
            return
        os.pwrite(self._open(), b"1" if value == ENABLE_TORCH_BOTH else b"0", 0)

    def _read(self, reg):
        raise OSError(f"{self.path} has no register {reg:#04x}")

    def probe(self):
        """`max_brightness` of the LED. Raises if the LED is not there."""
        with open(os.path.join(os.path.dirname(self.path), "max_brightness")) as f:
            return int(f.read())

    def read_enable(self):
        """What the LED core believes, mapped onto the Enable register values."""
        level = int(os.pread(self._open(), 16, 0) or b"0")
        return ENABLE_TORCH_BOTH if level else ENABLE_STANDBY


def flood_led(subdev, sysfs="/sys"):
    """The `brightness` attribute of the sensor's IR flood LED, or None.

    int3472-discrete names the LED after the sensor's ACPI device, with the
    colon turned into an underscore: HIMX1092:00 -> HIMX1092_00::ir_flood_led.
    Looked up from the sensor's own subdev rather than by globbing
    /sys/class/leds, so it is this sensor's LED or none.
    """
    if not subdev:
        return None
    fw = os.path.join(sysfs, "class", "video4linux", os.path.basename(subdev),
                      "device", "firmware_node")
    if not os.path.exists(fw):
        return None
    name = os.path.basename(os.path.realpath(fw)).replace(":", "_")
    path = os.path.join(sysfs, "class", "leds", name + "::ir_flood_led",
                        "brightness")
    return path if os.path.exists(path) else None


def force_standby(bus, addr=ADDR):
    """Unconditional standby, for unit ExecStartPre/ExecStopPost lines.

    Takes no locks, keeps no state, and swallows nothing: if it cannot reach
    the part it raises, because a caller that silently fails to darken the
    emitter is worse than one that fails loudly.
    """
    fd = os.open(f"/dev/i2c-{bus}", os.O_RDWR | os.O_CLOEXEC)
    try:
        fcntl.ioctl(fd, I2C_SLAVE, addr)
        os.write(fd, bytes([REG_ENABLE, ENABLE_STANDBY]))
    finally:
        os.close(fd)


if __name__ == "__main__":
    import argparse

    ap = argparse.ArgumentParser(description="LM3643 IR illuminator control")
    ap.add_argument("--bus", type=int, required=True)
    ap.add_argument("--addr", type=lambda s: int(s, 0), default=ADDR)
    ap.add_argument("action", choices=["off", "status"])
    a = ap.parse_args()
    if a.action == "off":
        force_standby(a.bus, a.addr)
        print("standby")
    else:
        lamp = Illuminator(a.bus, a.addr)
        try:
            print(f"id=0x{lamp.probe():02x} enable=0x{lamp.read_enable():02x}")
        finally:
            lamp.close()
