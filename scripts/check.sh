#!/usr/bin/env bash
#
#   tokamak check
#
# Runs host-side boundary checks locally, then pushes the guest self-test
# into the running chamber VM over vsock and runs it there.
#
# Works without rebuilding the image: the self-test is streamed over ssh
# rather than needing to be baked in.
#
source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../lib/ports.sh"

while (( $# )); do
  case "$1" in
    --vm) CHAMBER_VM="${2:?--vm needs a name}"; shift ;;
    --vm=*) CHAMBER_VM="${1#*=}" ;;
    -h|--help) sed -n '2,10p' "${BASH_SOURCE[0]}" | sed 's/^# \?//'; exit 0 ;;
    *) die "unknown option: $1   (--vm <name>)" ;;
  esac
  shift
done

NAME="${CHAMBER_VM}"
GWNAME="${GATEWAY_NAME}"
ports_scope "$NAME"
hfail=0
P(){ printf '  \033[32mPASS\033[0m  %s\n' "$1"; }
F(){ printf '  \033[31mFAIL\033[0m  %s\n' "$1"; [[ -n "${2:-}" ]] && printf '        %s\n' "$2"; hfail=$((hfail+1)); }
S(){ printf '  \033[33mSKIP\033[0m  %s\n' "$1"; }
H(){ printf '\n\033[1m%s\033[0m\n' "$1"; }

H "HOST: isolation topology"
if ip link show virbr-duct >/dev/null 2>&1; then
  if [[ -z "$(ip -4 -brief addr show virbr-duct | awk '{print $3}')" ]]; then
    P "virbr-duct has no host IP (structural isolation intact)"
  else
    F "virbr-duct HAS an address" "the host is on the chamber's segment - it can route to your LAN"
  fi
else
  F "virbr-duct does not exist" "./tokamak up"
fi

nics=$(virsh domiflist "$NAME" 2>/dev/null | awk 'NR>2 && NF {print $3}' || true)
n=$(wc -w <<<"$nics")
trunk_nics=$(printf '%s\n' $nics | grep -c '^trunk-' || true)
if ! vm_running "$NAME"; then
  S "chamber NICs: ${NAME} is not running"
elif [[ "$n" -eq 1 && "$nics" == "duct" ]]; then
  P "chamber has exactly one NIC, on duct"
elif [[ "$n" -eq 2 && "$trunk_nics" -eq 1 ]] && printf '%s\n' $nics | grep -qx duct; then
  P "chamber has two NICs: duct + $(printf '%s\n' $nics | grep '^trunk-') (a peer group)"
else
  F "chamber NICs: [${nics:-none}]" \
    "expected 'duct' alone, or 'duct' plus exactly one trunk-<group>"
fi

if ! vm_running "$NAME"; then
  S "chamber isolation: ${NAME} is not running"
else
  peers=$(for v in $(chamber_vms); do
            [[ "$v" == "$NAME" ]] && continue
            vm_running "$v" && printf '%s ' "$v"
          done)
  if virsh dumpxml "$NAME" 2>/dev/null | grep -q "isolated='yes'"; then
    P "chamber NIC is isolated (no L2 path to another chamber VM)"
  elif [[ -z "$peers" ]]; then
    S "chamber NIC is NOT isolated, but no other chamber VM is running"
  else
    F "chamber NIC is NOT isolated and these are running: ${peers}" \
      "started with --peer; they share an L2 segment and can reach each other"
  fi
fi

nft="${TOKAMAK_REPO}/files/gateway/etc/nftables.conf"
if grep -q 'iifname \$DUCT_IF ip daddr \$PRIVATE .*drop' "$nft" 2>/dev/null \
   && grep -q '10\.0\.0\.0/8' "$nft" 2>/dev/null; then
  P "gateway drops duct->duct forwarding (no hairpin route between VMs)"
else
  F "the forward chain no longer drops duct-sourced traffic to 10.0.0.0/8" \
    "a VM could route to another VM via the gateway, around the isolated flag"
fi

tg=$(virsh domiflist "$NAME" 2>/dev/null | awk 'NR>2 && $3 ~ /^trunk-/ {print $3; exit}' || true)
if ! vm_running "$NAME"; then
  S "trunk: ${NAME} is not running"
elif [[ -z "$tg" ]]; then
  S "trunk: ${NAME} is not in a peer group"
else
  tbr=$(trunk_bridge "${tg#trunk-}")
  if ip link show "$tbr" >/dev/null 2>&1; then
    if [[ -z "$(ip -4 -brief addr show "$tbr" 2>/dev/null | awk '{print $3}')" ]]; then
      P "${tbr} has no host address (the group cannot route anywhere)"
    else
      F "${tbr} HAS a host address" \
        "the host is on the peer group's segment - it can route between it and your LAN"
    fi
  else
    S "${tbr} does not exist on the host yet"
  fi
  if virsh domiflist "$GWNAME" 2>/dev/null | awk -v n="$tg" '$3==n{f=1} END{exit !f}'; then
    F "the gateway has a NIC on ${tg}" "the peer group is no longer a closed island"
  else
    P "the gateway is not on ${tg} (no route off the group)"
  fi
fi

