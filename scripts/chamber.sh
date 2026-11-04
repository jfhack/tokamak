#!/usr/bin/env bash
#
#   tokamak chamber up [--fresh] [--peer] [--trunk <group>] [--project <name>] [name]
#   tokamak chamber down [name]
#   tokamak chamber console [name]
#
# The chamber VM on its own. `tokamak up` drives this as one of four steps;
# use it directly when you want to recycle the VM without touching the
# gateway, the networks or the forwards.
#
# Every boot is pristine: the root disk is a qcow2 overlay over a read-only
# base, discarded and recreated here, and the domain is transient so libvirt
# never persists or rewrites it. "Restore snapshot" is not an operation in
# this repo - it is a property of starting the VM, in about 5ms.
#
# Exactly one thing survives: /dev/vdb, the raw project disk.
#
# MORE THAN ONE AT A TIME
#
# Everything that could collide is derived from the VM name: MAC, vsock cid,
# overlay, rendered XML, ssh bridge port and forward directory. So a second
# VM is just a second name, and usually a second project disk:
#
#   ./tokamak chamber up --project beta chamber02
#
# They cannot see each other by default: the duct NIC is rendered isolated.
# Two ways to change that, and they are not equivalent:
#
#   --trunk <group>   a SECOND NIC on that group's own network. The duct NIC
#                     stays isolated, so the way out is untouched, and the
#                     group's network has no gateway and no host address -
#                     an island, not a wider door. Prefer this.
#
#   --peer            un-isolates the duct NIC itself. Every --peer chamber
#                     can then reach every other one: one pool, not groups.
#
source "$(dirname "${BASH_SOURCE[0]}")/../lib/common.sh"
source "$(dirname "${BASH_SOURCE[0]}")/../lib/ports.sh"

FRESH=0
ARGS=()
while (( $# )); do
  case "$1" in
    --fresh|--recreate) FRESH=1 ;;
    --peer|--peers) CHAMBER_PEER=1 ;;
    --trunk) CHAMBER_TRUNK="${2:?--trunk needs a group name}"; shift ;;
    --trunk=*) CHAMBER_TRUNK="${1#*=}" ;;
    --project) PROJECT="${2:?--project needs a name}"; shift ;;
    --project=*) PROJECT="${1#*=}" ;;
    --vm) CHAMBER_VM="${2:?--vm needs a name}"; shift ;;
    --vm=*) CHAMBER_VM="${1#*=}" ;;
    -h|--help) sed -n '2,38p' "${BASH_SOURCE[0]}" | sed 's/^# \?//'; exit 0 ;;
    -*) die "unknown option: $1" ;;
    *) ARGS+=("$1") ;;
  esac
  shift
done
set -- ${ARGS[@]+"${ARGS[@]}"}

CMD="${1:-up}"; shift || true
NAME="${1:-${CHAMBER_VM}}"
PROJECT="${PROJECT:-alpha}"

ports_scope "$NAME"
SSHPORT=$(vm_sshport "$NAME")

BASE="${DIR_BASE}/chamber.qcow2"
OVERLAY="${DIR_RUN}/${NAME}.qcow2"
DATA="${DIR_DATA}/project-${PROJECT}.raw"
XML="${DIR_RUN}/${NAME}.xml"

disk_holder() {
  local img="$1" vm
  for vm in $(chamber_vms); do
    [[ "$vm" == "$NAME" ]] && continue
    vm_running "$vm" || continue
    if virsh domblklist "$vm" 2>/dev/null | grep -qF "$img"; then
      printf '%s' "$vm"; return 0
    fi
  done
  return 1
}

