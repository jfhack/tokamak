#!/usr/bin/env bash
#
#   tokamak coil            what is confining each chamber, right now
#   tokamak coil apply      push the egress policy to the running gateway
#
# The confinement policy in one place. `status` answers "what is running" and
# `check` answers "are the invariants holding"; this answers the question in
# between - what the rules currently ARE, which is otherwise spread across
# tokamak.conf, the nftables ruleset, the port map and each domain's XML.
#
# Read-only apart from `apply`, which is `gateway fw` under a name that says
# what it does to the policy rather than which VM it talks to.
#
# Named for the magnet coils: they are what holds the plasma off the wall, so
# they are the part of a tokamak that corresponds to "how tightly is this
# thing confined".
#
source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../lib/ports.sh"

case "${1:-show}" in
  apply)
    # `sub` is a function, so it cannot be exec'd.
    say "applying egress policy to the running gateway"
    sub gateway fw; exit $? ;;
  -h|--help) sed -n '2,16p' "${BASH_SOURCE[0]}" | sed 's/^# \?//'; exit 0 ;;
  show|"") ;;
  *) die "usage: tokamak coil [apply]" ;;
esac

say "coil   ${C_DIM}what confines a chamber${C_OFF}"
echo

printf '    %-22s %s\n' "intercepted" \
  "tcp 80, 443   ${C_DIM}redirected into mitmproxy; bodies readable up to ${MITM_STREAM_LARGE_BODIES}${C_OFF}"
printf '    %-22s %s\n' "uninspected egress" \
  "tcp $(nft_set "${EGRESS_TCP}")  udp $(nft_set "${EGRESS_UDP}")"
printf '    %-22s %s\n' "" "${C_DIM}this list is exactly what leaves unread - keep it short${C_OFF}"
printf '    %-22s %s\n' "dns" \
  "forced through the gateway and logged   ${C_DIM}:53 elsewhere is dropped${C_OFF}"
printf '    %-22s %s\n' "everything else" "${C_BAD}dropped and logged${C_OFF}"
echo

vms() { { printf '%s\n' "$CHAMBER_VM"; chamber_vms; } | awk '!seen[$0]++'; }

say "chambers"
echo
any=0
for vm in $(vms); do
  vm_running "$vm" || continue
  any=1
  # The live domain, not the rendered XML: the XML describes the next launch.
  if virsh dumpxml "$vm" 2>/dev/null | grep -q "isolated='yes'"; then
    iso="${C_OK}isolated${C_OFF}"
  else
    iso="${C_WARN}peer${C_OFF}    "
  fi
  tg=$(virsh domiflist "$vm" 2>/dev/null | awk 'NR>2 && $3 ~ /^trunk-/ {print $3; exit}')
  ports_scope "$vm"
  live=0
  while IFS= read -r l; do [[ -n "$l" ]] && live=$(( live + 1 )); done < <(ports_live_rules)
  printf '    %-12s %s  %-12s %s\n' "$vm" "$iso" "${tg:-}" \
    "$( (( live )) && printf '%s%d forward(s) cross the boundary%s' "$C_WARN" "$live" "$C_OFF" \
                  || printf '%sno forwards%s' "$C_DIM" "$C_OFF" )"
done
(( any )) || echo "    ${C_DIM}none running${C_OFF}"
echo

ports_load
say "declared crossings   ${C_DIM}${PORTS_FILE##*/}${C_OFF}"
echo
if (( ${#PORT_RULES[@]} == 0 )); then
  echo "    ${C_DIM}none - the boundary is shut${C_OFF}"
else
  for r in "${PORT_RULES[@]}"; do
    IFS='|' read -r n d g hh hp <<<"$r"
    case "$d" in
      in)  printf '    %-12s in    chamber:%-6s <- %s:%s\n' "$n" "$g" "$hh" "$hp" ;;
      out) printf '    %-12s out   chamber:%-6s -> %s:%s\n' "$n" "$g" "$hh" "$hp" ;;
    esac
  done
fi
echo

say "changing it"
echo "    egress      ${C_DIM}edit EGRESS_TCP / EGRESS_UDP in tokamak.conf, then:${C_OFF}"
echo "                ./tokamak coil apply        ${C_DIM}no rebuild needed${C_OFF}"
echo "    crossings   ./tokamak ports edit"
echo "    peering     ${C_DIM}per launch: up --trunk <group>, or the blunter --peer${C_OFF}"
echo "    verify      ./tokamak check --vm <name>  ${C_DIM}asserts all of the above${C_OFF}"
