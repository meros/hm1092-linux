# SPDX-License-Identifier: GPL-2.0-only
"""Control-socket parsing, the per-frame emitter schedule, and the frame tag.

The schedule decides which frames a consumer may treat as lit, dark or mixed.
A mixed frame tagged pure would hand the liveness check and the lit-minus-dark
image a frame that is neither, so the bookkeeping is pinned here.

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


P = relay.parse_control
print("control messages")
check("face box", P(b"face 0.4 0.4 0.6 0.8", 3.0) == ("face", (0.4, 0.4, 0.6, 0.8)))
check("inverted box dropped", P(b"face 0.6 0.4 0.4 0.8", 3.0) is None)
check("out of frame dropped", P(b"face -0.1 0.4 0.6 0.8", 3.0) is None)
check("tiny box dropped", P(b"face 0.5 0.5 0.501 0.501", 3.0) is None)
check("prewarm capped", P(b"prewarm 60000", 3.0) == ("prewarm", 3.0))
check("prewarm zero dropped", P(b"prewarm 0", 3.0) is None)
check("pattern", P(b"pattern 7 2 1011", 3.0) == ("pattern", (7, 2, [True, False, True, True])))
check("pattern block 1 refused (every frame would be mixed)", P(b"pattern 7 1 10", 3.0) is None)
check("pattern id 0 refused", P(b"pattern 0 2 10", 3.0) is None)
check("pattern junk bits refused", P(b"pattern 7 2 10x1", 3.0) is None)
check("pattern too long refused", P(b"pattern 7 2 " + b"1" * 257, 3.0) is None)
check("garbage dropped", P(b"\xff\xfe", 3.0) is None)
check("unknown verb dropped", P(b"torch 127", 3.0) is None)

print()
print("tag round trip")
t = relay.encode_tag(relay.UNLIT, 123456, 1.5, 42, 3)
d = relay.decode_tag(t)
check("16 bytes", len(t) == relay.TAG_LEN)
check("fields survive", d == {"state": relay.UNLIT, "pattern_id": 42, "block": 3,
                              "seq": 123456, "scale": 1.5})
check("no magic, no tag", relay.decode_tag(b"\x00" * 16) is None)


def play(bits, block, frames, late_at=()):
    """Drive a Schedule the way the relay does; return the LED state requested
    at each dequeue and each frame's tag."""
    s = relay.Schedule()
    s.load(9, block, bits)
    led, tags = [], []
    for seq in range(frames):
        want = s.advance()
        if want is not None:
            changed = want != s.want_lit
            s.switched(seq, want, late=seq in late_at, changed=changed)
        led.append(s.want_lit)
        tags.append(s.tag(seq))
    return led, tags


print()
print("schedule: blocks of two")
led, tags = play([False, True, True, False], 2, 12)
st = [t[0] for t in tags]
L, U, M = relay.LIT, relay.UNLIT, relay.MIXED
# Dequeue of seq 0 starts block 0 (dark): seq 1 mixed, seq 2 pure dark, and
# so on; the run of two lit blocks has no mixed frame between them.
check("states", st == [L, M, U, M, L, L, L, M, U, M, L, L])
check("blocks", [t[1] for t in tags][:9] == [relay.NO_BLOCK, 0, 0, 1, 1, 2, 2, 3, 3])
check("back to steady lit after the pattern", led[-1] is True)
check("no pure frame of either state is ever adjacent to a switch",
      all(st[i] == M for i in (1, 3, 7, 9)))

print()
print("a late dequeue costs one more mixed frame")
# In blocks of two that leaves the block with no pure frame at all, which is
# the honest answer; blocks of three still yield one.
_, tags = play([False, True], 2, 6, late_at={0})
check("block of two: no pure dark frame", relay.UNLIT not in [t[0] for t in tags])
_, tags = play([False, True], 3, 6, late_at={0})
check("seq 1 and 2 mixed, 3 pure dark",
      [t[0] for t in tags][:4] == [L, M, M, U])

print()
print("a pure frame is never tagged with the wrong state")
import random
random.seed(1)
bad = 0
for _ in range(200):
    bits = [random.random() < 0.5 for _ in range(random.randint(1, 40))]
    block = random.randint(2, 4)
    led, tags = play(bits, block, len(bits) * block + 8)
    # The LED state commanded while frame k integrated: switches happen at the
    # dequeue of frame k-1 (just after its readout), so frame k is pure only if
    # the state at k-1's dequeue equals the state at k-2's dequeue.
    for k in range(2, len(tags)):
        state = tags[k][0]
        if state == M:
            continue
        if not (led[k - 1] == led[k - 2] == (state == L)):
            bad += 1
check("200 random patterns, no mistagged pure frame", bad == 0)

print()
print("FAILED: " + ", ".join(fails) if fails else "all schedule checks passed")
sys.exit(1 if fails else 0)
