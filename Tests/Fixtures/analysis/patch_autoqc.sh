#!/bin/sh
# Makes the non-interactive copy of autoQC_counter.ijm @ 3af7b6a25b8173e0ce12d33d9db3c87af6df0626 that
# autoqc_driver.ijm runs: lines 41-56 (Dialog.create ... rThresh = Dialog.getNumber();) are replaced by
# autoqc_dialog_replacement.ijm; every other byte is kept and verified.
#
#   patch_autoqc.sh <original autoQC_counter.ijm> <patched output>
set -eu
here=$(cd "$(dirname "$0")" && pwd)
orig=$1
out=$2
# The pinned original file and the exact Dialog block being replaced.
echo "6dfcc2353e795237af7aed436d351932f1c910b65a579c854f3eb126dfe7a90a  $orig" | sha256sum -c -
block=$(sed -n '41,56p' "$orig" | sha256sum | cut -d' ' -f1)
[ "$block" = "bf5ec2457a48a3fb0ca43541bd4217f3c932cc430f09ad50834e40ffdb529855" ] || {
    echo "error: lines 41-56 are not the expected Dialog block ($block)" >&2; exit 1; }
sed -n '41,56p' "$orig" | grep -c 'Dialog\.' | grep -qx 16 || { echo "error: lines 41-56 are not all Dialog.* lines" >&2; exit 1; }
{ sed -n '1,40p' "$orig"; cat "$here/autoqc_dialog_replacement.ijm"; sed -n '57,$p' "$orig"; } > "$out"
# Everything outside the replaced block must be byte-identical to the original.
n=$(wc -l < "$here/autoqc_dialog_replacement.ijm")
kept_orig=$({ sed -n '1,40p' "$orig"; sed -n '57,$p' "$orig"; } | sha256sum | cut -d' ' -f1)
kept_out=$({ sed -n '1,40p' "$out"; sed -n "$((41 + n)),\$p" "$out"; } | sha256sum | cut -d' ' -f1)
echo "unchanged lines (original 1-40 + 57-end): $kept_orig"
echo "same lines in the patched copy:           $kept_out"
[ "$kept_orig" = "$kept_out" ] || { echo "error: the patched copy differs outside the Dialog block" >&2; exit 1; }
echo "patched copy: $out ($(sha256sum "$out" | cut -d' ' -f1))"
