# SPDX-License-Identifier: GPL-2.0-only
#
# The version of this project. dkms.conf is the one place it is written down
# (DKMS reads it from there); the Nix packages and the flake read it from the
# same line so a release changes one file.
let
  inherit (builtins)
    filter
    head
    isString
    match
    readFile
    split
    ;
  pattern = ''PACKAGE_VERSION="([^"]+)"'';
  lines = filter isString (split "\n" (readFile ../dkms.conf));
in
head (match pattern (head (filter (l: match pattern l != null) lines)))
