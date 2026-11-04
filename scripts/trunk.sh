#!/usr/bin/env bash
#
#   tokamak trunk                 groups, their members, and each member's address
#   tokamak trunk up <group>      create the network without starting a chamber
#   tokamak trunk down [group]    remove unused groups (all of them, or one)
#
# A trunk is a peer group: one libvirt network per group, with no gateway and
# no host address, reached over a chamber's SECOND NIC. Joining one leaves the
# duct NIC isolated, so a chamber's way out is exactly as narrow as it was -
# that is the whole reason peering is a separate interface and not a flag that
# un-isolates the primary one.
#
# Addresses are IPv4 link-local: there is no DHCP server on a trunk, and a
# static address cannot work because one base image boots every chamber. So
# each chamber self-assigns and defends a 169.254.x.y, and this command is how
# you find out which one it got.
#
#   join at launch:   ./tokamak up --vm chamber02 --trunk duo
#
source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh"

members() {
  local net; net=$(trunk_net "$1")
  local vm
  for vm in $(chamber_vms); do
    vm_running "$vm" || continue
    virsh domiflist "$vm" 2>/dev/null \
      | awk -v n="$net" '$3==n{f=1} END{exit !f}' && printf '%s\n' "$vm"
  done
}

trk_addr() {
  local a
  a=$(guest_ssh "$1" "ip -4 -brief addr show trk0 2>/dev/null | awk '{print \$3}'" 2>/dev/null \
      | tr -d '\r' | head -1)
  printf '%s' "${a:-?}"
}

list() {
  local groups=() g ms m first
  mapfile -t groups < <(trunk_groups)
  if (( ${#groups[@]} == 0 )); then
    say "no trunk groups"
    echo "    ${C_DIM}a group is created when a chamber joins one:${C_OFF}"
    echo "    ${C_DIM}./tokamak up --vm chamber02 --trunk duo${C_OFF}"
    return 0
  fi
  say "trunk groups"
  echo
  for g in "${groups[@]}"; do
    printf '    %s%s%s   %sbridge %s%s\n' \
      "$C_OK" "$g" "$C_OFF" "$C_DIM" "$(trunk_bridge "$g")" "$C_OFF"
    mapfile -t ms < <(members "$g")
    if (( ${#ms[@]} == 0 )); then
      echo "      ${C_DIM}(no running chamber is in it)${C_OFF}"
    else
      for m in "${ms[@]}"; do
        printf '      %-12s %s\n' "$m" "$(trk_addr "$m")"
      done
    fi
    echo
  done
  echo "    ${C_DIM}members reach each other on trk0 and nothing else - no gateway,${C_OFF}"
  echo "    ${C_DIM}no host address, no route off the group.${C_OFF}"
}

case "${1:-list}" in
  list|"")  list ;;
  up)       shift; sub net trunk up "${1:?usage: tokamak trunk up <group>}" ;;
  down)     shift; sub net trunk down "$@" ;;
  -h|--help) sed -n '2,19p' "${BASH_SOURCE[0]}" | sed 's/^# \?//' ;;
  *) die "usage: tokamak trunk [list|up <group>|down [group]]" ;;
esac
