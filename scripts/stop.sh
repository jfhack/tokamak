#!/usr/bin/env bash
#
#   tokamak stop   [service ...] [--vm <name>]
#   tokamak freeze [--vm <name>]
#
# Stop for the day:
#
#   ports     both legs closed, host side first
#   chamber   shut down cleanly and its overlay discarded: only /data
#             carries over to the next boot
#   gateway   shut down cleanly, so the dns log and the flow file are
#             flushed and still there tomorrow
#   networks  left defined and running. They cost nothing, and `up` wants
#             them back anyway
#
# freeze keeps the chambers instead, in var/frozen/<name>; the next up
# resumes them. stop and down leave a frozen chamber alone.
#
# Every chamber VM, unless --vm names one. "Stop for the day" that left a
# second VM running would be the wrong default in the direction that costs
# you a wedged tokamak tomorrow.
#
# --vm also scopes which SERVICES: that chamber and its forwards, not the
# shared gateway. `stop --vm one-of-three` must not take the network out from
# under the other two.
#
#   tomorrow            ./tokamak up
#   from scratch        ./tokamak down      (clears the run state too)
#   keep the record     ./tokamak save      (before stopping, if you want
#                                             this run's flows on the host)
#
source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh"

SERVICES=(); HINT=1; ONE_VM=""; FREEZE=0
while (( $# )); do
  case "$1" in
    -h|--help)      sed -n '2,30p' "${BASH_SOURCE[0]}" | sed 's/^# \?//'; exit 0 ;;
    --no-hint)      HINT=0 ;;
    --freeze)       FREEZE=1 ;;
    --vm)           ONE_VM="${2:?--vm needs a name}"; shift ;;
    --vm=*)         ONE_VM="${1#*=}" ;;
    gw|gateway)     SERVICES+=(gateway) ;;
    chamber|vm)     SERVICES+=(chamber) ;;
    ports|forwards) SERVICES+=(ports) ;;
    net|networks)   SERVICES+=(net) ;;
    *) die "unknown service: $1   (gateway, chamber, ports, net)" ;;
  esac
  shift
done
# --vm leaves the shared gateway alone: other chambers still need it.
if (( ${#SERVICES[@]} == 0 )); then
  if [[ -n "$ONE_VM" ]]; then SERVICES=(ports chamber)
  else                        SERVICES=(ports chamber gateway)
  fi
fi

want() { printf '%s\n' "${SERVICES[@]}" | grep -qx "$1"; }

target_vms() {
  if [[ -n "$ONE_VM" ]]; then printf '%s\n' "$ONE_VM"
  else { printf '%s\n' "$CHAMBER_NAME"; chamber_vms; frozen_vms; } | awk '!seen[$0]++'; fi
}

if want ports && ! want chamber; then
  say "ports"
  for vm in $(target_vms); do
    sub ports down --vm "$vm" || true
  done
fi

if want chamber; then
  say "chamber"
  if (( FREEZE )); then
    for vm in $(target_vms); do
      sub chamber freeze "$vm"
    done
  else
    for vm in $(target_vms); do
      sub chamber down "$vm"
    done
  fi
fi

if want gateway; then
  say "gateway"
  if ! want chamber; then
    for vm in $(target_vms); do
      vm_running "$vm" \
        && warn "${vm} is still running - it loses DNS and its way out" || true
    done
  fi
  if vm_running "$GATEWAY_NAME"; then
    echo "    ${C_DIM}asking it to shut down; up to 60s${C_OFF}"
    if vm_shutdown "$GATEWAY_NAME" 60; then
      ok "gateway down"
    else
      warn "no response to acpi shutdown - destroyed it"
    fi
  else
    echo "    ${C_DIM}was not running${C_OFF}"
  fi
fi

if want net; then
  sub net down
fi

if (( HINT )); then
  vmf="${ONE_VM:+ --vm ${ONE_VM}}"
  echo
  if (( FREEZE )); then
    say "frozen   ${C_DIM}memory, processes and disk, kept as they were${C_OFF}"
    echo "    resume       ./tokamak up${vmf}"
    echo "    discard      ./tokamak up --fresh${vmf}   (asks first)"
  else
    say "stopped   ${C_DIM}the next up boots a fresh chamber; /data carries over${C_OFF}"
    echo "    tomorrow     ./tokamak up"
    echo "    from scratch ./tokamak down"
    echo "    ${C_DIM}to keep a chamber as it is instead, end the day with ./tokamak freeze${C_OFF}"
  fi
fi
