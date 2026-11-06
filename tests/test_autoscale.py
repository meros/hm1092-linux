# SPDX-License-Identifier: GPL-2.0-only
"""Autoscale tests for hm1092-relay.

The relay publishes 8-bit frames scaled from the sensor's 10 bits, and the
scale is chosen per burst from the frame's own content. Get it wrong and the
emitter, the sensor and the face matcher are all working correctly while the
user is told the camera cannot see -- so the mapping is worth pinning.

Pure unit tests: linuxpy and the v4l2 nodes are stubbed, so this needs no
hardware and runs in the sandbox.
"""

import importlib.machinery
import importlib.util
import os
import sys
import types

import numpy as np

HERE = os.path.dirname(os.path.abspath(__file__))
TOOLS = os.path.join(HERE, "..", "tools")
sys.path.insert(0, TOOLS)

# The relay opens v4l2 devices at import time only through linuxpy's names, so
# a stub is enough to get at the pure functions underneath.
_linuxpy = types.ModuleType("linuxpy.video.device")
for _name in ("BufferType", "Device", "VideoCapture", "get_raw_format"):
    setattr(_linuxpy, _name, object)
sys.modules.setdefault("linuxpy", types.ModuleType("linuxpy"))
sys.modules.setdefault("linuxpy.video", types.ModuleType("linuxpy.video"))
sys.modules["linuxpy.video.device"] = _linuxpy

# The relay has no .py suffix, so the loader has to be named outright.
_loader = importlib.machinery.SourceFileLoader(
    "relay", os.path.join(TOOLS, "hm1092-relay"))
_spec = importlib.util.spec_from_loader("relay", _loader)
relay = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(relay)

fails = []


def check(name, ok):
    print(("  ok   " if ok else "  FAIL ") + name)
    if not ok:
        fails.append(name)


def scene(face=None, bg=60, window=None, h=736, w=1296):
    """A published-orientation raw frame: background `bg`, an optional face
    box at `face` raw counts, and an optional window (right edge) at
    `window` counts."""
    f = np.full((h, w), bg, dtype=np.uint16)
    if window is not None:
        f[int(0.25 * h):int(0.85 * h), int(0.82 * w):] = window
    if face is not None:
        f[int(0.45 * h):int(0.80 * h), int(0.45 * w):int(0.65 * w)] = face
    return f


FACE_BOX = (0.45, 0.45, 0.65, 0.80)


def face_mean(raw, scale):
    crop = relay.region(raw, FACE_BOX).astype(np.float32)
    return float(np.clip(crop * scale, 0, 255).mean())


print("the bright window that crushed the face no longer sets the scale")
# The measured failure: a lit face at ~100 raw counts, a window at 900, and
# the old whole-frame p99 metering published the face at 26 of 255.
raw = scene(face=100, bg=60, window=900)
old = 235.0 / float(np.percentile(raw, 99))
check("the old whole-frame metering crushed it", face_mean(raw, old) < 30)
s = relay.compute_scale(raw)
check("ROI metering lifts the face above 90", face_mean(raw, s) > 90)

print()
print("a face hint meters on the face itself")
s = relay.compute_scale(raw, face=FACE_BOX)
check("face mean lands on the target", abs(face_mean(raw, s) - relay.FACE_TARGET_MEAN) < 2)
# A face close enough to be bright must not clip: the p99 cap wins.
hot = scene(face=300, bg=60)
hot[int(0.5 * 736):int(0.52 * 736), int(0.5 * 1296):int(0.55 * 1296)] = 800
s = relay.compute_scale(hot, face=FACE_BOX)
crop = relay.region(hot, FACE_BOX)[::relay.METER_STRIDE, ::relay.METER_STRIDE]
check("face highlights stay under the ceiling",
      float(np.percentile(crop, 99)) * s <= relay.FACE_CEILING + 1e-6)

print()
print("a saturated minority must not crush the scene")
raw = scene(face=200, bg=200)
raw[int(0.3 * 736):int(0.9 * 736), int(0.25 * 1296):int(0.4 * 1296)] = relay.SENSOR_MAX
s = relay.compute_scale(raw)
check("the pinned samples are excluded", abs(200 * s - relay.ROI_TARGET_P80) < 1)

print()
print("edges")
check("an empty frame has no scale", relay.compute_scale(scene(bg=0)) is None)
check("an all-saturated frame still returns a scale",
      relay.compute_scale(scene(bg=relay.SENSOR_MAX)) is not None)
check("never darker than the plain shift",
      relay.compute_scale(scene(bg=1000)) >= relay.SCALE_MIN)
check("never more than the stretch cap",
      relay.compute_scale(scene(bg=2)) <= relay.SCALE_MAX)
check("a degenerate box still meters", relay.region(raw, (0.5, 0.5, 0.5, 0.5)).size == 1)

print()
print("smoothing")
check("the first scale is taken as is", relay.smooth_scale(None, 2.0) == 2.0)
check("a jump is limited to STEP_MAX", abs(relay.smooth_scale(1.0, 3.0) - relay.STEP_MAX) < 1e-9)
check("and down too", abs(relay.smooth_scale(1.5, 0.3) - 1.0) < 1e-9)

print()
print("cadence")
check("frames 0-2 are never metered", not any(relay.scale_due(f) for f in range(3)))
check("every frame while settling", all(relay.scale_due(f) for f in range(3, 13)))
check("slow afterwards", relay.scale_due(30) and not relay.scale_due(31))
check("faster with a face hint", relay.scale_due(35, hinted=True) and not relay.scale_due(35))

print()
print("FAILED: " + ", ".join(fails) if fails else "all autoscale checks passed")
sys.exit(1 if fails else 0)
