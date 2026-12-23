#!/bin/bash
# Gives each GPU its largest memory window (Resizable BAR), where the BIOS can't. A plain resize
# fails on an Intel Arc: its own PCIe switch keeps the root port's window in use. So the card is
# told its size, then removed and found again, and Linux sizes the empty port for it.
set -euo pipefail

sys=/sys/bus/pci/devices
size() { echo $((0x$(setpci -s "$1" ECAP0015+8.l) >> 8 & 0x3f)); }

resize() {
  local gpu=$1 port=$2 card=$3 size=$4 dev
  for dev in "$port" "$card" "$gpu"; do echo on >"$sys/$dev/power/control"; done
  [ ! -e "$sys/$gpu/driver" ] || echo "$gpu" >"$sys/$gpu/driver/unbind"
  setpci -s "$gpu" COMMAND=0:2
  setpci -s "$gpu" "ECAP0015+8.l=$(printf '%x' $((size << 8))):3f00"
  echo 1 >"$sys/$card/remove"
  sleep 1
  echo 1 >"$sys/$port/pci_bus/${card%:*}/rescan"
  sleep 1
}

# Whether the resizable BAR has an address, at the size the card was told
fits() {
  local gpu=$1 size=$2 bar start end
  [ -e "$sys/$gpu" ] || return 1
  bar=$((0x$(setpci -s "$gpu" ECAP0015+8.l) & 7))
  read -r start end _ < <(sed -n "$((bar + 1))p" "$sys/$gpu/resource")
  ((start > 0 && end - start + 1 == 1 << (size + 20)))
}

failed=0
for dev in "$sys"/*; do
  gpu=${dev##*/}
  [[ $(<"$dev/class") == 0x03* ]] || continue
  sizes=$(setpci -s "$gpu" ECAP0015+4.l 2>/dev/null) || continue

  # /sys/devices/pci0000:40/<root port>/<the card's first device>/.../<gpu>
  IFS=/ read -r _ _ _ _ port card _ <<<"$(readlink -f "$dev")"
  [ -n "$card" ] || continue

  old=$(size "$gpu")
  new=0
  for ((bits = 0x$sizes >> 4; bits > 1; bits >>= 1)); do new=$((new + 1)); done
  ((new > old)) || continue

  resize "$gpu" "$port" "$card" "$new"
  if fits "$gpu" "$new"; then
    echo "$gpu: $((1 << old)) MiB to $((1 << new)) MiB"
    continue
  fi
  failed=1
  echo "$gpu: $((1 << new)) MiB doesn't fit"
  [ ! -e "$sys/$gpu" ] || resize "$gpu" "$port" "$card" "$old"
  fits "$gpu" "$old" || echo "$gpu: lost until the next boot"
done
exit $failed