chamber_up() {
  [[ -f "$BASE" ]] || die "no chamber image yet.
  ./tokamak setup            first run: checks, images, project disk
  ./tokamak build chamber      just this image"
  [[ -f "$DATA" ]] || die "no project disk '${PROJECT}'.
  ./tokamak project ${PROJECT} 100G"

  # Two VMs on one raw disk corrupt it, and it is the one thing that survives
  # a reset.
  local holder
  if holder=$(disk_holder "$DATA"); then
    die "project disk '${PROJECT}' is already attached to ${holder}, which is running.

  Mounting one raw disk from two VMs corrupts it. Give this VM its own:
      ./tokamak project ${NAME} 100G
      ./tokamak chamber up --project ${NAME} ${NAME}

  Or stop the other one first:
      ./tokamak chamber down ${holder}"
  fi
  ensure_dirs

  vm_running "$GATEWAY_NAME" \
    || warn "the gateway is not running - this VM will have no DNS and no way out
       ./tokamak up gateway"

  if vm_running "$NAME"; then
    if (( ! FRESH )); then
      ok "${NAME} already running   ${C_DIM}(--fresh for a clean boot)${C_OFF}"
      ssh_bridge "$NAME"
      return 0
    fi
    say "recreating ${NAME}"
    virsh destroy "$NAME" >/dev/null 2>&1 || true
    sleep 1
  fi

  # the base must never be written to
  [[ $(stat -c %a "$BASE") == 444 ]] || chmod 0444 "$BASE" 2>/dev/null || true

  say "fresh overlay"
  rm -f "$OVERLAY"
  qemu-img create -f qcow2 -b "$BASE" -F qcow2 "$OVERLAY" >/dev/null

  local cid isolated tpl
  cid=$(vm_cid "$NAME")
  isolated=yes; (( CHAMBER_PEER )) && isolated=no

  tpl=$(mktemp)
  if [[ -n "$CHAMBER_TRUNK" ]]; then
    trunk_check_name "$CHAMBER_TRUNK"
    sub net trunk up "$CHAMBER_TRUNK"
    sed -e "/@TRUNK_NIC@/r ${TOKAMAK_REPO}/templates/trunk-nic.xml.in" \
        -e "/@TRUNK_NIC@/d" \
        "${TOKAMAK_REPO}/templates/chamber.xml.in" > "$tpl"
  else
    sed "/@TRUNK_NIC@/d" "${TOKAMAK_REPO}/templates/chamber.xml.in" > "$tpl"
  fi

  render "$tpl" "$XML" \
    "NAME=${NAME}" "MEM=${CHAMBER_MEM:-8192}" "VCPU=${CHAMBER_VCPU:-4}" \
    "MACHINE=$(qemu_machine)" "EMULATOR=$(command -v qemu-system-x86_64)" \
    "OVERLAY=${OVERLAY}" "DATA=${DATA}" "ISOLATED=${isolated}" \
    "TRUNK=${CHAMBER_TRUNK}" "MAC1=$(vm_mac "$NAME" 1)" \
    "MAC0=$(vm_mac "$NAME" 0)" "CID=${cid}"
  rm -f "$tpl"
  xmllint --noout "$XML" || die "rendered XML is malformed: $XML"

  say "starting transient domain (cid ${cid}, project ${PROJECT})"
  virsh create "$XML" >/dev/null
  ok "${NAME} created"
  if (( CHAMBER_PEER )); then
    warn "--peer: this VM is NOT isolated from other --peer VMs on virbr-duct"
  else
    ok "isolated   ${C_DIM}no L2 path to another chamber VM${C_OFF}"
  fi
  if [[ -n "$CHAMBER_TRUNK" ]]; then
    ok "trunk ${CHAMBER_TRUNK}   ${C_DIM}trk0 on $(trunk_bridge "$CHAMBER_TRUNK"); reaches this group only${C_OFF}"
  fi
  sleep 2

  ps -o user=,label=,comm= -C qemu-system-x86_64 2>/dev/null | grep -q unconfined \
    && warn "an unconfined qemu is running - check apparmor"

  ssh_bridge "$NAME"

  say "waiting for sshd (up to ${CHAMBER_BOOT_WAIT:-120}s)"
  if guest_wait "$NAME" "${CHAMBER_BOOT_WAIT:-120}"; then
    ok "${NAME} is up   ${C_DIM}cid ${cid} -> 127.0.0.1:${SSHPORT}${C_OFF}"
  else
    warn "no sshd after ${CHAMBER_BOOT_WAIT:-120}s"
    warn "look at the console:  virsh console ${NAME}"
    return 1
  fi
}

chamber_down() {
  # Forwards first: a socat left on a vsock port blocks the next launch.
  ports_load
  local r rname pf
  for r in ${PORT_RULES[@]+"${PORT_RULES[@]}"}; do
    IFS='|' read -r rname _ _ _ _ <<<"$r"
    ports_host_stop "$rname" && ok "forward ${rname} stopped" || true
  done
  for pf in "${DIR_PORTS}"/*.pid; do
    [[ -e "$pf" ]] || continue
    rname=$(basename "$pf" .pid)
    ports_host_stop "$rname" && ok "forward ${rname} stopped" || true
  done

  if vm_running "$NAME"; then
    virsh destroy "$NAME" >/dev/null 2>&1 && ok "${NAME} destroyed" || true
  else
    echo "    ${C_DIM}${NAME} was not running${C_OFF}"
  fi

  ssh_bridge_stop "$NAME" || true
  if [[ -f "$OVERLAY" ]]; then
    rm -f "$OVERLAY"
    ok "overlay discarded   ${C_DIM}/data is untouched${C_OFF}"
  fi
}

case "$CMD" in
  up)      chamber_up ;;
  down)    chamber_down ;;
  console) exec virsh console "$NAME" ;;
  *) die "usage: tokamak chamber [up|down|console] [name]" ;;
esac
