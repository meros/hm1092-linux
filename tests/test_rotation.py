# SPDX-License-Identifier: GPL-2.0-only
"""Rotation choice in hm1092-relay and hm1092-capture.

The module of the ThinkPad X9-14 is mounted upside down, dlib's face detector
finds nothing in an upside-down frame, and the kernel reports the mounting as
the sensor's rotation control. These tests pin how the two tools turn that
control, their flags and their old defaults into one decision.

Pure unit tests, no hardware.
"""

import importlib.machinery
import importlib.util
import os
import sys
import types

HERE = os.path.dirname(os.path.abspath(__file__))
TOOLS = os.path.join(HERE, "..", "tools")
sys.path.insert(0, TOOLS)

_linuxpy = types.ModuleType("linuxpy.video.device")
for _name in ("BufferType", "Device", "VideoCapture", "get_raw_format"):
    setattr(_linuxpy, _name, object)
sys.modules.setdefault("linuxpy", types.ModuleType("linuxpy"))
sys.modules.setdefault("linuxpy.video", types.ModuleType("linuxpy.video"))
sys.modules["linuxpy.video.device"] = _linuxpy


def load(name, filename):
    loader = importlib.machinery.SourceFileLoader(
        name, os.path.join(TOOLS, filename))
    spec = importlib.util.spec_from_loader(name, loader)
    mod = importlib.util.module_from_spec(spec)
    loader.exec_module(mod)
    return mod


relay = load("relay", "hm1092-relay")
capture = load("capture", "hm1092-capture")

fails = []


def check(name, cond):
    print(("ok   " if cond else "FAIL ") + name)
    if not cond:
        fails.append(name)


def reads(value):
    return lambda _path, _cid: value


def broken(_path, _cid):
    raise OSError("no such device")


print("relay")
check("the flag always rotates", relay.want_rotate180(True, None, reads(0)))
check("the flag beats a control that says 0",
      relay.want_rotate180(True, "/dev/v4l-subdev5", reads(0)))
check("a control that says 180 rotates",
      relay.want_rotate180(False, "/dev/v4l-subdev5", reads(180)))
check("a control that says 0 does not",
      not relay.want_rotate180(False, "/dev/v4l-subdev5", reads(0)))
check("no subdev: old default, no rotation",
      not relay.want_rotate180(False, None, reads(180)))
check("an unreadable control: old default, no rotation",
      not relay.want_rotate180(False, "/dev/v4l-subdev5", broken))
check("the control id is V4L2_CID_CAMERA_SENSOR_ROTATION",
      relay.V4L2_CID_CAMERA_SENSOR_ROTATION == 0x009A0900 + 35)

print()
print("capture")
check("parses the v4l2-ctl line",
      capture.parse_rotation("camera_sensor_rotation: 180\n") == 180)
check("parses 0", capture.parse_rotation("camera_sensor_rotation: 0\n") == 0)
check("no output is None", capture.parse_rotation("") is None)
check("an error message is None",
      capture.parse_rotation("VIDIOC_G_EXT_CTRLS: failed: Invalid argument") is None)
check("no control: old default, rotate", capture.want_rotate(False, False, None))
check("control 180 rotates", capture.want_rotate(False, False, 180))
check("control 0 does not", not capture.want_rotate(False, False, 0))
check("--no-rotate wins", not capture.want_rotate(True, False, 180))
check("--no-rotate wins over --rotate180",
      not capture.want_rotate(True, True, 180))
check("--rotate180 beats a control that says 0",
      capture.want_rotate(False, True, 0))

print()
print("FAILED: " + ", ".join(fails) if fails else "all rotation checks passed")
sys.exit(1 if fails else 0)
