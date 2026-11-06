# Contributing

Bug reports and "it works on my laptop" reports are the most useful thing:
open an issue from the template, and read the README section "Check your ACPI
HID and the kernel log" first, it answers most of what the template asks.

## Before a pull request

Everything runs in Nix, offline, with no hardware:

```console
$ nix flake check --cores 2     # builds the driver against two kernels, runs checkpatch and the tests
$ nix fmt                       # nixfmt, for .nix files
```

`nix flake check` is what CI runs. It builds `hm1092.ko` against the default
nixpkgs kernel (a 6.18 LTS, the oldest supported) and the newest, builds the
patched `ipu-bridge`, runs `scripts/checkpatch.pl --strict` on `src/hm1092.c`
and `src/hm1092_regs.h`, and runs the tests in `tests/`. Without Nix you can run
the tests with `python3 -I tests/test_lm3643.py` (and the other three; the last
three need `numpy`).

## Rules

- **Driver code (`src/`) follows kernel style**, and `checkpatch.pl --strict`
  stays at 0 errors and 0 warnings. The driver should read like something that
  could be sent to linux-media; see [docs/UPSTREAMING.md](docs/UPSTREAMING.md).
- **Say what you tested.** The author has one machine (ThinkPad X9-14 Gen 1).
  A change to the driver or the tools that was built but not run on hardware
  should say so in the pull request. Do not describe anything as verified that
  only compiled.
- **The emitter caps are a safety property** (`tools/lm3643.py`,
  `tests/test_lm3643.py`). A change that raises a default or loosens a cap needs
  its reasoning in the description and a test; see the Safety section of the
  README. Do not add a code path that turns the LED on without a path that
  turns it off.
- **Register values** come from the Windows driver (docs/REVERSE-ENGINEERING.md).
  Say where a new one came from. Do not add values from a source whose licence
  you cannot name.
- **Every source file** carries `SPDX-License-Identifier: GPL-2.0-only`, and
  contributions are under that licence. Commit with `git commit -s`: the
  `Signed-off-by` line is the kernel's Developer Certificate of Origin.
- **Commits** state the change in the subject line ("ipu-bridge: ...",
  "relay: ...") and the reason in the body. One logical change per commit.
- **The version** is in `dkms.conf` only; the Nix packages read it from there.
  Add a line to `CHANGELOG.md` under "Unreleased" for anything a user would notice.

## Where things are

| | |
|---|---|
| `src/` | the kernel driver (`hm1092.c`, register tables in `hm1092_regs.h`) |
| `patches/` | `ipu-bridge` patches, in the form `git am` or `patch -p1` takes |
| `tools/` | `hm1092-capture`, `hm1092-relay`, `lm3643.py` (the emitter) |
| `tests/` | offline tests, no hardware |
| `nix/`, `package.nix`, `flake.nix` | NixOS module and packaging |
| `contrib/` | helper script and example unit and udev rule for other distributions |
| `docs/` | reverse-engineering notes, the emitter brief, the upstreaming notes |
