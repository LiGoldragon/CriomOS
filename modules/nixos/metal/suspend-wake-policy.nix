# Apply the projected ACPI and PCI wake selections without classifying the machine here.
{
  lib,
  pkgs,
  wakeSuppression,
}:
let
  words = lib.escapeShellArgs;
in
pkgs.writeShellScript "disable-model-spurious-wakeups" ''
  set -euo pipefail
  # An alternate filesystem root is only used by the sandbox regression.
  root="''${1:-}"
  test -r "$root/proc/acpi/wakeup"
  for device in ${words wakeSuppression.pci}; do
    test -w "$root/sys/bus/pci/devices/$device/power/wakeup"
  done
  for device in ${words wakeSuppression.ethernet}; do
    test -d "$root/sys/bus/pci/devices/$device/net"
  done
  for device in ${words wakeSuppression.ethernet}; do
    found=0
    for net in "$root/sys/bus/pci/devices/$device/net/"*; do
      test -e "$net" || continue
      found=1
      ${pkgs.ethtool}/bin/ethtool -s "''${net##*/}" wol d
    done
    test "$found" = 1
  done
  for device in ${words wakeSuppression.pci}; do
    wake="$root/sys/bus/pci/devices/$device/power/wakeup"
    if test -e "$wake"; then
      printf '%s\n' disabled > "$wake"
    fi
  done
  for source in ${words wakeSuppression.acpi}; do
    if ${pkgs.gawk}/bin/awk -v source="$source" '$1 == source && $3 == "*enabled" { found = 1 } END { exit !found }' "$root/proc/acpi/wakeup"; then
      printf '%s\n' "$source" > "$root/proc/acpi/wakeup"
    else
      status=$?
      test "$status" = 1 || exit "$status"
    fi
  done
''