H "HOST: kernel and hypervisor"
nv=$(cat /sys/module/kvm_intel/parameters/nested 2>/dev/null || cat /sys/module/kvm_amd/parameters/nested 2>/dev/null || echo '?')
case "$nv" in 0|N) P "nested virt disabled ($nv)";; *) F "nested virt is '$nv'" "Januscape path is open";; esac

H "HOST: qemu confinement"
found=0
while read -r u l c; do
  found=1
  case "$l" in
    libvirt-*) P "$u  $l" ;;
    unconfined) F "UNCONFINED qemu running as $u" "an escape gets that user's full access" ;;
    *) printf '  \033[33m?\033[0m     %s %s\n' "$u" "$l" ;;
  esac
done < <(ps -o user=,label=,comm= -C qemu-system-x86_64 2>/dev/null)
[[ $found -eq 0 ]] && S "no qemu processes running"

H "HOST: immutable base"
b="${DIR_BASE}/chamber.qcow2"
if [[ -f "$b" ]]; then
  p=$(stat -c %a "$b")
  [[ "$p" == 444 ]] && P "chamber base is 0444 (cannot be modified by a running VM)" \
                    || F "chamber base is $p, expected 444"
else
  S "no chamber base image"
fi

H "HOST: what crosses the boundary"
ports_load
IN_SPEC=""; OUT_SPEC=""
if (( ${#PORT_RULES[@]} == 0 )); then
  S "no forwards declared in ${PORTS_FILE##*/} - the boundary is shut"
else
  for r in "${PORT_RULES[@]}"; do
    IFS='|' read -r rname rdir rgport rhhost rhport <<<"$r"
    if [[ "$rdir" == in ]]; then IN_SPEC+="${rgport}:${rname} "
    else                         OUT_SPEC+="${rgport}:${rname} "; fi

    if ports_host_live "$rname"; then
      P "${rname}: host leg up"
    else
      S "${rname}: host leg down (./tokamak ports up ${rname})"
    fi

    if [[ "$rdir" == in ]]; then
      if timeout 3 bash -c "exec 3<>/dev/tcp/${rhhost}/${rhport}" 2>/dev/null; then
        P "${rname}: target ${rhhost}:${rhport} is answering"
      else
        S "${rname}: target ${rhhost}:${rhport} is not answering"
      fi
      if ports_target_is_lan "$rhhost"; then
        # A consented suspension still fails: the invariant list must stay executable.
        F "${rname}: INVARIANT SUSPENDED - chamber can reach ${rhhost}:${rhport} on your LAN" \
          "enabled by PORTS_ALLOW_LAN_TARGET=1; remove the rule to restore it"
      fi
    else
      case "$rhhost" in
        127.0.0.1|localhost|::1) P "${rname}: bound to loopback only" ;;
        *) F "${rname}: INVARIANT SUSPENDED - chamber service published on ${rhhost}" \
             "enabled by PORTS_ALLOW_LAN_BIND=1; anything reaching this host reaches the chamber" ;;
      esac
    fi
  done
fi

# Live forwards too: `ports up` refuses this, but not one started any other way.
loops=0
while IFS='|' read -r rname rdir _ rhhost rhport; do
  [[ "$rdir" == out ]] || continue
  while IFS='|' read -r cname cdir; do
    [[ "$cdir" == in ]] || continue
    F "${rname}: binds ${rhhost}:${rhport}, which '${cname}' dials" \
      "'${cname}' reaches the chamber instead of this host; give one of them another port"
    loops=$((loops+1))
  done < <(ports_endpoint_clashes "$rname" out "$rhhost" "$rhport")
done < <(ports_known_rules)
[[ $loops -eq 0 ]] && P "no out rule binds a host endpoint that an in rule dials"

# Field 4 is the local address; field 5, the peer, is always 0.0.0.0:* here.
wild=$(ss -ltnpH 2>/dev/null | awk '/socat/ && $4 ~ /^(0\.0\.0\.0|\*|\[::\]):/ {print $4}')
if [[ -n "$wild" ]]; then
  F "a forward is listening on a wildcard address" "$wild"
else
  P "no forward is on a wildcard address"
fi

H "GUEST: running self-test over vsock"
if ! vm_running "$NAME"; then
  S "$NAME is not running - ./tokamak up"
  echo; printf 'host: %d failure(s)\n' "$hfail"; exit "$hfail"
fi

ssh_bridge "$NAME"

gfail=0
LAN_TARGET=$(ip route get 1.1.1.1 2>/dev/null | awk '/via/{print $3; exit}' || true)
LAN_TARGET="${LAN_TARGET:-192.168.1.1}"

guest_ssh "$NAME" \
  "TOKAMAK_MAP=1 TOKAMAK_IN='${IN_SPEC}' TOKAMAK_OUT='${OUT_SPEC}' \
   TOKAMAK_EGRESS_TCP='${EGRESS_TCP}' GW='${DUCT_NET}.1' TRANSIT='${WAN_NET}.1' \
   LAN='${LAN_TARGET}' bash -s" \
  < "${TOKAMAK_REPO}/files/chamber/usr/local/bin/tokamak-selftest" || gfail=$?

echo
printf '\033[1mtotal\033[0m  host failures: %d   guest failures: %d\n' "$hfail" "$gfail"
exit $(( hfail + gfail ))
