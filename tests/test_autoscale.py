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


def frame(scene, saturated_fraction=0.0, n=1000 * 700):
    """A frame of `scene` raw counts with some fraction pinned at the ceiling."""
    f = np.full(n, scene, dtype=np.uint16)
    k = int(n * saturated_fraction)
    if k:
        f[:k] = relay.SENSOR_MAX
    return f


def published_mean(raw, scale):
    return float(np.clip(raw.astype(np.float32) * scale, 0, 255).mean())


print("an ordinary frame scales its bright end onto the target")
raw = frame(200, saturated_fraction=0.0)
scale = relay.compute_scale(raw)
check("p99 lands on the target", abs(200 * scale - 235.0) < 1.0)

print()
print("a saturated minority must not crush the scene")
# A window in frame, or a specular return: 5% pinned at the ceiling, the rest
# a properly exposed scene. Scaling from the raw p99 would map 1023 -> 235 and
# take the scene down to 200 * 235/1023 = 46, which is the bottom fifth of the
# range and reads downstream as a dark frame.
raw = frame(200, saturated_fraction=0.05)
scale = relay.compute_scale(raw)
naive = 235.0 / float(np.percentile(raw, 99))
check("the naive scale would have crushed it", 200 * naive < 64)
check("the scene keeps its exposure", 200 * scale > 200)
check("the saturated part clips rather than dominating",
      published_mean(raw, scale) > 200)

print()
print("edges")
check("an empty frame has no scale", relay.compute_scale(frame(0)) is None)
check("an all-saturated frame still returns a scale",
      relay.compute_scale(frame(relay.SENSOR_MAX)) is not None)
# One percent pinned is exactly what the percentile was chosen to absorb, so
# the two paths must agree there rather than stepping.
raw = frame(200, saturated_fraction=0.005)
check("a hot-pixel sprinkle changes nothing",
      abs(relay.compute_scale(raw) - 235.0 / 200) < 1e-6)

print()
print("FAILED: " + ", ".join(fails) if fails else "all autoscale checks passed")
sys.exit(1 if fails else 0)
