#!/usr/bin/env bash
#
#   tokamak up [service ...] [--fresh] [--no-ports] [--project <name>]
#                             [--vm <name>] [--peer] [--trunk <group>]
#
# The one command. It brings the tokamak to a working state and leaves alone
# whatever is already there, in the only order that works:
#
#   net       the two libvirt networks
#   gateway   DHCP, DNS, NAT, and the record. The chamber has no network at
#             all until this is up, so it goes first and we wait for a lease
#   chamber   a transient VM on a pristine overlay, or a frozen one resumed
#   ports     the forwards named in tokamak.ports, host leg and guest leg
#
# Run it as often as you like: a service that is already up is reported and
# skipped, which is what makes this safe to use as "is everything running?".
#
#   up gateway        just that one service (any subset works)
#   up --fresh        recycle the chamber; a frozen one asks first
#   up --no-ports     boot with the boundary shut
#
# MORE THAN ONE CHAMBER VM
#
#   up --vm chamber02 --project beta   a second VM, its own disk
#
# --vm names which VM this run acts on; everything that could collide is
# derived from that name. The networks and the gateway are shared and are
# brought up once, so a second `up` reports them and moves on.
#
# The VMs cannot see each other unless you say so:
#
#   --trunk <group>   join a peer group: a second NIC on that group's own
#                     network, which has no gateway and no host address. The
#                     duct NIC stays isolated, so the way out is unchanged.
#                     The group's network is created on demand.
#   --peer            un-isolate the duct NIC instead. One shared pool, not
#                     groups, and it does widen what this VM can reach.
#
source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../lib/ports.sh"

FRESH=0; WIRE=1
SERVICES=()
while (( $# )); do
  case "$1" in
    --fresh|--recreate) FRESH=1 ;;
    --no-ports)         WIRE=0 ;;
    --project)          export PROJECT="${2:?--project needs a name}"; shift ;;
    --project=*)        export PROJECT="${1#*=}" ;;
    --vm)               export CHAMBER_VM="${2:?--vm needs a name}"; shift ;;
    --vm=*)             export CHAMBER_VM="${1#*=}" ;;
    --peer|--peers)     export CHAMBER_PEER=1 ;;
    --trunk)            export CHAMBER_TRUNK="${2:?--trunk needs a group name}"; shift ;;
    --trunk=*)          export CHAMBER_TRUNK="${1#*=}" ;;
    -h|--help)          sed -n '2,37p' "${BASH_SOURCE[0]}" | sed 's/^# \?//'; exit 0 ;;
    net|networks)       SERVICES+=(net) ;;
    gw|gateway)         SERVICES+=(gateway) ;;
    chamber|vm)         SERVICES+=(chamber) ;;
    ports|forwards)     SERVICES+=(ports) ;;
    -*) die "unknown option: $1" ;;
    *)  die "unknown service: $1   (net, gateway, chamber, ports)" ;;
  esac
  shift
done

ports_scope "$CHAMBER_VM"
(( ${#SERVICES[@]} )) || SERVICES=(net gateway chamber ports)

want() { printf '%s\n' "${SERVICES[@]}" | grep -qx "$1"; }

want chamber && ! want gateway && ! vm_running "$GATEWAY_NAME" \
  && warn "starting the chamber with no gateway - it will have no DNS and no way out"

ensure_dirs

if want net; then
  sub net up --quiet
fi

if want gateway; then
  say "gateway"
  [[ -f "${DIR_BASE}/gateway.qcow2" ]] || die "no gateway image yet.
  ./tokamak setup      first run: checks, both images, a project disk"
  if vm_running "$GATEWAY_NAME"; then
    ok "already running   ${C_DIM}$(sub gateway ip)${C_OFF}"
  else
    sub gateway start
  fi
fi

CHAMBER_OK=1
if want chamber; then
  say "chamber"
  args=(); (( FRESH )) && args+=(--fresh)
  sub chamber up ${args[@]+"${args[@]}"} || CHAMBER_OK=0
fi

if want ports && (( WIRE )); then
  ports_load
  if (( ${#PORT_RULES[@]} == 0 )); then
    say "ports"
    if [[ -f "$PORTS_FILE" ]]; then
      echo "    the map is empty - nothing crosses the boundary"
      echo "    ${C_DIM}./tokamak ports edit${C_OFF}"
    else
      echo "    no map yet: ${C_DIM}cp tokamak.ports.example tokamak.ports${C_OFF}"
    fi
  elif (( CHAMBER_OK )); then
    sub ports up || warn "some forwards did not come up - ./tokamak ports"
  else
    warn "chamber is not answering - forwards not wired"
    warn "once it is:  ./tokamak ports up"
  fi
fi

echo
sub status --brief
