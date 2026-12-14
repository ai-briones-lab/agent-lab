#!/usr/bin/env bash
# Makes a swap file on this machine and turns it on, now and at every boot. The one step of
# the lab that needs root: run it once, in a terminal on the machine where Docker runs.
#   sudo ./swapfile.sh 10g [/swapfile]
# "./lab swap" proposes a size and shows afterwards what there is. Run again with the same
# size it changes nothing, so a run that was interrupted can simply be repeated.
#
# What it does, in this order: checks that the folder's filesystem can hold a swap file and
# has the room, writes the file beside its final name (zeros, not a sparse file, which the
# kernel refuses), makes it private (600, root), mkswap, swapon, and adds one line to
# /etc/fstab. It changes no other setting of the machine.
# To undo: swapoff <file>, delete the file, delete its line in /etc/fstab.
set -euo pipefail

SIZE="${1:-}"; FILE="${2:-/swapfile}"
FSTAB="${LAB_FSTAB:-/etc/fstab}"     # override only for testing
SWAPS="${LAB_SWAPS:-/proc/swaps}"    # the same
KEEP_FREE=2048                       # megabytes of disk left free after the file is written

say() { echo "swapfile: $*"; }
die() { echo "swapfile: $*" >&2; exit 1; }

[ $# -ge 1 ] && [ $# -le 2 ] && [[ "$SIZE" =~ ^[1-9][0-9]*[mg]$ ]] && [[ "$FILE" == /* ]] && [[ "$FILE" != *[[:space:]]* ]] \
  || die "usage: sudo $0 SIZE [FILE]   (SIZE as 10g or 512m; FILE is a full path without spaces, /swapfile unless given)"
case "$SIZE" in *g) MB=$(( ${SIZE%g} * 1024 )) ;; *) MB="${SIZE%m}" ;; esac
[ "$MB" -ge 64 ] || die "a swap file of $SIZE is too small to be of use"
[ "$(id -u)" = 0 ] || die "this needs root: sudo $0 $*"
DIR="$(dirname "$FILE")"
[ -d "$DIR" ] || die "$DIR is not a folder"

active() { awk -v f="$FILE" 'NR > 1 && $1 == f { print int($3 / 1024); found = 1 } END { exit !found }' "$SWAPS" 2>/dev/null; }
in_fstab() { awk -v f="$FILE" '$1 == f && $3 == "swap" { found = 1 } END { exit !found }' "$FSTAB" 2>/dev/null; }
at_boot() {
  if in_fstab; then return 0; fi
  [ ! -s "$FSTAB" ] || [ -z "$(tail -c 1 "$FSTAB")" ] || echo >> "$FSTAB"   # a last line without its end
  printf '%s none swap sw 0 0\n' "$FILE" >> "$FSTAB"
  say "added to $FSTAB: $FILE none swap sw 0 0"
}

if have="$(active)"; then
  # /proc/swaps counts the file less its first page.
  if [ $(( MB - have )) -le 1 ] && [ $(( have - MB )) -le 1 ]; then
    at_boot
    say "$FILE is already on, with $SIZE, now and at every boot: nothing to do"
    exit 0
  fi
  die "$FILE is already on, with $have MB instead of $SIZE. To replace it: swapoff $FILE && rm $FILE, then run this again. For more swap beside it, give another file: $0 $SIZE ${FILE}2"
fi
[ ! -e "$FILE" ] || die "$FILE exists and is not in use as swap: this does not overwrite it. If it is a swap file that was turned off, swapon $FILE turns it on again; if it is of no use, delete it and run this again"

fs="$(stat -f -c %T "$DIR" 2>/dev/null || true)"
case "$fs" in
  btrfs | zfs | nfs* | tmpfs | overlayfs | fuse*)
    die "$DIR is on $fs, where a plain file cannot be used as swap (or only with steps this script does not take). Give a path on ext4 or xfs: $0 $SIZE /path/swapfile" ;;
esac
free="$(df -P -B 1048576 "$DIR" | awk 'NR == 2 { print $4 }')"
[[ "$free" =~ ^[0-9]+$ ]] || die "could not read how much room $DIR has"
[ "$free" -ge $(( MB + KEEP_FREE )) ] \
  || die "$DIR has $free MB free: not enough for $MB MB of swap and $KEEP_FREE MB left over. Give a smaller size, or a path on another disk"

say "writing $MB MB to $FILE (a minute or two on a slow disk) ..."
NEW="$FILE.new"
trap 'rm -f "$NEW"' EXIT
rm -f "$NEW"
( umask 077; dd if=/dev/zero of="$NEW" bs=1M count="$MB" status=none ) || die "could not write $NEW"
chown 0:0 "$NEW"; chmod 600 "$NEW"
mkswap "$NEW" >/dev/null || die "mkswap failed on $NEW"
mv "$NEW" "$FILE"
trap - EXIT
swapon "$FILE" || die "swapon $FILE failed: the file is made but not in use, and nothing was added to $FSTAB. The line above says why; rm $FILE to start over"
at_boot
say "swap is on: $SIZE in $FILE, now and at every boot"
say "next, as the lab's user: ./lab limits --apply (lets the agent containers that exist use it), and ./lab swap to see it"
