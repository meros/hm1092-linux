# SPDX-License-Identifier: GPL-2.0-only
"""Emitter-safety tests for lm3643.

These cover the caps that bound how long the IR LED can be lit. They are the
one part of this project where a silent regression is a physical hazard rather
than a broken feature: near-infrared is invisible, so a stuck-on emitter
produces no symptom a human would notice.

Pure unit tests. The i2c writes and the clock are both replaced, so this needs
no hardware and runs in the sandbox.
"""

import os
import sys
sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', 'tools'))
import lm3643

CLOCK = [1000.0]
lm3643.now = lambda: CLOCK[0]

def mk(**kw):
    lamp = lm3643.Illuminator(bus=99, **kw)
    lamp.writes = []
    lamp._write = lambda reg, val: lamp.writes.append((reg, val))
    lamp._open = lambda: 3
    return lamp

def adv(dt): CLOCK[0] += dt

fails = []
def check(name, cond):
    print(('  ok   ' if cond else '  FAIL ') + name)
    if not cond: fails.append(name)

print("burst cap")
CLOCK[0] = 1000.0
lamp = mk(max_burst_s=8.0, duty_window_s=60.0, duty_fraction=0.5)
lamp.assert_on()
check("lit after assert_on", lamp.on)
adv(7.9); check("still lit at 7.9s", lamp.tick() and lamp.on)
adv(0.2); lamp.tick()
check("dark at 8.1s (burst cap)", not lamp.on)
check("standby written", (lm3643.REG_ENABLE, lm3643.ENABLE_STANDBY) in lamp.writes)

print("duty limit over rolling window")
CLOCK[0] = 1000.0
lamp = mk(max_burst_s=100.0, duty_window_s=60.0, duty_fraction=0.5)
for i in range(6):
    lamp.assert_on(); adv(5.0); lamp.tick(); lamp.set(False); adv(1.0)
# 30s lit inside a 60s window == the 50% budget
check("budget exhausted after 30s lit in 60s", lamp.budget_exhausted())
check("assert_on refuses when exhausted", lamp.assert_on() is False)
check("stays dark", not lamp.on)

print("window drains")
adv(120.0)
check("budget recovers after the window passes", not lamp.budget_exhausted())
check("relights after recovery", lamp.assert_on() and lamp.on)

print("suspend cannot hide time (BOOTTIME semantics)")
CLOCK[0] = 1000.0
lamp = mk(max_burst_s=8.0)
lamp.assert_on()
adv(3600.0)          # a long suspend while nominally lit
lamp.tick()
check("burst cap fires across a 1h jump", not lamp.on)

print("set(False) is unconditional")
CLOCK[0] = 1000.0
lamp = mk()
lamp.on = True                 # pretend cached state disagrees with hardware
lamp.writes.clear()
lamp.set(False)
check("writes standby even when it thinks it is off already",
      (lm3643.REG_ENABLE, lm3643.ENABLE_STANDBY) in lamp.writes)

print("close() darkens even if set() raises")
CLOCK[0] = 1000.0
lamp = mk()
lamp.assert_on()
closed = []
lamp._write = lambda r, v: (_ for _ in ()).throw(OSError("bus gone"))
import os as _os
lm3643.os.close = lambda fd: closed.append(fd)
try:
    lamp.close()
except OSError:
    pass
check("fd closed despite i2c failure", closed == [3] or lamp._fd is None)

print("brightness is validated at construction")
try:
    lm3643.Illuminator(bus=99, brightness=200); check("rejects torch>127", False)
except ValueError:
    check("rejects torch>127", True)

print("a per-frame schedule can only lower the duty")
CLOCK[0] = 1000.0
lamp = mk(max_burst_s=8.0, duty_window_s=60.0, duty_fraction=0.5)
check("gate refuses to start a burst", lamp.gate(True) is False and lamp.writes == [])
lamp.assert_on()
lamp.writes.clear()
check("gate dark inside a burst", lamp.gate(False) and not lamp.lit)
check("gate writes only Enable=standby", lamp.writes == [(lm3643.REG_ENABLE, lm3643.ENABLE_STANDBY)])
lamp.writes.clear()
lamp.assert_on()
check("re-assert keeps a dark block dark",
      (lm3643.REG_ENABLE, lm3643.ENABLE_STANDBY) in lamp.writes
      and (lm3643.REG_ENABLE, lm3643.ENABLE_TORCH_BOTH) not in lamp.writes)
check("re-assert keeps the burst brightness", (lm3643.REG_TORCH_LED1, lamp.brightness) in lamp.writes)
lamp.writes.clear()
lamp.gate(True)
check("gate light writes only Enable=torch", lamp.writes == [(lm3643.REG_ENABLE, lm3643.ENABLE_TORCH_BOTH)])
lamp.gate(False)
adv(8.1)
check("dark blocks still count against the burst cap", not lamp.tick() and not lamp.on)
lamp.writes.clear()
lamp.assert_on()
check("a new burst starts lit, not gated", (lm3643.REG_ENABLE, lm3643.ENABLE_TORCH_BOTH) in lamp.writes and lamp.lit)

print()
print("FAILED: " + ", ".join(fails) if fails else "all emitter-safety checks passed")
sys.exit(1 if fails else 0)
